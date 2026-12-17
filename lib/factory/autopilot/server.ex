defmodule Factory.Autopilot.Server do
  @moduledoc """
  The autopilot's mechanics: listen for the end of a round, consult
  `Factory.Autopilot.Decision`, persist the state and schedule the wake-up. The decision itself
  lives in `Decision`, which is pure; this module is the I/O around it.

  ## `build_round/2` is the same path as the "Work" button

  `build_round/2` composes `Factory.Queue.Exclusion.batch/2` (builder cap, disjoint `areas`,
  verifier only on a quiet project), which picks WHICH steps to dispatch, with
  `Factory.Queue.Worker.dispatch/3`, which records `ready -> in_progress` on the durable queue.
  It dispatches the WHOLE parallel batch (every ready builder step the scheduler returns, up to
  `:limit`), not just the first. There is no second scheduling algorithm here. It is public and
  callable outside any process; the server calls the same function when the decision is to
  continue. Later steps (`in_testing`/`in_review`) are enqueued by the transitions themselves.
  The worktree sweep it starts first (`Factory.Queue.Workspace.sweep/2`, git) runs in
  `Factory.TaskSupervisor` and is not waited for, so the server never blocks on git (FAB-505.1).
  It starts at most once per `:worktree_round_sweep_ms` per project (default one minute; 0 is
  every round); the first round after the boot or after `enable/3` always starts it.

  ## End of round: the `[:factory, :dispatch, :stop]` event

  The server subscribes to `Factory.Events`, and tracks a SET of tasks in flight (`in_flight`).
  A round is one builder dispatch started by the autopilot; several run at once. It ADVANCES
  (`rounds_done`, `rounds_without_progress`, the next decision) on the stop event of any task
  of the set, which leaves the set, and it re-decides even if others are still running: that is
  what refills the slot that opened. Outcome `:end_turn` counts as finished; a `{:wall, _}`
  outcome (quota hit before any work) does not count as a round without progress; anything
  else does. `round_finished/2` is the same entry point for callers that report the result
  directly. `Decision` can answer `:hold`: launch nothing, wait for what is in flight.

  ## Replanning stops the autopilot (FAB-405.3)

  A task that cannot continue is split by the planner (`Factory.Queue.Worker.exhausted/3`),
  which announces it with `[:factory, :task, :replan]` (`phase: :requested`, then `:done`). The
  server keeps the ids of this project tasks being split; while the list is not empty the
  decision `replan_requested?` is true and it answers `{:stop, :replanning}` - the planner
  decides the size, not the autopilot. With no round in flight the stop is immediate; with one,
  it comes at the end of that round (the decision is only valid between rounds).

  The brake lifts with the planner's own `:done` event (substitutes written, or the replan
  refused and the task blocked): an autopilot that stopped for `:replanning` and was not
  disabled by the user meanwhile resumes by itself, within the same cap and rounds. The queue
  promotes the substitutes that have nothing to wait for BEFORE emitting `:done`, so the
  resumed autopilot finds them dispatchable. The first stop reason is kept: a later
  re-evaluation of a stopped server never overwrites it with `:disabled`.

  ## A replan that died does not lock the autopilot (FAB-704.6)

  Only `:done` takes an id out of `replanning`, and a replan that dies with the VM never emits
  it. So the file records the VM (`System.pid/0`): a `replanning` written by another VM (or by
  a file without it) is discarded on load, since a replan runs inside a process of the VM and
  none survives a restart. Within the same VM, every evaluation first reconciles the list with
  the database: an id whose task no longer exists, is `cancelled` (replanned) or has a `ladder`
  cycle with outcome `blocked` (replan refused) leaves it; if that empties the list of an
  autopilot stopped for `:replanning`, it resumes as on `:done`.

  ## A stop keeps counting what is still in flight (FAB-704.6)

  A stop does not empty `in_flight`: the tasks still running end later, and their spend and
  round must reach the caps. A stop event of a task of the set with the autopilot stopped adds
  its spend, counts the round, takes it out of the set and persists, WITHOUT re-deciding (the
  first stop reason stays). The heartbeat keeps running while the set is not empty, and
  `enable/3` inherits the set, so what still runs reserves its estimate and its round.

  ## Every dispatch of the project counts toward the spend cap

  A rejected task returns to `in_progress` with its builder re-enqueued by
  `Factory.Queue.Worker`, never passing through `build_round/1`. Its dispatch also emits the
  stop event, and its `spent_usd` must hit the same cap, otherwise the cap would only protect
  the first round of each task. So a stop event for ANY other task of the SAME project (checked
  in the database, since the event carries only `task_id`) adds just its `spent_usd` to
  `total_spent` and persists, without touching `rounds_done` or re-deciding. Events of other
  projects, of a task that no longer exists, or without a `task_id`, add nothing (and do not
  enter `task_spend`).

  This holds with the autopilot stopped too (FAB-704.8): `total_spent` survives a stop and a
  restart, so what runs while it is off (a reviewer after `:spend_cap`, a replan) must be in it
  when it is enabled again with the same cap. Planning, which emits no dispatch event, is read
  by difference against the last look (`planning_seen`, persisted and kept by `enable/3` once
  the project has spent), so what it cost while stopped joins on the first look after enabling.

  ## The in-flight set does not depend on never losing an event (FAB-704.3)

  A task leaves `in_flight` by its stop event, and some paths emit none (a job discarded, an
  exception before the agent). While the set is not empty a `:reconcile` heartbeat (60 s) runs
  `Worker.ensure_jobs/1` and takes out every task that is no longer `in_progress` through the
  same path as a real end of round (`spent: 0`); a late event of it then only adds its spend.
  A `{:wall, _}` stop event does NOT end the round: the job comes back, so the task stays in
  the set, only its spend is added and the decision runs again (that is what sleeps on a quota
  hit). Three consecutive `build_round/2` errors stop the autopilot with `:failure`.

  ## A free slot is refilled on the event that freed it (FAB-704.4)

  The server also listens to `[:factory, :task, :transition]` (it carries the `project_id`). A
  transition `-> :ready` of a task of this project, with the autopilot enabled and not sleeping,
  schedules ONE `:refill` (a flag keeps a burst of promotions to a single `build_round/2`), and
  `:refill` runs the same `evaluate_and_act/1`. The reviewer's `done` promotes the dependents
  AFTER its own transition: reacting to `-> :done` would decide while the dependent is still
  `backlog`, see no work and stop with `:no_ready_task` (measured on the bench's chain), so the
  event that matters is the promotion itself. The 5 s `:retry` stays only as the safety net for
  an empty in-flight set.

  ## Waking up after a quota hit, without a hot loop

  While sleeping on a quota hit the autopilot wakes either on `[:factory, :quota, :rearm]`
  (the normal path) or on a `:wake_up` scheduled at `reopens_at` as a safety net.
  `Factory.Quota` only rearms at `reopens_at + margin`, so `wake_delay/2` never schedules a
  delay `<= 0` — it falls back to a floor (`min_rewake_ms`) when the time has passed.

  ## The machine and the quota shrink the launch (FAB-503.4)

  The builder cap is declared (`Factory.Tasks.Scheduler.default_max_builders/0`, the machine's
  plan); the autopilot only REDUCES it. `build_situation/3` carries `capacity:` with three
  rooms, read at each decision: `memory_room` (`Factory.Capacity.memory_room/2` of the free
  memory now; `:free_memory` seam), `quota_room` (when `Factory.Quota.peak_utilization/2` of
  the last utilisation a session reported passes `:quota_hold_utilization`, default 0.92, the
  launches go ONE AT A TIME: 1 with nothing in flight, else 0) and `wall_room`. A room at 0
  holds with something in flight and, with nothing, looks again in
  `Decision.capacity_wait_ms/0` - never a stop.

  The utilisation is a prediction, so it only narrows the launch and never empties it: the
  reading is renewed by a session that ends, and a window can stay above the hold for days (the
  7-day one) or report 1.0 while calls are still served. Launching nothing would leave the
  autopilot waiting, with no session to renew the reading, until that window resets. One at a
  time, at most one session meets the wall, and the wall itself is what stops the launches
  (`{:sleep, reopens_at}`, with its reason).

  ## The elastic limit: down at once, up slowly (FAB-503.7)

  `elastic` holds the ELASTIC LIMIT (`Decision.elastic/0`), between 1 and the boot plan (`nil` =
  the whole plan; the file keeps it under the old `wall_slots` key; the
  `:plan` option is the test seam of `Scheduler.default_max_builders/0`). The rules are pure, in
  `Decision` (`shrink_on_wall/2`, `memory_guard/5`, `grow_on_task/3`, `memory_reading/2`); this
  module only calls them at the decision points that already exist, reading `:memsup` once per
  decision (the `:free_memory` seam), and never with the autopilot disabled.

  Down, always on: each wall (a `{:wall, _}` stop event, a round reported with `wall?: true`, or
  the first sleep of a quota hit nobody reported as a wall) halves the CURRENT limit (7 -> 3 ->
  1); free memory below the `Factory.Capacity` floor with sessions in flight brings it down to
  what is in flight. No session in flight is ever cut.

  Up, with the "grow back" toggle (`set_grow_back/2`, on by default, persisted): one slot per
  task that finishes, or one slot after `Decision.room_readings/0` heartbeats (`:reconcile`) in
  a row with room for one more session; after a descent `Decision.cooldown_readings/0`
  heartbeats count for nothing. Off, the limit stays where it fell; `restore_capacity/1` lifts it
  at once. Free memory keeps barring launches (`memory_room`) whatever the toggle says. The
  limit, its reason, the streaks and the toggle are persisted; the public state carries
  `capacity` with the text the panel shows.

  ## Foundation only (FAB-704.7)

  `enable/4` with `foundation_only: true` (the box beside the spend cap in the UI) launches only
  the foundation layer and stops with `:foundation_done` once all of it is terminal, with how
  many finished and how many blocked in `stop_detail` (`Factory.Autopilot.Decision.foundation/1`,
  rule 3b). The layer comes from the same snapshot as the decision and reaches `build_round/2`
  as `:only`, so the dependents promoted meanwhile stay `ready`, untouched. The option is
  persisted with the rest (it survives the resume after a quota wall and a restart) and is reset
  by every `enable`. The `:replanning` stop names the tasks being split in `stop_detail`.

  ## Foundation and then continue (FAB-704.8)

  `enable/4` with `then_spend_cap:` and `then_max_rounds:` beside `foundation_only: true` (both
  or neither, `Decision.enable_then/2`; one alone is `{:error, [:then_incomplete]}`) turns the
  end of the foundation into a verdict (`Decision.foundation_verdict/2`) instead of a stop:
  passed, the SAME autopilot goes on with no new enable, with the long run's caps and its spend
  and rounds counted from zero (`Decision.turn_to_long_run/2`; what the foundation used stays in
  `foundation_verdict`); failed, it stops with `:foundation_failed` and the rule and the task in
  `stop_detail`. Environment walls (`{:wall, :environment}` stop events) are counted per task in
  `foundation_run.walls` while `foundation_only?` holds, since the worker keeps its own streak only in
  `:persistent_term`. The option, the walls and the verdict are persisted; a file without them
  loads as "no option".

  ## Naming and persistence

  One autopilot per project, registered with `{:global, ...}` (`name/1`) so it can be found
  again between LiveView mounts without a supervised `Registry`; tests pass `name: nil`. State
  is persisted as one JSON file per `project_id` under `directory/0` and reloaded in `init/1`,
  so it survives restarts. That includes the tasks being replanned, the spend per task and the
  wall attempts: without them a restart during a replan would dispatch while the planner is still
  splitting the task. `Factory.Boot` restarts the processes whose file says `"enabled?": true`.
  """

  use GenServer

  require Logger

  import Ecto.Query, only: [from: 2]

  alias Factory.Autopilot.Decision
  alias Factory.Autopilot.History
  alias Factory.Capacity
  alias Factory.Conception.Phases
  alias Factory.Events
  alias Factory.Projects.Project
  alias Factory.Queue.Exclusion
  alias Factory.Queue.Worker
  alias Factory.Queue.Workspace
  alias Factory.Quota
  alias Factory.Repo
  alias Factory.Tasks.Cycle
  alias Factory.Tasks.Scheduler
  alias Factory.Tasks.Task
  alias Factory.Tasks.Transition

  @default_directory "priv/autopilot"
  # Includes `:in_progress`: the worker transitions a task out of it BEFORE emitting the stop
  # event, so what is left there when this module queries is rework the queue re-enqueued on
  # its own, outside `build_round/1`. Without it the autopilot would see no work and finish.
  @waiting_states [:ready, :in_progress, :in_testing, :in_review]
  @mutex_wait_ms :timer.seconds(5)
  @unknown_time_wait_ms :timer.minutes(1)
  # The heartbeat while something is in flight (see "The in-flight set" in the moduledoc).
  @reconcile_ms :timer.seconds(60)
  # Consecutive `build_round/2` errors that stop the autopilot with `:failure`.
  @max_build_errors 3
  # Safety net against a hot loop between `reopens_at` and `Factory.Quota.margin/0`.
  @default_min_rewake :timer.seconds(30)
  # Above this utilisation of any live quota window, nothing new is launched (FAB-503.4).
  @default_quota_hold 0.92
  @default_round_sweep_ms 60_000
  # What `Decision.turn_to_long_run/2` resets when the foundation passes (FAB-704.8).
  @counters [:spend_cap, :max_rounds, :total_spent, :rounds_done, :rounds_without_progress]

  @typedoc "What the UI shows: both caps, what was consumed, and the wake-up when sleeping."
  @type public_state :: %{
          enabled?: boolean(),
          spend_cap: number() | nil,
          max_rounds: pos_integer() | nil,
          total_spent: number(),
          rounds_done: non_neg_integer(),
          rounds_without_progress: non_neg_integer(),
          sleeping_until: DateTime.t() | nil,
          stop_reason: atom() | nil,
          stop_detail: String.t() | nil,
          foundation_only?: boolean(),
          then: Decision.then() | nil,
          foundation_verdict: Decision.verdict() | nil,
          capacity: %{
            limit: pos_integer() | nil,
            plan: pos_integer(),
            grow_back?: boolean(),
            text: String.t() | nil
          }
        }

  defstruct project_id: nil,
            directory: nil,
            min_rewake_ms: @default_min_rewake,
            enabled?: false,
            spend_cap: nil,
            max_rounds: nil,
            total_spent: 0,
            rounds_done: 0,
            rounds_without_progress: 0,
            sleeping_until: nil,
            stop_reason: nil,
            stop_detail: nil,
            # "Foundation only" (FAB-704.7) and, FAB-704.8, the long run's caps, the environment
            # walls per task and the verdict: one field, since one more key would pass the 32 of a
            # flat map.
            foundation_run: %{only?: false, then: nil, walls: %{}, verdict: nil},
            task_spend: %{},
            in_flight: MapSet.new(),
            replanning: [],
            wall_attempts: 0,
            build_errors: 0,
            reconcile_timer: nil,
            refill_pending?: false,
            # The elastic limit (`Decision.elastic/0`): limit, cooldown, streak and why.
            elastic: %{limit: nil, cooldown: 0, streak: 0, why: nil},
            grow_back?: true,
            plan: &Scheduler.default_max_builders/0,
            # The `:memsup` reading of the message being handled (one per decision), never persisted.
            reading: nil,
            quota: Quota,
            free_memory: :unknown,
            # Test seams: the function that builds a round and the delays of `:retry`/`:reconcile`.
            build_fun: &__MODULE__.build_round/2,
            promote_fun: &Transition.promote_ready/1,
            planning_seen: nil,
            retry_ms: @mutex_wait_ms,
            reconcile_ms: @reconcile_ms

  ## Public API

  @doc "The stable (`:global`) name of a project's autopilot."
  @spec name(term()) :: {:global, {module(), term()}}
  def name(project_id), do: {:global, {__MODULE__, project_id}}

  @doc """
  Starts a project's autopilot. `opts` requires `:project_id`; accepts `:name` (`nil` for an
  unregistered process), `:dir` (persistence, default `directory/0`) and `:min_rewake_ms`
  (hot-loop floor, default #{@default_min_rewake}ms).
  """
  @spec start_link(keyword()) :: GenServer.on_start()
  def start_link(opts) do
    project_id = Keyword.fetch!(opts, :project_id)

    case Keyword.get(opts, :name, name(project_id)) do
      nil -> GenServer.start_link(__MODULE__, opts)
      registered_name -> GenServer.start_link(__MODULE__, opts, name: registered_name)
    end
  end

  @doc "The autopilot state directory, configurable — default `#{@default_directory}`."
  @spec directory() :: Path.t()
  def directory, do: Application.get_env(:factory, :autopilot_dir) || @default_directory

  @doc """
  Enables the autopilot with both mandatory brakes (`Factory.Autopilot.Decision.enable/2`).
  On success it evaluates the decision right away, starting the first round if there is work.
  `opts`: `foundation_only: true` launches only the foundation layer and stops when it is done
  (see "Foundation only"); absent, it is off. With it, `then_spend_cap:` and `then_max_rounds:`
  continue after a passed foundation (see "Foundation and then continue").
  """
  @spec enable(GenServer.server(), number() | nil, pos_integer() | nil, keyword()) ::
          {:ok, public_state()} | {:error, [atom(), ...]}
  def enable(server, spend_cap, max_rounds, opts \\ []) do
    GenServer.call(server, {:enable, spend_cap, max_rounds, opts})
  end

  @doc "Disables the autopilot. Does NOT cut the round in flight; its end finds `enabled?: false`."
  @spec disable(GenServer.server()) :: :ok
  def disable(server), do: GenServer.call(server, :disable)

  @doc """
  The "grow back" toggle of the elastic limit (see the moduledoc): on, the limit climbs back by
  itself; off, it stays where it fell. Persisted.
  """
  @spec set_grow_back(GenServer.server(), boolean()) :: public_state()
  def set_grow_back(server, on?) when is_boolean(on?),
    do: GenServer.call(server, {:grow_back, on?})

  @doc "Lifts the elastic limit at once (back to the plan) and launches what now fits."
  @spec restore_capacity(GenServer.server()) :: public_state()
  def restore_capacity(server), do: GenServer.call(server, :restore_capacity)

  @doc "The current public state — what the UI shows."
  @spec state(GenServer.server()) :: public_state()
  def state(server), do: GenServer.call(server, :state)

  @doc """
  Reports the end of a round directly. `result` accepts `:spent` (default 0), `:finished?`,
  `:failed?`, `:wall?` (a round stopped by a quota hit before any work does not count as a
  round without progress) and `:replan_requested?` (all default `false`). Consults the decision
  and acts — the same path the `[:factory, :dispatch, :stop]` event uses.
  """
  @spec round_finished(GenServer.server(), map()) :: public_state()
  def round_finished(server, result \\ %{}) do
    GenServer.call(server, {:round_finished, result})
  end

  @doc """
  Builds one round — see `@moduledoc`: dispatches every ready builder step of the parallel
  batch, in the scheduler's order, at most `opts[:limit]` of them (an integer >= 1; default all).
  `opts[:only]` (a list of task ids) leaves out every other `ready` task (the foundation layer,
  FAB-704.7); the tasks already running still count.
  Tasks already `in_progress` still count toward the builder cap and the areas, so only the free
  slots are filled. `:no_work` means nothing is dispatchable NOW: either no ready task, or the
  `areas`/quiet-verifier lock is holding the next builder for now. If a dispatch fails after
  others succeeded, the ones that succeeded are returned and a warning is logged.
  """
  @spec build_round(term(), keyword()) :: {:ok, [Task.t(), ...]} | :no_work | {:error, term()}
  def build_round(project_id, opts \\ []) do
    with :ok <- Factory.Conception.ensure_plannable(project_id),
         :ok <- sweep_worktrees(project_id, opts),
         :ok <- restore_jobs(project_id),
         [_ | _] = steps <- next_dispatches(project_id, opts) do
      dispatch_all(steps, [])
    else
      _no_work -> :no_work
    end
  end

  # Before a batch is built, the sweep of the worktrees of tasks that stopped is STARTED (a no-op in
  # `:shared`), in `Factory.TaskSupervisor`, and the round does not wait for it (FAB-505.1): the
  # sweep is git under the project gate and passed 5 s on a loaded disk; run here it held the
  # autopilot's process, and every `state/1` (the UI, `History`) timed out. The order with the
  # launch is not needed: the sweep never touches the worktree of a live task, it and the job
  # take turns at the project gate, and a dispatch that finds the disk still low waits (a wall,
  # no attempt). `opts[:sweep]` carries the `Workspace.sweep/2` options. Never stops the round.
  #
  # It starts at most once per `:worktree_round_sweep_ms` per project: the round is consulted every
  # few seconds and this sweep is only the safety net (the worker sweeps when a task stops, the
  # boot once), yet started on every round it held the project gate a tenth of the time.
  defp sweep_worktrees(project_id, opts) do
    sweep_opts = Keyword.get(opts, :sweep, [])

    with :worktree <- Workspace.isolation(sweep_opts),
         true <- round_sweep_due?(project_id, round_sweep_ms(opts)),
         %Project{} = project <- Repo.get(Project, project_id) do
      sweep = fn -> Workspace.sweep(project, sweep_opts) end
      _ = Elixir.Task.Supervisor.start_child(Factory.TaskSupervisor, sweep)
    end

    :ok
  end

  # `opts[:round_sweep_ms]`, else the config; anything that is not an integer >= 0 is the default.
  defp round_sweep_ms(opts) do
    configured = Application.get_env(:factory, :worktree_round_sweep_ms, @default_round_sweep_ms)

    case Keyword.get(opts, :round_sweep_ms, configured) do
      interval when is_integer(interval) and interval >= 0 -> interval
      _ -> @default_round_sweep_ms
    end
  end

  # The monotonic time the last round sweep of the project started, one `:persistent_term` key per
  # project since `build_round/2` runs outside any process too. It does not survive a restart, and
  # losing it costs one sweep. An interval of 0 sweeps on every round and keeps no mark.
  defp round_sweep_due?(_project_id, 0), do: true

  defp round_sweep_due?(project_id, interval) do
    key = round_sweep_key(project_id)
    now = System.monotonic_time(:millisecond)

    case :persistent_term.get(key, nil) do
      last when is_integer(last) and now - last < interval ->
        false

      _ ->
        :persistent_term.put(key, now)
        true
    end
  end

  # Enabling the autopilot forgets the mark: its first round sweeps.
  defp forget_round_sweep(project_id) do
    _ = :persistent_term.erase(round_sweep_key(project_id))
    :ok
  end

  defp round_sweep_key(project_id), do: {__MODULE__, :round_sweep, project_id}

  # A task whose agent died (Stop, a crash) is left `in_progress` with its job completed; only
  # `ready` tasks are dispatched, so without this it would never run again. Never stops a round.
  defp restore_jobs(project_id) do
    ensured = Worker.ensure_jobs(project_id)

    if ensured != [] do
      Logger.info("autopilot: #{length(ensured)} task(s) of project #{project_id} got a job back")
    end

    :ok
  rescue
    exception ->
      Logger.warning("autopilot: ensure_jobs failed: #{Exception.message(exception)}")
      :ok
  end

  defp next_dispatches(project_id, opts) do
    limit = Keyword.get(opts, :limit)

    steps =
      project_id
      |> load_tasks()
      |> in_scope(Keyword.get(opts, :only))
      |> Exclusion.batch()
      |> Enum.filter(&(&1.role == :builder and &1.task.status == :ready))

    if limit, do: Enum.take(steps, limit), else: steps
  end

  # Out of scope only means "not launched now": a running task keeps counting toward the cap and
  # the areas.
  defp in_scope(tasks, nil), do: tasks

  defp in_scope(tasks, ids) do
    Enum.reject(tasks, &(&1.status == :ready and &1.id not in ids))
  end

  defp dispatch_all([], done), do: {:ok, Enum.reverse(done)}

  defp dispatch_all([step | rest], done) do
    case Worker.dispatch(step.task.id, :in_progress) do
      {:ok, task} ->
        dispatch_all(rest, [task | done])

      {:error, reason} when done == [] ->
        {:error, reason}

      {:error, reason} ->
        Logger.warning(
          "autopilot: dispatch of #{step.task.id} failed after #{length(done)} succeeded: " <>
            inspect(reason)
        )

        {:ok, Enum.reverse(done)}
    end
  end

  defp load_tasks(project_id) do
    Repo.all(
      from(t in Task, where: t.project_id == ^project_id, preload: [:areas, :dependencies])
    )
  end

  ## GenServer

  @impl GenServer
  def init(opts) do
    project_id = Keyword.fetch!(opts, :project_id)
    directory = Keyword.get(opts, :dir, directory())
    min_rewake_ms = Keyword.get(opts, :min_rewake_ms, @default_min_rewake)

    _ = Events.subscribe()

    state =
      %__MODULE__{
        project_id: project_id,
        directory: directory,
        min_rewake_ms: min_rewake_ms,
        build_fun: Keyword.get(opts, :build_fun, &__MODULE__.build_round/2),
        promote_fun: Keyword.get(opts, :promote_fun, &Transition.promote_ready/1),
        retry_ms: Keyword.get(opts, :retry_ms, @mutex_wait_ms),
        reconcile_ms: Keyword.get(opts, :reconcile_ms, @reconcile_ms),
        quota: Keyword.get(opts, :quota, Quota),
        plan: Keyword.get(opts, :plan, &Scheduler.default_max_builders/0),
        free_memory: Keyword.get_lazy(opts, :free_memory, &default_free_memory/0)
      }
      |> load_persisted()

    {:ok, state, {:continue, :resume}}
  end

  @impl GenServer
  # A persisted `in_flight` means rounds had not ended when the process died. Only the tasks
  # still `in_progress` stay in the set; if any, do not decide blindly (their real stop event
  # moves the autopilot on), otherwise evaluate.
  def handle_continue(:resume, %{enabled?: true, in_flight: in_flight} = state)
      when in_flight != %MapSet{} do
    {:noreply, resume_with_rounds_in_flight(state)}
  end

  # A persisted sleep: keep sleeping until then WITHOUT re-reading the live quota, which is
  # memory-only and may have forgotten the hit across a restart.
  def handle_continue(:resume, %{enabled?: true, sleeping_until: time} = state)
      when not is_nil(time) do
    {:noreply, resume_sleeping(state, time)}
  end

  def handle_continue(:resume, %{enabled?: true} = state) do
    {:noreply, evaluate_and_act(state)}
  end

  # Stopped with tasks still running: the heartbeat keeps the set honest (FAB-704.6).
  def handle_continue(:resume, state), do: {:noreply, arm_reconcile(state)}

  defp resume_with_rounds_in_flight(state) do
    ids = MapSet.to_list(state.in_flight)

    still =
      from(t in Task, where: t.id in ^ids and t.status == :in_progress, select: t.id)
      |> Repo.all()
      |> MapSet.new()

    if MapSet.size(still) == 0 do
      evaluate_and_act(%{state | in_flight: still})
    else
      arm_reconcile(%{state | in_flight: still})
    end
  end

  # The suite sets `:autopilot_free_memory` to `:unknown`: the host's free memory must not decide
  # its tests (the reducer is covered with the `:free_memory` option).
  defp default_free_memory,
    do: Application.get_env(:factory, :autopilot_free_memory, &Capacity.free_mb/0)

  # One heartbeat at a time, and only while something is in flight.
  defp arm_reconcile(%{reconcile_timer: nil, in_flight: in_flight} = state) do
    if MapSet.size(in_flight) == 0 do
      state
    else
      %{state | reconcile_timer: Process.send_after(self(), :reconcile, state.reconcile_ms)}
    end
  end

  defp arm_reconcile(state), do: state

  # The heartbeat: restore missing jobs, then close the slot of every task that is no longer
  # `in_progress` as an ordinary end of round.
  defp reconcile(state) do
    restore_jobs(state.project_id)
    ids = MapSet.to_list(state.in_flight)

    in_progress =
      from(t in Task, where: t.id in ^ids and t.status == :in_progress, select: t.id)
      |> Repo.all()
      |> MapSet.new()

    existing = from(t in Task, where: t.id in ^ids, select: t.id) |> Repo.all() |> MapSet.new()

    ids
    |> Enum.reject(&MapSet.member?(in_progress, &1))
    |> Enum.sort()
    |> Enum.reduce(state, fn id, acc ->
      apply_round_finished(acc, %{task_id: id, finished?: MapSet.member?(existing, id), spent: 0})
    end)
  end

  # In the future: only reschedule the `:wake_up` and keep `sleeping_until` (not a new wall
  # attempt). Already past: the saved sleep expired, follow the normal path.
  defp resume_sleeping(state, time) do
    if DateTime.compare(time, DateTime.utc_now()) == :gt do
      schedule_wake_up(state, time)
      state
    else
      evaluate_and_act(%{state | sleeping_until: nil})
    end
  end

  @impl GenServer
  def handle_call({:enable, spend_cap, max_rounds, opts}, _from, state) do
    foundation_only? = Keyword.get(opts, :foundation_only, false) == true

    case enable_config(spend_cap, max_rounds, foundation_only?, opts) do
      {:ok, config, then} ->
        :ok = forget_round_sweep(state.project_id)

        new_state =
          %{
            state
            | enabled?: true,
              spend_cap: config.spend_cap,
              max_rounds: config.max_rounds,
              stop_reason: nil,
              stop_detail: nil,
              foundation_run: %{only?: foundation_only?, then: then, walls: %{}, verdict: nil},
              task_spend: %{},
              sleeping_until: nil,
              total_spent: with_planning(state),
              planning_seen: planning_baseline(state)
          }
          |> evaluate_and_act()

        {:reply, {:ok, public(new_state)}, new_state}

      {:error, reasons} ->
        {:reply, {:error, reasons}, state}
    end
  end

  @impl GenServer
  def handle_call(:disable, _from, state) do
    # The user's choice beats a pending automatic resume after a replan.
    reason = if state.stop_reason == :replanning, do: :disabled, else: state.stop_reason
    new_state = persist(%{state | enabled?: false, sleeping_until: nil, stop_reason: reason})
    {:reply, :ok, new_state}
  end

  @impl GenServer
  def handle_call(:state, _from, state), do: {:reply, public(state), state}

  def handle_call({:grow_back, on?}, _from, state) do
    new_state = persist(%{state | grow_back?: on?, elastic: %{state.elastic | streak: 0}})
    {:reply, public(new_state), new_state}
  end

  def handle_call(:restore_capacity, _from, state) do
    new_state = put_elastic(state, Decision.elastic())

    new_state =
      if new_state.enabled? and is_nil(new_state.sleeping_until),
        do: evaluate_and_act(new_state),
        else: persist(new_state)

    {:reply, public(new_state), new_state}
  end

  @impl GenServer
  def handle_call({:round_finished, result}, _from, state) do
    new_state = apply_round_finished(state, result)
    {:reply, public(new_state), new_state}
  end

  @impl GenServer
  def handle_info({:factory, [:factory, :dispatch, :stop], _measurements, metadata}, state) do
    task_id = Map.get(metadata, :task_id)
    state = count_foundation_wall(state, task_id, Map.get(metadata, :outcome))

    cond do
      MapSet.member?(state.in_flight, task_id) ->
        state = record_task_spend(state, task_id, metadata)
        result = Map.put(result_from_event(metadata), :task_id, task_id)

        if result.wall? do
          # The job comes back: the task stays in the set and no round is counted.
          {:noreply, apply_wall(state, result)}
        else
          {:noreply, apply_round_finished(state, result)}
        end

      same_project_task?(state, task_id) ->
        state = record_task_spend(state, task_id, metadata)
        {:noreply, add_project_spend(state, metadata)}

      true ->
        {:noreply, state}
    end
  end

  # The main wake-up path after a quota hit: only when actually sleeping.
  def handle_info(
        {:factory, [:factory, :quota, :rearm], _measurements, _metadata},
        %{enabled?: true, sleeping_until: time} = state
      )
      when not is_nil(time) do
    {:noreply, evaluate_and_act(%{state | sleeping_until: nil})}
  end

  # A task of this project is being split (or finished being split): see the moduledoc.
  def handle_info(
        {:factory, [:factory, :task, :replan], _measurements,
         %{project_id: project_id, task_id: task_id, phase: phase}},
        %{project_id: project_id} = state
      ) do
    {:noreply, track_replanning(state, task_id, phase)}
  end

  # A task of this project became `ready` (a reviewer's `done` promoted a dependent): there is
  # something to dispatch, re-decide once per burst. See "A free slot is refilled".
  def handle_info(
        {:factory, [:factory, :task, :transition], _measurements,
         %{project_id: project_id, to: :ready}},
        %{project_id: project_id, enabled?: true, sleeping_until: nil, refill_pending?: false} =
          state
      ) do
    send(self(), :refill)
    {:noreply, %{state | refill_pending?: true}}
  end

  def handle_info({:factory, _name, _measurements, _metadata}, state), do: {:noreply, state}

  def handle_info(:refill, state),
    do: {:noreply, evaluate_and_act(%{state | refill_pending?: false})}

  def handle_info(:wake_up, state),
    do: {:noreply, evaluate_and_act(%{state | sleeping_until: nil})}

  def handle_info(:retry, state), do: {:noreply, evaluate_and_act(state)}

  def handle_info(:reconcile, state) do
    state = %{state | reconcile_timer: nil}

    if MapSet.size(state.in_flight) == 0 do
      {:noreply, state}
    else
      state = %{state | reading: {:read, read_free(state.free_memory)}}
      state = state |> reconcile() |> heartbeat_reading() |> arm_reconcile()
      {:noreply, %{state | reading: nil}}
    end
  end

  # Both brakes and, with "foundation only", the long run's caps (both or neither).
  defp enable_config(spend_cap, max_rounds, foundation_only?, opts) do
    then =
      if foundation_only?,
        do: Decision.enable_then(opts[:then_spend_cap], opts[:then_max_rounds]),
        else: {:ok, nil}

    case {Decision.enable(spend_cap, max_rounds), then} do
      {{:ok, config}, {:ok, then}} -> {:ok, config, then}
      {main, then} -> {:error, errors(main) ++ errors(then)}
    end
  end

  defp errors({:error, reasons}), do: reasons
  defp errors({:ok, _value}), do: []

  # A project that has not spent through the autopilot yet starts from what planning cost: that
  # run emits no dispatch event, so the cap would otherwise ignore it. Assigned, not added, so
  # enabling twice before the first round counts it once.
  defp with_planning(%{total_spent: 0, rounds_done: 0} = state),
    do: History.planning_spent(state.project_id)

  defp with_planning(state), do: state.total_spent

  # Only where `with_planning/1` assigned the whole planning cost is the baseline retaken; any
  # other enable keeps the last look, so planning paid while stopped joins on the first look.
  defp planning_baseline(%{total_spent: 0, rounds_done: 0}), do: nil
  defp planning_baseline(state), do: state.planning_seen

  # An environment wall while the foundation runs (FAB-704.8): counted for the verdict, persisted
  # here because the worker's streak lives only in `:persistent_term`. The task is checked to be of
  # this project; whether it is of the layer is the verdict's to say.
  defp count_foundation_wall(
         %{enabled?: true, foundation_run: %{only?: true}} = state,
         task_id,
         {:wall, :environment}
       )
       when not is_nil(task_id) do
    if MapSet.member?(state.in_flight, task_id) or same_project_task?(state, task_id) do
      walls = Map.update(state.foundation_run.walls, task_id, 1, &(&1 + 1))
      persist(put_run(state, :walls, walls))
    else
      state
    end
  end

  defp count_foundation_wall(state, _task_id, _outcome), do: state

  # The round's own measurement: what each task cost in this run, so that the estimate can use
  # the mean of the tasks that finished here before falling back to the project history.
  defp record_task_spend(state, task_id, metadata) when not is_nil(task_id) do
    spent = Map.get(metadata, :spent_usd, 0)
    %{state | task_spend: Map.update(state.task_spend, task_id, spent / 1, &(&1 + spent))}
  end

  defp record_task_spend(state, _task_id, _metadata), do: state

  defp track_replanning(state, task_id, :requested) do
    state = persist(%{state | replanning: Enum.uniq([task_id | state.replanning])})

    if state.enabled? and MapSet.size(state.in_flight) == 0 and is_nil(state.sleeping_until) do
      evaluate_and_act(state)
    else
      state
    end
  end

  # The planner is done (substitutes written, or the replan refused and the task blocked): the
  # brake it put on lifts. An autopilot that stopped for `:replanning` and was not disabled by
  # the user since resumes on its own, with the SAME cap and rounds.
  defp track_replanning(state, task_id, _done) do
    state = persist(%{state | replanning: List.delete(state.replanning, task_id)})

    if brake_lifted?(state), do: evaluate_and_act(lift_brake(state)), else: state
  end

  defp brake_lifted?(state),
    do: not state.enabled? and state.stop_reason == :replanning and state.replanning == []

  defp lift_brake(state), do: %{state | enabled?: true, stop_reason: nil, stop_detail: nil}

  # A replan that ended without its `:done` reaching this process (see the moduledoc): its id
  # leaves `replanning` when the database already shows the end. Lifting the brake here is the
  # same as on `:done`; the evaluation in course then decides with it lifted.
  defp reconcile_replanning(%{replanning: []} = state, _tasks), do: state

  defp reconcile_replanning(state, tasks) do
    by_id = Map.new(tasks, &{&1.id, &1})
    refused = refused_replans(state.replanning)

    ended =
      Enum.filter(state.replanning, fn id ->
        case Map.get(by_id, id) do
          nil -> true
          %Task{status: :cancelled} -> true
          _other -> MapSet.member?(refused, id)
        end
      end)

    if ended == [] do
      state
    else
      state = persist(%{state | replanning: state.replanning -- ended})
      if brake_lifted?(state), do: lift_brake(state), else: state
    end
  end

  defp refused_replans(ids) do
    from(c in Cycle,
      where: c.task_id in ^ids and c.role == "ladder" and c.outcome == "blocked",
      select: c.task_id
    )
    |> Repo.all()
    |> MapSet.new()
  end

  defp result_from_event(metadata) do
    outcome = Map.get(metadata, :outcome)

    %{
      spent: Map.get(metadata, :spent_usd, 0),
      finished?: outcome == :end_turn,
      failed?: outcome == :error,
      wall?: wall_outcome?(outcome),
      replan_requested?: false
    }
  end

  defp wall_outcome?({:wall, _reason}), do: true
  defp wall_outcome?(_other), do: false

  # Spend of a dispatch the autopilot did not start (rework re-enqueued by the queue) still
  # counts toward the cap, as long as it belongs to this project.
  defp add_project_spend(state, metadata) do
    spent = Map.get(metadata, :spent_usd, 0)
    persist(%{state | total_spent: state.total_spent + spent})
  end

  defp same_project_task?(_state, nil), do: false

  defp same_project_task?(state, task_id) do
    case Repo.get(Task, task_id) do
      %Task{project_id: project_id} -> project_id == state.project_id
      nil -> false
    end
  end

  # A wall is not the end of the round: only the spend counts, and the decision runs again
  # (only while enabled: a stopped autopilot just counts, see the moduledoc).
  defp apply_wall(state, result) do
    %{state | total_spent: state.total_spent + Map.get(result, :spent, 0)}
    |> shrink_after_wall()
    |> decide_if_enabled(result)
  end

  defp apply_round_finished(state, result) do
    finished? = Map.get(result, :finished?, false)
    wall? = Map.get(result, :wall?, false)

    # A quota wall is not the "spinning without output" signal of rule 5; counting it would
    # let a wall plus ONE genuine empty round stop the autopilot as stalled.
    without_progress =
      cond do
        finished? -> 0
        wall? -> state.rounds_without_progress
        true -> state.rounds_without_progress + 1
      end

    state = if wall?, do: shrink_after_wall(state), else: state
    state = if finished?, do: grow_after_wall(state), else: state

    %{
      state
      | total_spent: state.total_spent + Map.get(result, :spent, 0),
        rounds_done: state.rounds_done + 1,
        rounds_without_progress: without_progress,
        in_flight: drop_in_flight(state.in_flight, Map.get(result, :task_id))
    }
    |> decide_if_enabled(result)
  end

  # The elastic limit (see the moduledoc): the rules live in `Decision`, these only apply them.
  defp shrink_after_wall(state),
    do: put_elastic(state, Decision.shrink_on_wall(elastic(state), plan(state)))

  defp grow_after_wall(state),
    do: put_elastic(state, Decision.grow_on_task(elastic(state), plan(state), state.grow_back?))

  defp guard_memory(%{enabled?: true} = state, free) when is_integer(free) do
    elastic =
      Decision.memory_guard(
        elastic(state),
        plan(state),
        MapSet.size(state.in_flight),
        free,
        Capacity.below_floor?(free)
      )

    put_elastic(state, elastic)
  end

  defp guard_memory(state, _unknown), do: state

  # One heartbeat reading, only while enabled; a slot given back launches what now fits.
  defp heartbeat_reading(%{enabled?: true, reading: {:read, free}} = state)
       when is_integer(free) do
    before = state.elastic.limit

    reading = %{
      plan: plan(state),
      in_flight: MapSet.size(state.in_flight),
      free_mb: free,
      room: Capacity.memory_room(free),
      below_floor?: Capacity.below_floor?(free),
      grow?: state.grow_back?
    }

    state = put_elastic(state, Decision.memory_reading(elastic(state), reading))

    if grew?(before, state.elastic.limit) and is_nil(state.sleeping_until),
      do: evaluate_and_act(state),
      else: persist(state)
  end

  defp heartbeat_reading(state), do: state

  defp grew?(nil, _now), do: false
  defp grew?(_before, nil), do: true
  defp grew?(before, now), do: now > before

  defp elastic(state), do: state.elastic
  defp put_elastic(state, elastic), do: %{state | elastic: elastic}

  defp plan(%{plan: plan}) when is_function(plan, 0), do: plan.()
  defp plan(%{plan: plan}) when is_integer(plan) and plan > 0, do: plan

  # A stopped autopilot counts what ends but does not re-decide: the first reason stays, and a
  # user's disable (no reason yet) reads as `:disabled`, as the decision would have said.
  defp decide_if_enabled(%{enabled?: true} = state, result), do: evaluate_and_act(state, result)

  defp decide_if_enabled(state, _result),
    do: persist(%{state | stop_reason: state.stop_reason || :disabled})

  # A report with no task id (`round_finished/2` called directly) closes the oldest slot.
  defp drop_in_flight(in_flight, nil) do
    if MapSet.size(in_flight) == 0,
      do: in_flight,
      else: MapSet.delete(in_flight, Enum.min(in_flight))
  end

  defp drop_in_flight(in_flight, task_id), do: MapSet.delete(in_flight, task_id)

  defp evaluate_and_act(state, result \\ %{}) do
    {state, pending?, tasks} = prepare(state)
    free = free_now(state)
    state = guard_memory(state, free)
    situation = build_situation(state, result, pending?, tasks, free)

    case Decision.decide(situation) do
      :continue -> start_round(state, Decision.batch_size(situation), situation)
      :hold -> persist(state)
      {:wait, ms} -> wait(state, ms)
      {:sleep, time} -> sleep(state, time, result)
      {:stop, :foundation_done} -> after_foundation(state, result, situation, tasks)
      {:stop, reason} -> stop(state, reason, stop_detail(reason, state, situation, tasks))
    end
  end

  # The end of the foundation layer (FAB-704.8): without the long run's caps, the stop of
  # FAB-704.7; with them, the verdict - passed turns to the long run and decides again, failed
  # stops naming the rule and the task.
  defp after_foundation(%{foundation_run: %{then: nil}} = state, _result, situation, tasks),
    do: stop(state, :foundation_done, stop_detail(:foundation_done, state, situation, tasks))

  defp after_foundation(state, result, _situation, tasks) do
    run = state.foundation_run

    case Decision.foundation_verdict(tasks, run.walls) do
      :passed ->
        {turned, counters} =
          state
          |> Map.take(@counters)
          |> Decision.turn_to_long_run(run.then)
          |> Map.split([:foundation_only?, :foundation_verdict])

        Logger.info("autopilot: project #{state.project_id} foundation passed, continuing")
        run = %{run | only?: turned.foundation_only?, verdict: turned.foundation_verdict}

        state
        |> Map.merge(counters)
        |> Map.put(:foundation_run, run)
        |> persist()
        |> evaluate_and_act(result)

      {:failed, detail} ->
        verdict = %{
          passed?: false,
          detail: detail,
          spent: state.total_spent,
          rounds: state.rounds_done
        }

        stop(put_run(state, :verdict, verdict), :foundation_failed, detail)
    end
  end

  defp put_run(state, key, value),
    do: %{state | foundation_run: Map.put(state.foundation_run, key, value)}

  # What `stop_detail` says for each reason; nil when the reason says it all.
  defp stop_detail(:budget, _state, situation, _tasks), do: Decision.budget_message(situation)
  defp stop_detail(:no_ready_task, state, _situation, _tasks), do: conveyor_detail(state)

  defp stop_detail(:foundation_done, _state, situation, _tasks),
    do: Decision.foundation_message(situation)

  defp stop_detail(:replanning, state, _situation, tasks), do: replanning_detail(state, tasks)
  defp stop_detail(_reason, _state, _situation, _tasks), do: nil

  # The codes of the tasks being split, from the snapshot of this evaluation (nil when the
  # request came only from a direct `round_finished/2`, with no task named).
  defp replanning_detail(state, tasks) do
    codes = for %Task{id: id, code: code} <- tasks, id in state.replanning, do: code

    case codes do
      [] -> nil
      codes -> codes |> Enum.sort() |> Enum.join(", ")
    end
  end

  # Everything done before the decision that can create work or spend: promote, re-enqueue a
  # closing nobody enqueued, and count what planning cost since the last look.
  #
  # "Is there pending work?" is answered from the SAME snapshot the promotion used: a task seen
  # in a waiting state keeps it pending, one seen `done` had its dependents promoted from that
  # very list, so a `done` committed between the promotion and the decision cannot hide them.
  defp prepare(state) do
    tasks = load_tasks(state.project_id)
    state = reconcile_replanning(state, tasks)
    promoted = promote_promotable(state, tasks)
    _ = reconcile_closing(state)
    pending? = promoted > 0 or Enum.any?(tasks, &(&1.status in @waiting_states))
    {absorb_planning(state), pending? or Phases.in_motion?(state.project_id), tasks}
  end

  # Out of work at a phase boundary: when the phase conveyor ended on a refused or dead job, say
  # which one and why (`Phases.stop_detail/1`), so it does not read as "the work is over". A
  # failure only warns and leaves the detail empty.
  defp conveyor_detail(state) do
    Phases.stop_detail(state.project_id)
  rescue
    error ->
      Logger.warning(
        "autopilot: reading why the phase conveyor stopped failed: " <>
          Exception.message(error)
      )

      nil
  end

  # The reconciler of the closing trigger (see `Phases.reconcile_closing/2`). A failure only warns.
  defp reconcile_closing(state) do
    Phases.reconcile_closing(state.project_id)
  rescue
    error ->
      Logger.warning(
        "autopilot: reconciling the phase closing failed: #{Exception.message(error)}"
      )
  end

  # The plan of the next phase is written while the autopilot waits and emits no dispatch event:
  # the difference in what planning cost since the last look joins `total_spent`. The last look
  # is persisted and kept across a stop, so what planning cost while stopped joins on the first
  # look after enabling again; only the first look of a project that has not spent yet takes the
  # baseline (enabling already assigned what planning had cost).
  defp absorb_planning(%{enabled?: true, planning_seen: nil} = state),
    do: %{state | planning_seen: History.planning_spent(state.project_id)}

  defp absorb_planning(%{enabled?: true} = state) do
    now = History.planning_spent(state.project_id)

    %{
      state
      | total_spent: state.total_spent + max(now - state.planning_seen, 0),
        planning_seen: now
    }
  end

  defp absorb_planning(state), do: state

  # What is promotable is promoted BEFORE deciding (same rule as `after_done/2`, which can lose
  # the race or fail): without it a dependent one step from `ready` counts as "no work" and the
  # autopilot stops with `:no_ready_task`. Idempotent; a failure only warns.
  defp promote_promotable(state, tasks) do
    case state.promote_fun.(tasks) do
      count when is_integer(count) -> count
      _other -> 0
    end
  rescue
    error -> promotion_failed(Exception.message(error))
  catch
    kind, reason -> promotion_failed(inspect({kind, reason}))
  end

  defp promotion_failed(reason) do
    Logger.warning("autopilot: promoting before the decision failed: #{reason}")
    0
  end

  defp build_situation(state, result, pending?, tasks, free) do
    quota = quota_now(state)

    %{
      enabled?: state.enabled?,
      spend_cap: state.spend_cap,
      max_rounds: state.max_rounds,
      total_spent: state.total_spent,
      rounds_done: state.rounds_done,
      rounds_without_progress: state.rounds_without_progress,
      ready_task?: pending?,
      replan_requested?: Map.get(result, :replan_requested?, false) or state.replanning != [],
      failed?: Map.get(result, :failed?, false),
      quota: Map.take(quota, [:hit?, :reopens_at]),
      round_costs: History.done_costs_of(Map.to_list(state.task_spend)),
      history_costs: History.done_task_costs(state.project_id),
      in_flight: MapSet.size(state.in_flight),
      capacity: capacity_now(state, quota, free),
      foundation_only?: state.foundation_run.only?,
      foundation: if(state.foundation_run.only?, do: Decision.foundation(tasks))
    }
  end

  defp quota_now(state) do
    case GenServer.whereis(state.quota) do
      nil -> %{hit?: false, reopens_at: nil, utilization: nil}
      pid -> Quota.state(pid)
    end
  end

  # The admission rooms (FAB-503.4); `nil` is "no limit known".
  defp capacity_now(state, quota, free) do
    in_flight = MapSet.size(state.in_flight)

    %{
      memory_room: if(is_integer(free), do: Capacity.memory_room(free)),
      quota_room: quota_room(Map.get(quota, :utilization), in_flight),
      wall_room: state.elastic.limit && max(state.elastic.limit - in_flight, 0)
    }
  end

  # The reading of the message being handled, else a new one: one `:memsup` read per decision.
  defp free_now(%{reading: {:read, free}}), do: free
  defp free_now(state), do: read_free(state.free_memory)

  defp read_free(reader) when is_function(reader, 0) do
    case reader.() do
      free when is_integer(free) -> free
      _unknown -> :unknown
    end
  end

  defp read_free(_unknown), do: :unknown

  # Above the hold: one at a time, never none (see the moduledoc).
  defp quota_room(utilization, in_flight) do
    hold = Application.get_env(:factory, :quota_hold_utilization, @default_quota_hold)

    case Quota.peak_utilization(utilization) do
      peak when is_number(peak) and peak > hold -> max(1 - in_flight, 0)
      _below_or_unknown -> nil
    end
  end

  defp start_round(state, size, situation) do
    opts =
      case Decision.launch_scope(situation) do
        :all -> [limit: size]
        {:only, ids} -> [limit: size, only: ids]
      end

    case state.build_fun.(state.project_id, opts) do
      {:ok, tasks} ->
        ids = Enum.map(tasks, & &1.id)

        persist(
          arm_reconcile(%{
            state
            | in_flight: MapSet.union(state.in_flight, MapSet.new(ids)),
              sleeping_until: nil,
              build_errors: 0
          })
        )

      :no_work ->
        no_work(%{state | build_errors: 0})

      {:error, reason} ->
        build_failed(state, reason)
    end
  end

  # Not "stay enabled and frozen": retry as if there were no work, up to a limit of consecutive
  # errors, then stop with `:failure` (brake 6 of `Decision`).
  defp build_failed(state, reason) do
    errors = state.build_errors + 1

    if errors >= @max_build_errors do
      Logger.error("autopilot: build_round failed #{errors} times in a row: #{inspect(reason)}")
      stop(%{state | build_errors: 0}, :failure, "build_round: " <> inspect(reason))
    else
      Logger.warning("autopilot: build_round failed, will retry: #{inspect(reason)}")
      no_work(%{state | build_errors: errors})
    end
  end

  # There is work pending (otherwise Decision would have stopped); only the areas/quiet-verifier
  # lock is holding the next builder. With nothing in flight, retry soon (not a round); with
  # something in flight, the stop event of one of them re-evaluates.
  defp no_work(state) do
    _ =
      if MapSet.size(state.in_flight) == 0 do
        Process.send_after(self(), :retry, state.retry_ms)
      end

    persist(state)
  end

  # No capacity and nothing in flight: look again later; not a stop (FAB-503.4).
  defp wait(state, ms) do
    _ = Process.send_after(self(), :retry, ms)
    persist(state)
  end

  # A quota hit nobody reported as a wall (another project's session met it) is a wall too, once:
  # the re-evaluations of the same sleep, and the decision right after a reported wall, do not
  # shrink again.
  defp sleep(state, time, result) do
    schedule_wake_up(state, time)

    state =
      if is_nil(state.sleeping_until) and not Map.get(result, :wall?, false),
        do: shrink_after_wall(state),
        else: state

    # Reset on the first sleep of this wall; count consecutive re-evaluations without a real
    # wake-up in between (the hot-loop symptom).
    attempts = if is_nil(state.sleeping_until), do: 1, else: state.wall_attempts + 1

    persist(%{state | sleeping_until: time, wall_attempts: attempts})
  end

  # The first reason is the true one: a re-evaluation of a server that already stopped (a
  # late `:retry`, `:wake_up` or event) finds `enabled?: false` and would overwrite it with
  # `:disabled`.
  defp stop(%{enabled?: false, stop_reason: first} = state, _reason, _detail)
       when not is_nil(first),
       do: state

  defp stop(state, reason, detail) do
    persist(%{
      state
      | enabled?: false,
        stop_reason: reason,
        stop_detail: detail,
        sleeping_until: nil
    })
  end

  defp schedule_wake_up(_state, nil),
    do: Process.send_after(self(), :wake_up, @unknown_time_wait_ms)

  defp schedule_wake_up(state, time) do
    delay = wake_delay(time, state.min_rewake_ms)
    Process.send_after(self(), :wake_up, delay)
  end

  @doc """
  The delay (ms) until the next `:wake_up`, given the announced reopen time. Never returns a
  delay `<= 0`: when `time` has passed (or is now), returns `floor` instead.
  """
  @spec wake_delay(DateTime.t(), pos_integer()) :: pos_integer()
  def wake_delay(time, floor) do
    case DateTime.diff(time, DateTime.utc_now(), :millisecond) do
      delay when delay > 0 -> delay
      _past_or_now -> floor
    end
  end

  defp public(state) do
    %{
      enabled?: state.enabled?,
      spend_cap: state.spend_cap,
      max_rounds: state.max_rounds,
      total_spent: state.total_spent,
      rounds_done: state.rounds_done,
      rounds_without_progress: state.rounds_without_progress,
      sleeping_until: state.sleeping_until,
      stop_reason: state.stop_reason,
      stop_detail: state.stop_detail,
      foundation_only?: state.foundation_run.only?,
      then: state.foundation_run.then,
      foundation_verdict: state.foundation_run.verdict,
      capacity: %{
        limit: state.elastic.limit,
        plan: plan(state),
        grow_back?: state.grow_back?,
        text: Decision.capacity_message(elastic(state), plan(state))
      }
    }
  end

  ## Persistence

  defp path(state), do: Path.join(state.directory, "#{state.project_id}.json")

  defp persist(state) do
    File.mkdir_p!(state.directory)
    File.write!(path(state), Jason.encode!(serialize(state)))
    state
  end

  defp serialize(state) do
    %{
      enabled?: state.enabled?,
      spend_cap: state.spend_cap,
      max_rounds: state.max_rounds,
      total_spent: state.total_spent,
      rounds_done: state.rounds_done,
      rounds_without_progress: state.rounds_without_progress,
      sleeping_until: state.sleeping_until && DateTime.to_iso8601(state.sleeping_until),
      stop_reason: state.stop_reason,
      stop_detail: state.stop_detail,
      foundation_only?: state.foundation_run.only?,
      then: state.foundation_run.then,
      # Integer keys become strings in the JSON; `persisted_walls/1` converts them back.
      foundation_walls: state.foundation_run.walls,
      foundation_verdict: state.foundation_run.verdict,
      in_flight: state.in_flight |> MapSet.to_list() |> Enum.sort(),
      replanning: state.replanning,
      # Integer keys become strings in the JSON; `persisted_task_spend/1` converts them back.
      task_spend: state.task_spend,
      wall_attempts: state.wall_attempts,
      wall_slots: state.elastic.limit,
      cooldown: state.elastic.cooldown,
      room_streak: state.elastic.streak,
      limit_why: serialize_why(state.elastic.why),
      grow_back?: state.grow_back?,
      planning_seen: state.planning_seen,
      vm: System.pid()
    }
  end

  defp load_persisted(state) do
    with {:ok, content} <- File.read(path(state)),
         {:ok, data} <- Jason.decode(content) do
      apply_persisted(state, data)
    else
      _ -> state
    end
  end

  defp apply_persisted(state, data) do
    %{
      state
      | enabled?: Map.get(data, "enabled?", false),
        spend_cap: Map.get(data, "spend_cap"),
        max_rounds: Map.get(data, "max_rounds"),
        total_spent: Map.get(data, "total_spent", 0),
        rounds_done: Map.get(data, "rounds_done", 0),
        rounds_without_progress: Map.get(data, "rounds_without_progress", 0),
        sleeping_until: data |> Map.get("sleeping_until") |> parse_datetime(),
        stop_reason: data |> Map.get("stop_reason") |> parse_reason(),
        stop_detail: Map.get(data, "stop_detail"),
        foundation_run: %{
          only?: Map.get(data, "foundation_only?") == true,
          then: data |> Map.get("then") |> persisted_then(),
          walls: data |> Map.get("foundation_walls") |> persisted_walls(),
          verdict: data |> Map.get("foundation_verdict") |> persisted_verdict()
        },
        in_flight: persisted_in_flight(data),
        replanning: persisted_replanning(data),
        task_spend: persisted_task_spend(Map.get(data, "task_spend")),
        wall_attempts: persisted_count(Map.get(data, "wall_attempts")),
        elastic: %{
          limit: persisted_slots(Map.get(data, "wall_slots")),
          cooldown: persisted_count(Map.get(data, "cooldown")),
          streak: persisted_count(Map.get(data, "room_streak")),
          why: data |> Map.get("limit_why") |> parse_why()
        },
        # Absent (a file older than the toggle): on, the default.
        grow_back?: Map.get(data, "grow_back?") != false,
        # Absent (an older file): `nil`, the first look takes the baseline as before.
        planning_seen: persisted_amount(Map.get(data, "planning_seen"))
    }
  end

  # A file older than FAB-704.8 has none of the three: "no option".
  defp persisted_then(%{"spend_cap" => cap, "max_rounds" => rounds}) do
    case Decision.enable_then(cap, rounds) do
      {:ok, then} -> then
      {:error, _reasons} -> nil
    end
  end

  defp persisted_then(_other), do: nil

  defp persisted_walls(walls) when is_map(walls) do
    for {key, count} <- walls,
        {id, ""} <- [Integer.parse(to_string(key))],
        is_integer(count) and count > 0,
        into: %{} do
      {id, count}
    end
  end

  defp persisted_walls(_other), do: %{}

  defp persisted_verdict(%{"passed?" => passed?} = data) when is_boolean(passed?) do
    %{
      passed?: passed?,
      detail: Map.get(data, "detail"),
      spent: Map.get(data, "spent", 0),
      rounds: persisted_count(Map.get(data, "rounds"))
    }
  end

  defp persisted_verdict(_other), do: nil

  defp serialize_why({:walls, n}), do: %{kind: "walls", n: n}
  defp serialize_why({:memory, free}), do: %{kind: "memory", free_mb: free}
  defp serialize_why({:growing, by}), do: %{kind: "growing", by: by}
  defp serialize_why(nil), do: nil

  defp parse_why(%{"kind" => "walls", "n" => n}) when is_integer(n) and n > 0, do: {:walls, n}

  defp parse_why(%{"kind" => "memory", "free_mb" => free}) when is_integer(free),
    do: {:memory, free}

  defp parse_why(%{"kind" => "growing", "by" => "memory"}), do: {:growing, :memory}
  defp parse_why(%{"kind" => "growing", "by" => "task"}), do: {:growing, :task}
  defp parse_why(_other), do: nil

  # A replan lives in a process of the VM: one written by another VM died with it (FAB-704.6).
  defp persisted_replanning(data) do
    ids = persisted_ids(Map.get(data, "replanning"))

    if ids != [] and Map.get(data, "vm") != System.pid() do
      Logger.warning(
        "autopilot: replanning #{inspect(ids)} written by another VM discarded: " <>
          "a replan does not survive a restart"
      )

      []
    else
      ids
    end
  end

  defp persisted_ids(ids) when is_list(ids), do: Enum.filter(ids, &is_integer/1)
  defp persisted_ids(_other), do: []

  defp persisted_amount(amount) when is_number(amount), do: amount
  defp persisted_amount(_other), do: nil

  defp persisted_count(count) when is_integer(count) and count >= 0, do: count
  defp persisted_count(_other), do: 0

  defp persisted_slots(slots) when is_integer(slots) and slots > 0, do: slots
  defp persisted_slots(_other), do: nil

  defp persisted_task_spend(spend) when is_map(spend) do
    for {key, value} <- spend,
        {id, ""} <- [Integer.parse(to_string(key))],
        is_number(value),
        into: %{} do
      {id, value / 1}
    end
  end

  defp persisted_task_spend(_other), do: %{}

  # `"in_flight"` is a list; an older file has a single `"in_flight_task_id"`.
  defp persisted_in_flight(%{"in_flight" => ids}) when is_list(ids), do: MapSet.new(ids)
  defp persisted_in_flight(%{"in_flight_task_id" => id}) when not is_nil(id), do: MapSet.new([id])
  defp persisted_in_flight(_data), do: MapSet.new()

  defp parse_datetime(nil), do: nil

  defp parse_datetime(text) do
    case DateTime.from_iso8601(text) do
      {:ok, dt, _} -> dt
      _ -> nil
    end
  end

  # An explicit table instead of `String.to_existing_atom/1`: the atoms only exist once some
  # module that mentions them is loaded, and on a freshly started lazily-loading VM this
  # server's `init/1` can run before `Decision` is.
  @known_reasons %{
    "disabled" => :disabled,
    "no_ready_task" => :no_ready_task,
    "replanning" => :replanning,
    "stalled" => :stalled,
    "failure" => :failure,
    "spend_cap" => :spend_cap,
    "budget" => :budget,
    "max_rounds" => :max_rounds,
    "foundation_done" => :foundation_done,
    "foundation_failed" => :foundation_failed
  }

  defp parse_reason(nil), do: nil

  defp parse_reason(text) do
    case Map.fetch(@known_reasons, text) do
      {:ok, reason} ->
        reason

      :error ->
        Logger.warning("autopilot: unknown persisted stop_reason ignored: #{inspect(text)}")
        nil
    end
  end
end
