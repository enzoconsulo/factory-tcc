defmodule Factory.Queue.ProjectGate do
  @moduledoc """
  A readers-writer lock per project, held in memory: "the verifier only runs on a quiet
  project" as a property of the QUEUE instead of a rule only the dispatcher consults.

  Builders enter `:shared` (many may edit the same tree at once), the verifier enters
  `:exclusive` (the whole battery must see a tree nobody is editing). Every call is
  NON-blocking: a refusal is `{:busy, reason}` and the caller (`Factory.Queue.Worker`) snoozes
  its job instead of waiting here.

    * `:shared` enters when there is no writer AND no writer waiting;
    * `:exclusive` enters when there is no writer and no reader;
    * a refused `:exclusive` leaves a "writer waiting" mark for a short TTL (`:waiting_ttl_ms`,
      default twice `config :factory, :gate_retry_seconds`): while it holds, NEW readers are
      refused, so the verifier cannot starve behind builders entering one after another. The
      mark goes away when the writer gets in or the TTL expires without it coming back;
    * the gate monitors the calling process: if it dies without `leave/1`, its slot is freed;
    * asking again for what the process already holds answers `:ok` and counts once.

  Pass `server:` in the options to use an instance other than the module-named one (tests).
  """

  use GenServer

  @type mode :: :shared | :exclusive
  @type snapshot :: %{writer: pid() | nil, readers: [pid()], writer_waiting?: boolean()}

  @default_retry_seconds 10

  @doc "Starts the gate. Accepts `name:` (default: this module)."
  @spec start_link(keyword()) :: GenServer.on_start()
  def start_link(opts \\ []) do
    GenServer.start_link(__MODULE__, :ok, name: Keyword.get(opts, :name, __MODULE__))
  end

  @doc "Takes a slot for the calling process. Never blocks."
  @spec enter(term(), mode(), keyword()) :: :ok | {:busy, atom()}
  def enter(project_id, mode, opts \\ []) when mode in [:shared, :exclusive] do
    ttl = Keyword.get_lazy(opts, :waiting_ttl_ms, &default_ttl_ms/0)
    GenServer.call(server(opts), {:enter, project_id, mode, self(), ttl})
  end

  @doc "Releases the calling process's slot on the project. Idempotent."
  @spec leave(term(), keyword()) :: :ok
  def leave(project_id, opts \\ []) do
    GenServer.call(server(opts), {:leave, project_id, self()})
  end

  @doc "Who holds the project right now."
  @spec state(term(), keyword()) :: snapshot()
  def state(project_id, opts \\ []) do
    GenServer.call(server(opts), {:state, project_id})
  end

  @doc "The seconds a refused job waits before trying again (`config :factory, :gate_retry_seconds`)."
  @spec retry_seconds() :: pos_integer()
  def retry_seconds,
    do: Application.get_env(:factory, :gate_retry_seconds, @default_retry_seconds)

  defp default_ttl_ms, do: retry_seconds() * 2 * 1000

  defp server(opts), do: Keyword.get(opts, :server, __MODULE__)

  @impl GenServer
  def init(:ok), do: {:ok, %{projects: %{}, monitors: %{}}}

  @impl GenServer
  def handle_call({:enter, project_id, mode, pid, ttl}, _from, state) do
    entry = fresh(Map.get(state.projects, project_id))

    case decide(entry, mode, pid) do
      :ok ->
        {:reply, :ok, grant(state, project_id, entry, mode, pid)}

      {:busy, reason} ->
        entry = if mode == :exclusive, do: mark_waiting(entry, ttl), else: entry
        {:reply, {:busy, reason}, put_entry(state, project_id, entry)}
    end
  end

  def handle_call({:leave, project_id, pid}, _from, state) do
    {:reply, :ok, release(state, project_id, pid)}
  end

  def handle_call({:state, project_id}, _from, state) do
    entry = fresh(Map.get(state.projects, project_id))

    snapshot = %{
      writer: entry.writer,
      readers: Enum.sort(entry.readers),
      writer_waiting?: entry.waiting_until != nil
    }

    {:reply, snapshot, state}
  end

  @impl GenServer
  def handle_info({:DOWN, ref, :process, pid, _reason}, state) do
    case Map.pop(state.monitors, {ref, pid}) do
      {nil, _monitors} ->
        {:noreply, state}

      {project_id, monitors} ->
        {:noreply, release(%{state | monitors: monitors}, project_id, pid, demonitor?: false)}
    end
  end

  def handle_info(_message, state), do: {:noreply, state}

  # --- decision -----------------------------------------------------------------------------

  defp decide(%{writer: pid}, _mode, pid) when is_pid(pid), do: :ok

  defp decide(entry, :shared, pid) do
    cond do
      pid in entry.readers -> :ok
      entry.writer != nil -> {:busy, :writer_active}
      entry.waiting_until != nil -> {:busy, :writer_waiting}
      true -> :ok
    end
  end

  defp decide(entry, :exclusive, _pid) do
    cond do
      entry.writer != nil -> {:busy, :writer_active}
      entry.readers != [] -> {:busy, :readers_active}
      true -> :ok
    end
  end

  # --- state --------------------------------------------------------------------------------

  defp empty, do: %{writer: nil, readers: [], waiting_until: nil}

  # Drops an expired waiting mark.
  defp fresh(nil), do: empty()

  defp fresh(%{waiting_until: until} = entry) when is_integer(until) do
    if now() < until, do: entry, else: %{entry | waiting_until: nil}
  end

  defp fresh(entry), do: entry

  defp now, do: System.monotonic_time(:millisecond)

  defp mark_waiting(entry, ttl), do: %{entry | waiting_until: now() + ttl}

  defp grant(state, project_id, entry, mode, pid) do
    already? = entry.writer == pid or pid in entry.readers

    entry =
      case mode do
        :shared ->
          if already?, do: entry, else: %{entry | readers: [pid | entry.readers]}

        :exclusive ->
          # The writer is in: the waiting mark has served its purpose.
          %{entry | writer: pid, waiting_until: nil}
      end

    state = if already?, do: state, else: monitor(state, project_id, pid)
    put_entry(state, project_id, entry)
  end

  defp monitor(state, project_id, pid) do
    ref = Process.monitor(pid)
    %{state | monitors: Map.put(state.monitors, {ref, pid}, project_id)}
  end

  defp release(state, project_id, pid, opts \\ []) do
    entry = fresh(Map.get(state.projects, project_id))

    held? = entry.writer == pid or pid in entry.readers

    entry = %{
      entry
      | writer: if(entry.writer == pid, do: nil, else: entry.writer),
        readers: List.delete(entry.readers, pid)
    }

    state = if held?, do: demonitor(state, project_id, pid, opts), else: state
    put_entry(state, project_id, entry)
  end

  defp demonitor(state, project_id, pid, opts) do
    if Keyword.get(opts, :demonitor?, true) do
      {ours, rest} =
        Enum.split_with(state.monitors, fn {{_ref, p}, project} ->
          p == pid and project == project_id
        end)

      Enum.each(ours, fn {{ref, _pid}, _project} -> Process.demonitor(ref, [:flush]) end)
      %{state | monitors: Map.new(rest)}
    else
      state
    end
  end

  # An entry with nobody in it and no mark is not kept.
  defp put_entry(state, project_id, entry) do
    if entry == empty() do
      %{state | projects: Map.delete(state.projects, project_id)}
    else
      %{state | projects: Map.put(state.projects, project_id, entry)}
    end
  end
end
