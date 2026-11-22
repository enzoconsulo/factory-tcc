defmodule Factory.Agents.Supervisor do
  @moduledoc """
  Supervision tree for in-flight agents, addressed by `{:agent, task_id}`.

  Each agent is a supervised process with an address (`Registry`), an owner
  (`DynamicSupervisor`, `:one_for_one`) and someone who notices when it dies. The work state
  lives in the database, never here, so a process can die at any moment without losing
  anything.

  Children start with `restart: :temporary`: a blind restart would start a new agent with no
  memory of the conversation and pay again for what was already spent. On a non-normal death
  this module only calls `opts[:on_crash]` with `(task_id, reason)`; deciding whether to
  requeue the task belongs to the caller.

  Deaths are detected through `Process.monitor/1` (`:DOWN` fires for any reason, including
  `:kill`, which skips `terminate/2`). Each agent registers itself in the `Registry`, so its
  entry disappears together with it.
  """

  use GenServer

  require Logger

  alias Factory.Agents.Supervisor.Runner

  @registry Factory.Agents.Supervisor.Registry

  @doc "Name of the `Registry` that addresses agents by `{:agent, task_id}`."
  @spec registry() :: atom()
  def registry, do: @registry

  def start_link(opts \\ []) do
    GenServer.start_link(__MODULE__, opts, name: __MODULE__)
  end

  @doc """
  Starts a supervised agent, addressed by `{:agent, task_id}`.

  `function` is the zero-arity function that does the work; it runs AFTER the child's
  `init/1` returns, so starting an agent never blocks the caller.

  ## Options

    * `:on_crash` — `(task_id, reason -> any())`, called when the agent dies with a reason
      other than `:normal`. Without it, the death is only logged.
  """
  @spec start_agent(term(), atom(), (-> any()), keyword()) :: {:ok, pid()} | {:error, term()}
  def start_agent(task_id, role, function, opts \\ []) when is_function(function, 0) do
    GenServer.call(__MODULE__, {:start, task_id, role, function, opts})
  end

  @doc """
  Agents in flight right now, read from the `Registry`.

  Filters by `Process.alive?/1`: the `Registry` cleans its entries through its own monitor,
  and message ordering is only guaranteed per sender/receiver pair, so a dead agent could
  still be listed right after `:on_crash` fires.
  """
  @spec list() :: [%{task_id: term(), role: atom(), pid: pid()}]
  def list do
    @registry
    |> Registry.select([{{:"$1", :"$2", :"$3"}, [], [{{:"$1", :"$2", :"$3"}}]}])
    |> Enum.filter(fn {_key, pid, _role} -> Process.alive?(pid) end)
    |> Enum.map(fn {{:agent, task_id}, pid, role} ->
      %{task_id: task_id, role: role, pid: pid}
    end)
  end

  @doc "Kills the task's agent, if one is in flight."
  @spec stop_agent(term()) :: :ok | {:error, :not_found}
  def stop_agent(task_id) do
    case Registry.lookup(@registry, {:agent, task_id}) do
      [{pid, _role}] ->
        Process.exit(pid, :stopped_by_supervisor)
        :ok

      [] ->
        {:error, :not_found}
    end
  end

  @impl GenServer
  def init(_opts) do
    {:ok, sup} = DynamicSupervisor.start_link(strategy: :one_for_one)
    {:ok, %{sup: sup, monitors: %{}}}
  end

  @impl GenServer
  def handle_call({:start, task_id, role, function, opts}, _from, state) do
    spec = %{
      id: Runner,
      start: {Runner, :start_link, [{@registry, task_id, role, function}]},
      restart: :temporary
    }

    case DynamicSupervisor.start_child(state.sup, spec) do
      {:ok, pid} ->
        # The monitor must exist BEFORE the child runs `function`, otherwise a fast function
        # could finish first and `:DOWN` would arrive as `:noproc`. The runner waits for
        # `:may_run`, sent only after the monitor is in place.
        ref = Process.monitor(pid)
        send(pid, :may_run)
        on_crash = Keyword.get(opts, :on_crash, &log_death/2)
        monitors = Map.put(state.monitors, ref, {task_id, on_crash})
        {:reply, {:ok, pid}, %{state | monitors: monitors}}

      error ->
        {:reply, error, state}
    end
  end

  @impl GenServer
  def handle_info({:DOWN, ref, :process, _pid, reason}, state) do
    case Map.pop(state.monitors, ref) do
      {nil, monitors} ->
        {:noreply, %{state | monitors: monitors}}

      {{_task_id, _on_crash}, monitors} when reason == :normal ->
        {:noreply, %{state | monitors: monitors}}

      {{task_id, on_crash}, monitors} ->
        on_crash.(task_id, reason)
        {:noreply, %{state | monitors: monitors}}
    end
  end

  defp log_death(task_id, reason) do
    Logger.warning(
      "agent of task #{inspect(task_id)} died (#{inspect(reason)}) — returned to the queue, conversation not restarted"
    )
  end

  defmodule Runner do
    @moduledoc false

    # A single agent: registers ITSELF in the Registry and runs the function only after
    # receiving `:may_run` from the Supervisor, once the monitor is in place.

    use GenServer

    def start_link({registry, task_id, role, function}) do
      GenServer.start_link(__MODULE__, {registry, task_id, role, function})
    end

    @impl GenServer
    def init({registry, task_id, role, function}) do
      {:ok, _self} = Registry.register(registry, {:agent, task_id}, role)
      {:ok, function}
    end

    @impl GenServer
    def handle_info(:may_run, function) do
      result = function.()
      {:stop, :normal, result}
    end
  end
end
