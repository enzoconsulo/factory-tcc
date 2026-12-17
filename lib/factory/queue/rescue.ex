defmodule Factory.Queue.Rescue do
  @moduledoc """
  Oban plugin that moves every job stuck in `executing` (because the node died mid-run) back
  to `available`, without intervention.

  `Oban.Lifeline` does the same sweep but discards a stuck job whose `attempt >=
  max_attempts`. Here `max_attempts: 1` on purpose (see `Factory.Queue.Worker`), and Oban
  increments `attempt` at FETCH time, so every stuck job would look exhausted and be
  discarded. A real failure (`perform/1` raised or returned `{:error, _}`) is reported by the
  executor and leaves `executing` immediately, so a row still `executing` after the deadline
  can only mean the process died before reporting — rescuing it to `available` is correct.

  `attempt` is decremented on rescue; otherwise the next fetch (`attempt < max_attempts`)
  would never pick the row up again.
  """

  @behaviour Oban.Plugin

  use GenServer

  require Ecto.Query

  alias Oban.{Job, Peer, Period, Repo}

  defstruct [:conf, :timer, interval: :timer.minutes(1), rescue_after: :timer.minutes(60)]

  @impl Oban.Plugin
  def start_link(opts) do
    {name, opts} = Keyword.pop(opts, :name)

    state = struct!(__MODULE__, opts)

    state = %{
      state
      | interval: Period.to_milliseconds(state.interval),
        rescue_after: Period.to_milliseconds(state.rescue_after)
    }

    GenServer.start_link(__MODULE__, state, name: name)
  end

  @impl Oban.Plugin
  def validate(_opts), do: :ok

  @impl GenServer
  def init(state), do: {:ok, schedule_rescue(state)}

  @impl GenServer
  def terminate(_reason, %__MODULE__{timer: timer}) do
    cancel_timer(timer)
    :ok
  end

  defp cancel_timer(timer) when is_reference(timer) do
    _ = Process.cancel_timer(timer)
    :ok
  end

  defp cancel_timer(_timer), do: :ok

  @impl GenServer
  def handle_info(:rescue, %__MODULE__{} = state) do
    if Peer.leader?(state.conf), do: rescue_jobs(state)

    {:noreply, schedule_rescue(state)}
  end

  defp rescue_jobs(%__MODULE__{conf: conf, rescue_after: rescue_after}) do
    cut = DateTime.add(DateTime.utc_now(), -rescue_after, :millisecond)

    do_release(conf, cut)
  end

  @doc """
  Returns to `available` every job still `executing` whose attempt started before `before`,
  and answers how many. This is the same sweep the plugin does, with the cut chosen by the
  caller: `Factory.Boot` passes the boot time, because on a single node no job started before
  the boot can still be alive. `oban` is the Oban instance (name).
  """
  @spec release_executing(Oban.name(), DateTime.t()) :: non_neg_integer()
  def release_executing(oban \\ Oban, before) do
    oban |> Oban.config() |> do_release(before)
  end

  defp do_release(conf, cut) do
    query = Ecto.Query.where(Job, [j], j.state == "executing" and j.attempted_at < ^cut)

    {count, _} = Repo.update_all(conf, query, set: [state: "available"], inc: [attempt: -1])
    count
  end

  defp schedule_rescue(state) do
    %{state | timer: Process.send_after(self(), :rescue, state.interval)}
  end
end
