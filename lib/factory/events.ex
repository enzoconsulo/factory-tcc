defmodule Factory.Events do
  @moduledoc """
  The engine's event bus.

  Every dispatch reports what it does — start, turn, stop, task transition, quota hit and
  rearm — through `:telemetry.execute/3`. The UI subscribes (`subscribe/0`) and receives each
  event without touching the engine, so accounting never depends on someone remembering to
  record it. `dispatch_turn/2` fires on EVERY turn of `Factory.Agents.Loop`, so money already
  spent stays recorded even if the dispatch is cut before its final event.

  | event | when | carries at least |
  |---|---|---|
  | `[:factory, :dispatch, :start]` | a dispatch starts | `:task_id`, `:role`, `:model` |
  | `[:factory, :dispatch, :turn]` | each loop turn | metadata `:task_id`, `:turn`; measurements `:input_tokens`, `:cache_write_tokens`, `:cache_read_tokens`, `:output_tokens`, `:cost_usd` |
  | `[:factory, :dispatch, :stop]` | the loop ends | `:task_id`, `:outcome`, `:turns`, `:spent_usd` |
  | `[:factory, :task, :transition]` | a task changes state | `:task_id`, `:from`, `:to` |
  | `[:factory, :task, :replan]` | a task is being split by the planner (`phase: :requested`), and the attempt ended (`phase: :done`) | `:task_id`, `:project_id`, `:phase` |
  | `[:factory, :quota, :hit]` | the subscription quota is hit | `:reopens_at` |
  | `[:factory, :quota, :rearm]` | dispatching resumes after a hit | — |

  These fields are a usage contract, not enforced keys: `:telemetry` does not validate shape,
  and the subscriber decides what to require. Measurements are numbers an aggregator can sum
  (only `dispatch_turn/2` has them); metadata is everything else.
  """

  @topic "factory:events"

  @typedoc "An event name: the atom list `:telemetry` uses to match handlers."
  @type name :: [atom(), ...]

  @doc "The Phoenix.PubSub topic where `Factory.Telemetry` forwards events."
  @spec topic() :: String.t()
  def topic, do: @topic

  @doc """
  Subscribes the caller to the bus. It then receives one message per emitted event, in order:

      {:factory, event_name, measurements, metadata}
  """
  @spec subscribe() :: :ok | {:error, term()}
  def subscribe do
    Phoenix.PubSub.subscribe(Factory.PubSub, @topic)
  end

  @doc "Emits a raw event. Prefer the named functions below."
  @spec emit(name(), map(), map()) :: :ok
  def emit(name, measurements \\ %{}, metadata \\ %{}) do
    :telemetry.execute(name, measurements, metadata)
  end

  @doc "A dispatch starts. `metadata` at least: `:task_id`, `:role`, `:model`."
  @spec dispatch_start(map()) :: :ok
  def dispatch_start(metadata), do: emit([:factory, :dispatch, :start], %{}, metadata)

  @doc """
  A loop turn finished. `measurements` carries the cache breakdown (`:input_tokens`,
  `:cache_write_tokens`, `:cache_read_tokens`, `:output_tokens`, `:cost_usd`); `metadata`
  identifies the dispatch and turn (`:task_id`, `:turn`).
  """
  @spec dispatch_turn(map(), map()) :: :ok
  def dispatch_turn(measurements, metadata) do
    emit([:factory, :dispatch, :turn], measurements, metadata)
  end

  @doc "The loop ended. `metadata` at least: `:task_id`, `:outcome`, `:turns`, `:spent_usd`."
  @spec dispatch_stop(map()) :: :ok
  def dispatch_stop(metadata), do: emit([:factory, :dispatch, :stop], %{}, metadata)

  @doc "A task changed state. `metadata` at least: `:task_id`, `:from`, `:to`."
  @spec task_transition(map()) :: :ok
  def task_transition(metadata), do: emit([:factory, :task, :transition], %{}, metadata)

  @doc """
  Replanning of a task: `phase: :requested` right before the planner is asked, `phase: :done`
  once it ended (substitutes written, or the task blocked). `metadata` at least: `:task_id`,
  `:project_id`, `:phase`.
  """
  @spec task_replan(map()) :: :ok
  def task_replan(metadata), do: emit([:factory, :task, :replan], %{}, metadata)

  @doc "The subscription quota was hit. `metadata` at least: `:reopens_at`."
  @spec quota_hit(map()) :: :ok
  def quota_hit(metadata), do: emit([:factory, :quota, :hit], %{}, metadata)

  @doc "The factory rearmed after a quota hit."
  @spec quota_rearm(map()) :: :ok
  def quota_rearm(metadata \\ %{}), do: emit([:factory, :quota, :rearm], %{}, metadata)
end
