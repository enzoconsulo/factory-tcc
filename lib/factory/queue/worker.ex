defmodule Factory.Queue.Worker do
  @moduledoc """
  The durable queue: enqueueing a job and changing the task's state happen in the SAME
  transaction, because both live in the same Postgres. A task can never be "in progress" with
  nobody running it: an `oban_jobs` row only disappears if the transaction that wrote it also
  rolls back the state change.

  `dispatch/3` grafts `Factory.Tasks.Transition.append/4` into an `Ecto.Multi` that also
  inserts the `Oban.Job`; `Factory.Tasks.Scheduler.role_by_status/0` decides WHICH role to
  enqueue. Jobs are unique per `{task_id, role}` among incomplete states with
  `period: :infinity`, so the same step can be enqueued again in a rework cycle once the
  previous job finished.

  `max_attempts: 1` is deliberate: retries belong to the rework ladder, which counts
  `attempts`. A blind Oban retry would spin the task without `attempts` ever rising. The only
  exception is `{:snooze, seconds}`: when a turn is interrupted by a quota hit, an unavailable
  sandbox or unreadable provider output, nothing was produced, so the task is neither judged
  nor transitioned and the SAME job is rescheduled without consuming an attempt. A builder
  over its round cap (`{:stop, :max_dispatches}`) is snoozed the same way, until the window
  frees, so `ensure_jobs/2` never hands it a fresh job every round. Errors that belong to the
  work (`:timeout`, `:outside_confinement`, the turn cap) are judged as usual.

  Unreadable output is a wall with a cap, unlike quota and sandbox (whose wait is legitimate and
  unbounded): from the 3rd CONSECUTIVE unreadable turn of the same `{task_id, role}` it falls
  through to normal judgement, so a permanently broken CLI cannot postpone forever. The streak
  lives in `:persistent_term` because Oban rewrites the job `meta` on every snooze and its own
  `snoozed` counter mixes all wall reasons. Any other outcome resets it.

  `perform/1` loads the task, marks `ready -> in_progress` for the builder, builds the initial
  message with `Factory.Dispatch.build/4` and the role's doctrine (chosen by the project's
  track, see `doctrine_for/2`), starts the agent under `Factory.Agents.Supervisor` running
  `Factory.Agents.Loop.run/1`, and waits for either `{ref, :finished, result}` or the
  `:on_crash` message `{ref, :dead, reason}`. Then it judges by role, applies the transition
  through `dispatch/3` (recording cycle, dispatch, usages and the reports the agent sent via
  `report_result` during the loop, or, when the collector is empty, the fenced block in the
  agent's final text) and emits `[:factory, :dispatch, :stop]`:

    * `builder` — not judged; before the transition the system commits the task's `areas` plus
      its markdown file, and the task moves on to `in_testing`.
    * `verifier` — the mechanical pass (`Factory.Criteria`) runs FIRST, once, and the model is
      called only when `Factory.Gates.Verifier.agent_needed?/3` says a criterion without a
      command is left (option `:verifier_agent`, else `config :factory, :verifier_agent`,
      `:when_needed | :always`); its report rides at the end of the message in a
      `<mechanical-pass>` block. The same results are judged by
      `Factory.Gates.Verifier.judge/2` (software track) or `judge_generic/3` (generic track,
      merged with the proof levels the checker reported); approved goes to `in_review`, failed
      back to `in_progress`. With no session the dispatch is recorded with model `"none"`.
    * `reviewer` — conformance from the structured reports
      (`Factory.Gates.Reviewer.parse_conformance/1`); findings from both the reports and the
      agent's FINAL message (never the narration of every turn), deduplicated; judged by
      `Factory.Gates.Reviewer.judge/2`. A session that ends with no verdict declared (no report,
      no conformance line) or by turn cap / error is never an approval: the same job runs again
      (up to 2 times in a row), the 3rd blocks the task with "the reviewer produced no report".

  The builder's dispatch asks `Factory.Rework.Ladder.next_step/1` when `attempts >= 1`: the
  reinforced model (id from `config :factory, :models`), no specialist on `:switch_specialist`,
  and the turn cap and focus files from `Factory.Rework.Diagnosis` over the last failed gate's
  report. `{:stop, _}` (round cap) takes the task out of the round with no transition.
  `dispatches.model` records the model actually used.

  A failed verifier or reviewer sends the task back to `in_progress` only while attempts remain;
  once `Factory.Rework.Ladder.max_attempts/0` is reached it goes to `blocked` instead, and no
  builder is enqueued. The same rule applies when the work raises before the agent answers: the
  task leaves its state through the destination a failed judgement would use, the stop event is
  emitted, and the exception is re-raised so Oban still records it.

  In `:worktree` isolation (`Factory.Queue.Workspace`) the dispatch runs in the task's own tree:
  the agent, the mechanical pass, the commit and the reviewer's diff all see a copy of the task
  whose `project.path` is that tree, while the verdict's consequences (promotion, memory, audit)
  use the real project root. The project gate is not held for the dispatch. The verifier rebases
  the branch on the main before the criteria and, only when it approves, fast-forwards the main to
  it under the gate: a task never reaches `in_review` without being on the main. A reviewer that
  refuses it takes it back out: the main receives the revert of the task's commits under the same
  gate, and the branch keeps the refused code as the base of the rework (R-W2).

  When a task completes, the `backlog` tasks of the same project whose dependencies are now
  satisfied are promoted to `ready` BEFORE the stop event, since the autopilot reacts to that
  event and queries the database.
  """

  use Oban.Worker, queue: :builder, max_attempts: 1

  import Ecto.Query, only: [from: 2]

  require Logger

  alias Ecto.Multi
  alias Factory.Agents.Loop
  alias Factory.Agents.Supervisor, as: AgentSupervisor
  alias Factory.Agents.Tools, as: AgentTools
  alias Factory.Autopilot.History
  alias Factory.Catalog.Levers
  alias Factory.Conception.Phases
  alias Factory.Cost.Usage, as: CostUsage
  alias Factory.Criteria
  alias Factory.Criteria.FailureClass
  alias Factory.Criteria.Suite
  alias Factory.Dispatch
  alias Factory.Events
  alias Factory.Gates.Reviewer
  alias Factory.Gates.Verifier
  alias Factory.Memory.Context
  alias Factory.Memory.Feed
  alias Factory.Milestone.Server
  alias Factory.Planner
  alias Factory.Provider
  alias Factory.Publishing.Git
  alias Factory.Publishing.Worktree
  alias Factory.Queue.Battery
  alias Factory.Queue.Integration
  alias Factory.Queue.ProjectGate
  alias Factory.Queue.Workspace
  alias Factory.Recovery
  alias Factory.Repo
  alias Factory.Rework.Diagnosis
  alias Factory.Rework.Ladder
  alias Factory.Rework.Policy
  alias Factory.Rework.Rejection
  alias Factory.Security.Audit
  alias Factory.Tasks.AreaPath
  alias Factory.Tasks.Cycle
  alias Factory.Tasks.Dispatch, as: DispatchRow
  alias Factory.Tasks.Scheduler
  alias Factory.Tasks.Task
  alias Factory.Tasks.Transition
  alias Factory.Team
  alias Factory.Team.Resolution
  alias Factory.Tools.CatalogEntry
  alias Factory.Tools.Command
  alias Factory.Tools.Output
  alias Factory.Tools.ReportResult
  alias Factory.Tracks

  @roles [:builder, :verifier, :reviewer]

  @catalog_line_roles [:builder, :verifier, :reviewer]

  @doctrine_by_role %{
    builder: "builder.md",
    verifier: "verifier.md",
    reviewer: "reviewer.md"
  }

  # Fallback for `config :factory, :models` (concrete model id per role and ladder tier). The
  # ladder only says `:base | :reinforced`; this is where it becomes an id. Only the builder is
  # reinforced: verifier and reviewer keep their own model. A role may also carry `generic:`,
  # its model on the generic track (absent = `base`): the verifier's agent only sees what the
  # mechanical pass left (FAB-305.8), cheap-model work on the software track; on the generic
  # track it judges against a rubric, and a cheap judgement there is a false approval.
  @default_models %{
    builder: %{base: "sonnet-5", reinforced: "opus-5"},
    verifier: %{base: "haiku-4.5", reinforced: "haiku-4.5", generic: "sonnet-5"},
    reviewer: %{base: "sonnet-5", reinforced: "sonnet-5"}
  }
  @max_turns 30
  @round_window_hours 6
  @round_wait_floor_seconds 60
  # Consecutive unreadable-output walls the same job takes before falling through to judgement.
  @unreadable_output_wall_limit 3
  # Safety net only: the loop has its own caps and `:on_crash` covers death; this `receive`
  # must just not wait forever if both fail at once.
  @agent_wait :timer.minutes(30)
  # `:worktree` integration: how often the main may be caught up with before giving up, and the
  # waits for a main that moved in a way that needs a new verification (a wall) or for git failing.
  @integration_attempts 3
  @integration_wall_seconds 5
  @integration_error_wall_seconds 30
  # How many walls in a row a GIT failure of the integration may take (the rebase of the
  # verifier, `integrate/2`, the workspace): the next one blocks the task with git's reason.
  @integration_retries 5
  # The integration insists on the gate for ~120 s (240 x 500 ms) before giving up: waiting there
  # is free, going back to the queue costs a whole battery.
  @integration_gate_attempts 240

  @doc "The roles the queue knows — the same queues configured in `config :factory, Oban`."
  @spec roles() :: [atom()]
  def roles, do: @roles

  @doc """
  The job changeset for `task_id` in the given `role`, ready for `Oban.insert/3`. Unique per
  `{task_id, role}` among incomplete states.
  """
  @spec new_job(integer(), atom(), keyword()) :: Ecto.Changeset.t()
  def new_job(task_id, role, opts \\ []) when role in @roles do
    %{task_id: task_id, role: Atom.to_string(role)}
    |> new(
      queue: role,
      unique: [
        fields: [:args],
        keys: [:task_id, :role],
        states: unique_states(Keyword.get(opts, :requeue, false)),
        period: :infinity
      ]
    )
  end

  # A job that sends its task back to its OWN role (the builder whose commit was refused) runs
  # while that job is still `executing`: with `executing` among the unique states the new job
  # was silently dropped and the task sat in `in_progress` with no job, the autopilot waiting
  # forever (Q10b, p1b T-010). The requeue ignores only the job that is enqueueing it.
  defp unique_states(false), do: Oban.Job.unique_states(:incomplete)
  defp unique_states(true), do: Oban.Job.unique_states(:incomplete) -- [:executing]

  @doc """
  Applies the state transition AND enqueues the job for the resulting role, in the SAME
  transaction. An error in either writes nothing.

  When the target state has no role (`:blocked`, `:cancelled`), only the transition is applied.
  Accepts the options of `Transition.apply/3` (`:role`, `:dispatch`, `:usages`, ...) plus
  `:oban` to select the Oban instance (defaults to the application's).
  """
  @spec dispatch(integer(), atom(), keyword()) :: {:ok, Task.t()} | {:error, term()}
  def dispatch(id, to, opts \\ []) do
    id
    |> build(to, opts)
    |> Repo.transaction()
    |> Transition.announce()
    |> translate()
  end

  @doc """
  The `Ecto.Multi` of `dispatch/3`, not executed. Public so tests can inspect
  `changes_so_far` of a failed transaction.
  """
  @spec build(integer(), atom(), keyword()) :: Multi.t()
  def build(id, to, opts \\ []) do
    {oban, opts} = Keyword.pop(opts, :oban, Oban)
    {requeue, opts} = Keyword.pop(opts, :requeue, false)

    id
    |> Transition.build(to, opts)
    |> maybe_enqueue(oban, to, requeue)
  end

  defp maybe_enqueue(multi, oban, to, requeue) do
    case Map.get(Scheduler.role_by_status(), to) do
      nil ->
        multi

      role ->
        Oban.insert(oban, multi, :job, fn %{task: task} ->
          new_job(task.id, role, requeue: requeue)
        end)
    end
  end

  @doc """
  Restores the invariant "a task in a transient state (`in_progress`, `in_testing`,
  `in_review`) always has a job for the role that serves it" (`Scheduler.role_by_status/0`).

  Idempotent: jobs are unique per `{task_id, role}` among incomplete states, so inserting one
  for every such task is safe; where a job already exists the insert is a conflict and nothing
  happens. It makes no transition and spends no attempt. `project_id` is an id or `:all`;
  `opts[:oban]` selects the Oban instance. Returns the tasks that GAINED a job.
  """
  @spec ensure_jobs(integer() | :all, keyword()) :: [Task.t()]
  def ensure_jobs(project_id \\ :all, opts \\ []) do
    oban = Keyword.get(opts, :oban, Oban)
    roles = Scheduler.role_by_status()
    statuses = [:in_progress, :in_testing, :in_review]

    query =
      case project_id do
        :all ->
          from(t in Task, where: t.status in ^statuses, order_by: t.id)

        id ->
          from(t in Task, where: t.status in ^statuses and t.project_id == ^id, order_by: t.id)
      end

    query
    |> Repo.all()
    |> Enum.filter(fn task ->
      case Oban.insert(oban, new_job(task.id, Map.fetch!(roles, task.status))) do
        {:ok, %Oban.Job{conflict?: false}} -> true
        _already_there_or_failed -> false
      end
    end)
  end

  defp translate({:ok, %{task: task}}), do: {:ok, task}

  defp translate({:error, step, %Ecto.Changeset{} = changeset, _done}),
    do: {:error, {:invalid, step, changeset}}

  defp translate({:error, _step, reason, _done}), do: {:error, reason}

  @impl Oban.Worker
  def perform(%Oban.Job{args: %{"task_id" => task_id, "role" => role}}) do
    case execute(task_id, String.to_existing_atom(role)) do
      :ok -> :ok
      {:wall, seconds} -> {:snooze, seconds}
    end
  end

  @doc """
  The body of `perform/1`, with the role already an atom: starts the agent, judges and
  transitions. `role` is one of `roles/0`.

  Returns `{:wall, seconds}` when the turn was interrupted by something that is NOT the work
  (quota hit, unavailable sandbox, unreadable provider output) or the builder is over its round
  cap (until the oldest dispatch of the window ages out); `perform/1` turns it into
  `{:snooze, seconds}`. Unreadable output only counts as a wall up to a limit of consecutive
  occurrences for the same `{task_id, role}`.
  """
  @spec execute(integer(), atom(), keyword()) :: :ok | {:wall, pos_integer()}
  def execute(task_id, role, opts \\ []) when role in @roles do
    task = load(task_id)

    # A verifier job whose task already left `in_testing` (a lot verified it along with another
    # task) has nothing to do: no transition, no event.
    if lot_mode?(role, opts) and task.status != :in_testing,
      do: :ok,
      else: execute_loaded(task, role, opts)
  end

  defp execute_loaded(task, role, opts) do
    task_id = task.id
    track = Tracks.for_domain(task.project.domain)
    Logger.info("queue: starting #{role} agent (#{track}) for task #{task_id}")

    case plan(task, role, opts) do
      {:stop, reason} ->
        # No next dispatch (round cap, or the ladder is at its end): the task leaves the round
        # as it is — no transition, no failure. Over the round cap the job waits (snooze).
        Logger.warning("queue: task #{task_id} (#{role}) left the round: #{inspect(reason)}")

        # Said out loud: the autopilot only drops a task from its set on this event.
        Events.dispatch_stop(%{
          task_id: task_id,
          outcome: {:left_round, reason},
          turns: 0,
          spent_usd: 0
        })

        after_round_stop(task, reason)

      {:ok, plan} ->
        with_gate(task, role, opts, fn -> in_workspace(task, role, plan, opts) end)
    end
  end

  # Over the round cap the job WAITS (snooze) until the oldest dispatch of the window ages out.
  # Finishing it left the task `in_progress` with no incomplete job, so `ensure_jobs/2` gave it
  # a new one every round and every heartbeat, each hitting the cap again for up to 6 h; a
  # `scheduled` job is a conflict there. The other stops (end of the ladder, budget) finish.
  defp after_round_stop(task, :max_dispatches), do: {:wall, round_frees_in(task)}
  defp after_round_stop(_task, _reason), do: :ok

  defp in_workspace(task, role, plan, opts) do
    with_workspace(task, role, opts, fn work, work_opts ->
      _ = ensure_in_progress(task, role)

      if lot_mode?(role, work_opts) and Keyword.has_key?(work_opts, :main_root),
        do: verify_in_lots(task, work, plan, work_opts),
        else: run_and_judge(work, role, plan, work_opts, &plan_in(&1, task, work, work_opts))
    end)
  end

  # In `:worktree` the message was built from the main root: rebuild it from the task's own tree
  # (what the task already created there). `:shared` keeps the plan as it is, byte for byte.
  # It runs INSIDE the protected section of `run_and_judge/5`. `opts[:message_for]` replaces the
  # builder of the message (a seam for tests; the plan's own is used otherwise).
  defp plan_in(plan, task, work, opts) do
    if work.project.path == task.project.path do
      plan
    else
      message_for = Keyword.get(opts, :message_for, plan.message_for)
      with_message(plan, message_for.(work))
    end
  end

  # A builder of the message answers `{text, doctrine_band}` (the band is the part of `text` a
  # provider with a system prompt carries apart); a seam may answer the bare text.
  defp with_message(plan, {message, doctrine}),
    do: %{plan | message: message} |> Map.put(:doctrine, doctrine)

  defp with_message(plan, message) when is_binary(message),
    do: %{plan | message: message} |> Map.put(:doctrine, nil)

  # Where this dispatch works (`Factory.Queue.Workspace`). `:shared`: the project tree, nothing
  # changes. `:worktree`: the task's own tree; `fun` receives a copy of the task whose
  # `project.path` is that tree (everything that RUNS the dispatch uses it), and the options carry
  # `:main_root`, the real project root, for what concerns the main branch. A wait (low disk, busy
  # gate) is a wall: no transition, no attempt, no dispatch event.
  defp with_workspace(task, role, opts, fun) do
    workspace_opts = Keyword.put_new(opts, :gate_opts, gate_opts(opts))

    case Workspace.for_task(task, role, workspace_opts) do
      {:ok, %{mode: :shared}} ->
        fun.(task, opts)

      {:ok, %{mode: :worktree, root: root} = workspace} ->
        work_opts =
          workspace_opts
          |> Keyword.put(:main_root, task.project.path)
          |> put_inheritance(workspace)

        fun.(put_in(task.project.path, root), work_opts)

      {:wait, :git_failed, seconds} ->
        Logger.info(
          "queue: workspace of task #{task.id} (#{role}) not ready (git failed); waits #{seconds}s"
        )

        case integration_wall(task, role, seconds, "the workspace could not be prepared by git") do
          {:halt, motive} -> halt_integration(task, motive)
          wall -> wall
        end

      {:wait, reason, seconds} ->
        Logger.info(
          "queue: workspace of task #{task.id} (#{role}) not ready (#{reason}); waits #{seconds}s"
        )

        {:wall, seconds}
    end
  end

  # The note of a replanned task's builder on where its tree starts (R-W3): it ends the message.
  defp put_inheritance(opts, %{inheritance: note}) when is_binary(note),
    do: Keyword.put(opts, :inheritance, note)

  defp put_inheritance(opts, _workspace), do: Keyword.delete(opts, :inheritance)

  # Counts the consecutive walls that come from GIT failing, per `{task_id, role}`, in the mould
  # of `retry_environment/4`: up to `@integration_retries` the job goes back to the queue; the
  # next one is `{:halt, motive}` (the caller blocks the task: no planner, no cycle, no model
  # step). Any outcome that is not such a wall zeroes it (`forget_integration_walls/2`).
  defp integration_wall(task, role, seconds, motive) do
    key = integration_key(task.id, role)
    streak = :persistent_term.get(key, 0) + 1

    if streak <= @integration_retries do
      :persistent_term.put(key, streak)
      {:wall, seconds}
    else
      forget_integration_walls(task.id, role)
      {:halt, "git kept failing on the integration (#{@integration_retries} walls): " <> motive}
    end
  end

  defp halt_integration(task, motive) do
    _ = block(task, motive)
    sweep_worktrees(task, [])
    :ok
  end

  defp forget_integration_walls(task_id, role) do
    _ = :persistent_term.erase(integration_key(task_id, role))
    :ok
  end

  defp integration_key(task_id, role), do: {Factory.Queue.Worker, :integration_walls, task_id, role}

  # The project gate: builders share the tree, the verifier needs it quiet (exclusive), the
  # reviewer reads the committed diff and does not take it. A refusal is a wall: no transition,
  # no dispatch event, no attempt spent; `perform/1` snoozes the job. The slot is released in
  # `after`, whatever happens inside (exception, quota wall).
  defp with_gate(task, role, opts, fun) do
    case gate_mode(role, opts) do
      nil ->
        fun.()

      mode ->
        gate_opts = gate_opts(opts)

        case ProjectGate.enter(task.project_id, mode, gate_opts) do
          :ok ->
            try do
              fun.()
            after
              ProjectGate.leave(task.project_id, gate_opts)
            end

          {:busy, reason} ->
            seconds = ProjectGate.retry_seconds()

            Logger.info(
              "queue: project #{task.project_id} busy (#{reason}); #{role} of task #{task.id} waits #{seconds}s"
            )

            {:wall, seconds}
        end
    end
  end

  defp gate_mode(role, opts) do
    cond do
      Keyword.get(opts, :gate) == false -> nil
      Workspace.isolation(opts) != :shared -> nil
      role == :builder -> :shared
      role == :verifier -> :exclusive
      true -> nil
    end
  end

  defp gate_opts(opts) do
    case Keyword.get(opts, :gate) do
      name when is_atom(name) and name not in [nil, true, false] -> [server: name]
      _ -> []
    end
  end

  defp run_and_judge(task, role, plan, opts, rewrite) do
    task_id = task.id

    Events.dispatch_start(%{task_id: task_id, role: role, model: plan.model})

    started_at = DateTime.utc_now()

    try do
      plan = rewrite.(plan)

      # The verifier's mechanical pass runs HERE, once, inside the same `try` as the agent: an
      # exception in it takes the same recovery path. `nil` for the other roles.
      case mechanical_pass(task, role, opts) do
        {:wall, seconds} ->
          # Git could not even rebase the worktree: nothing was judged (infrastructure).
          Events.dispatch_stop(%{
            task_id: task_id,
            outcome: {:wall, :integration},
            turns: 0,
            spent_usd: 0.0
          })

          {:wall, seconds}

        {:halt, motive} ->
          # Git failed for the Nth time in a row: the task is blocked with git's reason.
          halt_integration(task, motive)

          Events.dispatch_stop(%{
            task_id: task_id,
            outcome: {:blocked, :integration},
            turns: 0,
            spent_usd: 0.0
          })

          :ok

        {:retried, note, mechanical, _} ->
          opts = Keyword.put(opts, :commit_retry_note, note)
          dispatch_and_judge(task, role, plan, mechanical, opts, started_at)

        mechanical ->
          dispatch_and_judge(task, role, plan, mechanical, opts, started_at)
      end
    rescue
      # An exception BEFORE the agent answered (building the message, starting the agent) runs
      # in the Oban job process. Without this the job is discarded (`max_attempts: 1`) and the
      # task stays where it was, with no stop event, so the autopilot waits forever.
      exception ->
        case recover_from_exception(task, role, exception, __STACKTRACE__) do
          :reraise -> reraise exception, __STACKTRACE__
          outcome -> outcome
        end
    end
  end

  defp dispatch_and_judge(task, role, plan, mechanical, opts, started_at) do
    case run_or_skip(task, role, plan, mechanical, opts) do
      {:finished, summary} ->
        case classify_outcome(summary, task.id, role) do
          :wall -> hold(task, role, summary)
          :judge -> finish(task, role, summary, plan_for(plan, summary), started_at, opts)
        end

      {:dead, reason} ->
        # Death in flight: the task stays `in_progress` (already dispatchable), so returning
        # to the queue needs no new transition, only the reason recorded.
        Events.dispatch_stop(%{
          task_id: task.id,
          outcome: {:dead, reason},
          turns: 0,
          spent_usd: 0.0
        })

        :ok
    end
  end

  # The mechanical pass of the verifier gate (criteria + the project suite), run ONCE per
  # execution BEFORE any session; the judgement reuses these same results. In `:worktree` mode it
  # starts by putting the task's branch on top of the main: a conflict is ONE failed implicit
  # criterion (the others would run on an old base), git failing is a wall.
  defp mechanical_pass(task, :verifier, opts) do
    case rebase_on_main(task, opts) do
      :ok -> verify_committed(task, opts)
      {:conflict, result} -> [result]
      {:wall, seconds} -> {:wall, seconds}
      {:halt, motive} -> {:halt, motive}
    end
  end

  defp mechanical_pass(_task, _role, _opts), do: nil

  # In `:worktree` mode the verifier proves, and integrates, only what is COMMITTED on the task's
  # branch. Work still loose in the areas means the builder's commit was refused by git (a hook,
  # a lock): the system repeats it. A lock is a wall (counted); any other refusal is ONE failed
  # implicit criterion carrying git's output, so the builder learns what to fix. `:shared` has no
  # `:main_root` and skips this.
  defp verify_committed(task, opts) do
    with true <- Keyword.has_key?(opts, :main_root),
         {:ok, [_ | _]} <-
           Git.uncommitted(task.project.path, Enum.map(task.areas, & &1.path)) do
      retry_commit(task, opts)
    else
      _ -> run_criteria(task, opts)
    end
  end

  defp retry_commit(task, opts) do
    case git_commit(task, opts) do
      {:ok, _output} ->
        retried_note(task, opts)

      {:error, {:git_failed, %{stdout: output}}} = error ->
        cond do
          String.contains?(output, "nothing to commit") -> run_criteria(task, opts)
          git_lock?(output) -> commit_wall(task, error)
          true -> [undelivered(output)]
        end

      {:error, reason} ->
        [undelivered(inspect(reason))]
    end
  rescue
    error -> [undelivered(Exception.message(error))]
  end

  defp retried_note(task, opts) do
    note =
      case Git.hash(task.project.path) do
        {:ok, hash} -> "Commit retried by the verifier: `#{hash}`"
        {:error, _} -> "Commit retried by the verifier."
      end

    case run_criteria(task, opts) do
      {:wall, _seconds} = wall -> wall
      results -> {:retried, note, results, opts}
    end
  end

  defp commit_wall(task, {:error, {:git_failed, %{stdout: output}}}) do
    Logger.warning("queue: task #{task.id} - the verifier's commit hit a git lock: " <> output)

    integration_wall(
      task,
      :verifier,
      @integration_wall_seconds,
      "the commit of the work was blocked by a git lock: " <> output
    )
  end

  defp git_lock?(output) do
    Regex.match?(~r/index\.lock|cannot lock ref|another git process/i, output)
  end

  defp undelivered(output) do
    %{
      text: "the work is committed on the task's branch",
      command: "git commit",
      state: :failed,
      refusal: nil,
      class: :delivery,
      rerun: false,
      implicit: true,
      output: output,
      exit_status: 1,
      mirror: false
    }
  end

  # In `:worktree` the battery (the criteria and the suite) takes the project's battery slot: a
  # builder's rehearsal of the same commands in another tree would share ports, databases and
  # caches with it. A slot that does not come free in time is a wall, not an attempt.
  defp run_criteria(task, opts), do: with_battery(task, opts, fn -> run_criteria(task) end)

  # Runs `fun` holding the project's battery slot (`:worktree` only; `:shared` runs it bare).
  defp with_battery(task, opts, fun) do
    case battery_slot(opts) do
      nil ->
        fun.()

      slot ->
        case Battery.enter(task.project_id, slot) do
          :ok ->
            try do
              fun.()
            after
              Battery.leave(task.project_id, slot)
            end

          {:busy, reason} ->
            seconds = ProjectGate.retry_seconds()

            Logger.info(
              "queue: project #{task.project_id} battery busy (#{reason}); verifier of task #{task.id} waits #{seconds}s"
            )

            {:wall, seconds}
        end
    end
  end

  # The criteria marked `needs_app` run with the app up, in the task's tree (R-E3e).
  defp run_criteria(task) do
    task.criteria
    |> Enum.map(&mechanical_criterion/1)
    |> Suite.append(task.project.path, detect: false)
    |> Server.run_criteria(task.project.path)
  end

  defp mechanical_criterion(criterion) do
    %{
      text: criterion.text,
      command: criterion.command,
      checked: false,
      implicit: false,
      needs_app: Map.get(criterion, :needs_app, false)
    }
  end

  defp battery_slot(opts) do
    if Workspace.isolation(opts) == :worktree and Keyword.get(opts, :gate) != false do
      %{server: gate_opts(opts), wait_ms: Keyword.get(opts, :battery_wait_ms)}
    end
  end

  defp rebase_on_main(task, opts) do
    case Keyword.fetch(opts, :main_root) do
      :error ->
        :ok

      {:ok, main_root} ->
        wt_opts = Workspace.worktree_opts(opts)

        case Worktree.rebase(main_root, task.project_id, task.code, wt_opts) do
          # A good rebase does not zero the integration wall count: only a settled outcome does
          # (`finish_settled/7`), or a fast-forward that keeps failing would never reach the cap.
          {:ok, _rebased} ->
            :ok

          {:error, {:conflict, files}} ->
            {:conflict,
             integration_failure(
               main_root,
               "conflict with the main in: " <> Enum.join(files, ", ")
             )}

          {:error, reason} ->
            Logger.warning(
              "queue: task #{task.id} - the rebase on the main failed: #{inspect(reason)}"
            )

            integration_wall(
              task,
              :verifier,
              @integration_wall_seconds,
              "the rebase on the main failed: " <> inspect(reason)
            )
        end
    end
  end

  defp integration_failure(main_root, output) do
    %{
      text: "integrates with the main branch",
      command: "git rebase " <> main_name(main_root),
      state: :failed,
      refusal: nil,
      class: :delivery,
      rerun: false,
      implicit: true,
      output: output,
      exit_status: 1,
      mirror: false
    }
  end

  defp main_name(main_root) do
    case Worktree.main_branch(main_root) do
      {:ok, name} -> name
      _ -> "main"
    end
  end

  # An approved verification is only approved once the task is ON the main: with the gate in
  # exclusive mode, the loose management files are committed and the main fast-forwards to the
  # task's branch (already rebased and verified). The main may have moved since the rebase, but
  # only by management commits (the verifier queue is 1-wide): then the branch is rebased again
  # and the fast-forward retried without verifying again. Anything else is a wall.
  defp integrate(task, opts) do
    {:ok, main_root} = Keyword.fetch(opts, :main_root)
    opts = Keyword.put_new(opts, :gate_attempts, @integration_gate_attempts)

    result =
      Workspace.exclusively(task.project_id, opts, fn ->
        Worktree.clear_stale_lock(main_root, Workspace.worktree_opts(opts))

        with :ok <- Workspace.sync_management(main_root),
             {:ok, from} <- main_head(main_root),
             {:ok, hash} <-
               fast_forward(main_root, task, Workspace.worktree_opts(opts), @integration_attempts) do
          record_range(main_root, task.code, from, hash)
          {:ok, hash}
        end
      end)

    case result do
      {:ok, hash} ->
        {:ok, "Integrated into #{main_name(main_root)}: `#{hash}`"}

      {:wait, :gate_busy, seconds} ->
        {:wall, seconds}

      {:wall, seconds} ->
        {:wall, seconds}

      {:error, reason} ->
        Logger.warning("queue: task #{task.id} - the integration failed: #{inspect(reason)}")

        integration_wall(
          task,
          :verifier,
          @integration_error_wall_seconds,
          "the integration failed: " <> inspect(reason)
        )
    end
  end

  # Which of the main's commits are the task's, for a reviewer that refuses it (`revert/2`). A
  # range that cannot be written only warns: the task is on the main all the same.
  defp record_range(main_root, code, from, to) do
    case Integration.record(main_root, code, from, to) do
      :ok ->
        :ok

      error ->
        Logger.warning(
          "queue: #{code} - the integrated range could not be recorded (a refusal will not " <>
            "revert it): #{inspect(error)}"
        )
    end
  end

  # The main receives a task at the verifier's gate (`integrate/2`), before the reviewer reads it.
  # A reviewer that refuses it takes the task's commits back out of the main (R-W2), and the main
  # still has one writer that only advances with the battery green (R-W2b):
  #
  #   1. under the exclusive gate, the revert is made in the task's tree (`Integration.undo/3`) on
  #      top of the main's head; nothing moves;
  #   2. out of the gate, holding the battery slot, the project's suite runs on that revert
  #      (`Integration.prove/2`): the main it would leave behind was never tested;
  #   3. green, under the gate: the main fast-forwards to it if its head is still the one the
  #      revert was built on; moved only in `_management/`, the revert is made again and lands
  #      without a new battery (the rule of `catch_up/4`); moved in code, ONE more round.
  #
  # Anything else (red, inconclusive, the gate or the slot not free in time, git failing, the
  # main moving twice) leaves the main as it is, marked (`refs/factory/refused/<code>`, read by
  # `Factory.Delivery.check/1`), and the tree back where it was, so the rework starts from the
  # code the main holds; a revert that conflicts with later work ends the same way. The reviewer's
  # session already ran: the verdict is settled in this job, never a wall that pays it again.
  @revert_rounds 2

  defp revert(task, opts) do
    {:ok, main_root} = Keyword.fetch(opts, :main_root)
    opts = Keyword.put_new(opts, :gate_attempts, @integration_gate_attempts)
    revert_round(task, main_root, opts, 1, nil)
  end

  defp revert_round(task, main_root, opts, round, tip) do
    undo = fn -> Integration.undo(main_root, task.project.path, task.code) end

    case under_gate(task, main_root, opts, undo) do
      {:ok, undone} ->
        tip = tip || undone.tip

        case prove_revert(task, undone, opts) do
          :green -> land_revert(task, main_root, opts, round, tip, undone)
          {:unproven, why} -> keep_refused(task, main_root, tip, why)
        end

      other ->
        revert_settled(task, main_root, tip, other)
    end
  end

  # `fun` under the exclusive gate, after the loose management files are committed on the main.
  defp under_gate(task, main_root, opts, fun) do
    Workspace.exclusively(task.project_id, opts, fn ->
      Worktree.clear_stale_lock(main_root, Workspace.worktree_opts(opts))
      with :ok <- Workspace.sync_management(main_root), do: fun.()
    end)
  end

  defp prove_revert(task, %{revert: revert}, opts) do
    case with_battery(task, opts, fn -> Integration.prove(task.project.path, revert) end) do
      {:ok, results} -> proven(results)
      {:wall, _seconds} -> {:unproven, "the battery slot did not come free in time"}
      {:error, reason} -> {:unproven, "git failed setting up the proof: " <> inspect(reason)}
    end
  end

  defp proven(results) do
    case Enum.reject(results, &(&1.state == :passed)) do
      [] ->
        :green

      unproven ->
        {:unproven, "the suite did not pass on the main without the task:\n" <> tails(unproven)}
    end
  end

  @revert_tail_lines 20

  defp tails(results), do: Enum.map_join(results, "\n", &tail/1)

  defp tail(result) do
    output =
      result
      |> Map.get(:output, "")
      |> to_string()
      |> String.split(~r/\r?\n/)
      |> Enum.take(-@revert_tail_lines)
      |> Enum.join("\n")
      |> String.trim()

    line = "- `#{result.command}` -> #{result.state}"
    if output == "", do: line, else: line <> "\n```\n" <> output <> "\n```"
  end

  defp land_revert(task, main_root, opts, round, tip, undone) do
    landed =
      under_gate(task, main_root, opts, fn ->
        with {:ok, now} <- main_head(main_root), do: land_on(main_root, task, undone, now)
      end)

    case landed do
      :moved when round < @revert_rounds ->
        revert_round(task, main_root, opts, round + 1, tip)

      :moved ->
        keep_refused(
          task,
          main_root,
          tip,
          "the main moved in code while the revert was being proven, #{round} times"
        )

      other ->
        revert_settled(task, main_root, tip, other)
    end
  end

  defp land_on(main_root, task, %{head: head} = undone, head),
    do: fast_forward_revert(main_root, task, undone)

  defp land_on(main_root, task, %{head: head}, now) do
    if management_only?(main_root, head, now), do: redo_revert(main_root, task), else: :moved
  end

  # The main moved only in management files: the revert, already proven, is made again on top.
  defp redo_revert(main_root, task) do
    case Integration.undo(main_root, task.project.path, task.code) do
      {:ok, undone} -> fast_forward_revert(main_root, task, undone)
      other -> other
    end
  end

  defp fast_forward_revert(main_root, task, %{revert: revert, base: base, range: range}) do
    with {:ok, hash} <- Worktree.fast_forward(main_root, task.code, revert) do
      Integration.forget(main_root, task.code)
      main = main_name(main_root)

      {:reverted,
       "Reverted from #{main}: `#{hash}` (the reviewer refused `#{range}`; the suite passed " <>
         "on the revert); the rework starts from `#{base}`, which applies the refused work " <>
         "again on top of #{main}."}
    end
  end

  defp revert_settled(_task, _main_root, _tip, {:reverted, note}), do: {:ok, note}
  defp revert_settled(_task, _main_root, _tip, :none), do: {:ok, nil}

  defp revert_settled(task, main_root, tip, {:conflict, files, range}) do
    main = main_name(main_root)
    _ = Integration.mark_refused(main_root, task.code)
    _ = if tip, do: Integration.put_back(task.project.path, tip)

    {:ok,
     "The revert of `#{range}` conflicts on #{main} in: #{Enum.join(files, ", ")}; #{main} " <>
       "keeps the refused work (marked `refs/factory/refused/#{task.code}`) and the rework " <>
       "starts from it."}
  end

  defp revert_settled(task, main_root, tip, {:wait, :gate_busy, _seconds}),
    do: keep_refused(task, main_root, tip, "the project gate did not come free in time")

  defp revert_settled(task, main_root, tip, {:error, reason}) do
    Logger.warning("queue: task #{task.id} - the revert failed: #{inspect(reason)}")
    keep_refused(task, main_root, tip, "git failed: " <> inspect(reason))
  end

  # Without proof the main stays and the mark holds; the tree goes back to `tip`, the code the main
  # has, where the rework starts.
  defp keep_refused(task, main_root, tip, why) do
    main = main_name(main_root)
    _ = Integration.mark_refused(main_root, task.code)
    _ = if tip, do: Integration.put_back(task.project.path, tip)

    {:ok,
     "The revert of the refused work was not proven, so #{main} keeps it (marked " <>
       "`refs/factory/refused/#{task.code}`) and the rework starts from it: " <> why}
  end

  defp fast_forward(main_root, task, wt_opts, attempts) do
    case Worktree.fast_forward(main_root, task.code) do
      {:ok, hash} ->
        {:ok, hash}

      {:error, :not_fast_forward} when attempts > 0 ->
        catch_up(main_root, task, wt_opts, attempts)

      {:error, :not_fast_forward} ->
        {:wall, @integration_wall_seconds}

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp catch_up(main_root, task, wt_opts, attempts) do
    with {:ok, paths} <- Worktree.ahead_paths(main_root, task.code),
         true <- Enum.all?(paths, &String.starts_with?(&1, "_management/")),
         {:ok, _} <- Worktree.rebase(main_root, task.project_id, task.code, wt_opts) do
      fast_forward(main_root, task, wt_opts, attempts - 1)
    else
      # The main moved in more than management files: only a new verification can tell.
      false -> {:wall, @integration_wall_seconds}
      error -> error
    end
  end

  # --- The verification LOT (`Factory.Queue.Integration`) ---------------------------------------
  #
  # In `:worktree` the verifier of a task also verifies, with ONE battery, the other mechanical
  # tasks waiting in `in_testing`: their commits are chained on the integration bench, the
  # criteria and the suite run once on the top, and a green top is fast-forwarded into the main
  # in one go. A red top is never judged: the lot is split in halves, each a new lot. A lot of one
  # is the plain path (`run_and_judge/5`). `config :factory, :verify_batch` is its size (1 = off).

  defp lot_mode?(role, opts) do
    role == :verifier and Workspace.isolation(opts) == :worktree and Integration.limit(opts) > 1
  end

  defp verify_in_lots(task, work, plan, opts) do
    lead = %{task: task, work: work, plan: plan}

    if Integration.mechanical?(task, verifier_agent_mode(opts)) and not loose_work?(work) do
      opts = Keyword.put(opts, :lot_lead, task)

      lot_guarded(task, fn ->
        run_members([lead | lot_companions(task, opts)], opts)
      end)
    else
      run_and_judge(work, :verifier, plan, opts, &plan_in(&1, task, work, opts))
    end
  end

  # Work still loose in the areas means the builder's commit was refused: the plain path repeats it.
  defp loose_work?(work) do
    match?({:ok, [_ | _]}, Git.uncommitted(work.project.path, Enum.map(work.areas, & &1.path)))
  end

  defp lot_companions(lead, opts) do
    lead
    |> Integration.companions(Integration.limit(opts) - 1, verifier_agent_mode(opts))
    |> Enum.flat_map(&companion_member(&1, opts))
  end

  defp companion_member(other, opts) do
    with {:ok, %{mode: :worktree, root: tree}} <- Workspace.for_task(other, :verifier, opts),
         work = put_in(other.project.path, tree),
         false <- loose_work?(work) do
      [%{task: other, work: work, plan: nil}]
    else
      _not_ready_or_loose -> []
    end
  end

  # An exception while the lot runs is the factory's failure, never a rejection. It is the lead's
  # job that carries it (a counted wall); when the lead is already settled the others are not
  # touched and the error is only logged.
  defp lot_guarded(lead, fun) do
    fun.()
  rescue
    exception ->
      if Repo.get!(Task, lead.id).status == :in_testing do
        Events.dispatch_start(%{task_id: lead.id, role: :verifier, model: "none"})

        case recover_from_exception(lead, :verifier, exception, __STACKTRACE__) do
          :reraise -> reraise exception, __STACKTRACE__
          outcome -> outcome
        end
      else
        Logger.error(
          "queue: a verification lot raised after the lead settled: " <>
            Exception.message(exception)
        )

        :ok
      end
  end

  defp run_members(members, opts) do
    {landed, pending} = Enum.split_with(members, &landed?(&1, opts))
    Enum.each(landed, &settle_landed(&1, opts))
    run_group(pending, opts)
  end

  defp run_group([], _opts), do: :ok
  defp run_group([member], opts), do: single(member, opts)
  defp run_group(members, opts), do: run_lot(members, opts)

  # Integrating is idempotent: a task whose commits are already on the main (the verifier died
  # between the fast-forward and the transition) is approved without a new battery.
  defp landed?(member, opts), do: Integration.landed?(opts[:main_root], member.task.code)

  defp settle_landed(member, opts) do
    main_root = opts[:main_root]
    {:ok, head} = main_head(main_root)
    reset_branch(member, head)

    results = [
      %{
        text: "its commits are already on the main",
        command: "git cherry main task/#{member.task.code}",
        state: :passed,
        refusal: nil,
        class: nil,
        rerun: false,
        implicit: true,
        output: "",
        exit_status: 0,
        mirror: false
      }
    ]

    note = "Integrated into #{main_name(main_root)}: `#{head}` (already on the main)"
    settle_member(member, results, note, opts)
  end

  defp main_head(main_root) do
    case Command.run(main_root, "git", ["rev-parse", "HEAD"]) do
      {:ok, %{code: 0, stdout: out}} -> {:ok, String.trim(out)}
      other -> {:error, other}
    end
  end

  defp single(member, opts) do
    {:ok, plan} = if member.plan, do: {:ok, member.plan}, else: plan(member.task, :verifier, opts)

    run_and_judge(
      member.work,
      :verifier,
      plan,
      opts,
      &plan_in(&1, member.task, member.work, opts)
    )
  end

  # The verdict of a member is recorded exactly as the plain path does: its own cycle, its own
  # dispatch (model "none"), its own start and stop events.
  defp settle_member(member, results, integrated_note, opts) do
    Events.dispatch_start(%{task_id: member.task.id, role: :verifier, model: "none"})

    opts =
      if integrated_note,
        do: Keyword.put(opts, :pre_integrated, integrated_note),
        else: opts

    finish(
      member.work,
      :verifier,
      no_session_summary(results),
      %{model: "none", note: nil},
      DateTime.utc_now(),
      opts
    )
  end

  defp reset_branch(member, commit) do
    case Command.run(member.work.project.path, "git", ["reset", "--hard", commit]) do
      {:ok, %{code: 0}} ->
        :ok

      other ->
        Logger.warning(
          "queue: task #{member.task.code}: its branch stays behind the main: #{inspect(other)}"
        )
    end
  end

  defp run_lot(members, opts) do
    project_id = hd(members).task.project_id
    wt_opts = Workspace.worktree_opts(opts)

    guard = fn work -> Workspace.exclusively(project_id, opts, work) end

    case Integration.start(opts[:main_root], project_id, wt_opts, guard) do
      {:ok, bench, head} ->
        chain_lot(members, %{bench: bench, head: head}, opts)

      {:wait, :gate_busy, seconds} ->
        lot_wall(seconds, opts)

      {:error, reason} ->
        without_lot(members, "the integration bench could not be prepared", reason, opts)
    end
  end

  # The bench belongs to every task of the project, so a bench that cannot be prepared is not a
  # failure of the lead: no wall is counted, the bench is set aside to be rebuilt by the next lot,
  # and the group is verified one by one, as if it had no lot. A wall one of them returns stops
  # and is returned, as in `split_lot/2`.
  defp without_lot(members, motive, reason, opts) do
    Logger.warning("queue: #{motive}; the group is verified without a lot: #{inspect(reason)}")
    set_bench_aside(hd(members).task.project_id, opts)

    Enum.reduce_while(members, :ok, fn member, :ok ->
      case single(member, opts) do
        :ok -> {:cont, :ok}
        wall -> {:halt, wall}
      end
    end)
  end

  defp set_bench_aside(project_id, opts) do
    root = opts[:main_root]
    wt_opts = Workspace.worktree_opts(opts)

    aside = fn ->
      Worktree.detach(root, project_id, Integration.bench_code(), wt_opts)
    end

    case Workspace.exclusively(project_id, opts, aside) do
      {:ok, _aside} ->
        :ok

      other ->
        Logger.warning("queue: the integration bench could not be set aside: #{inspect(other)}")
    end
  end

  defp chain_lot(members, built, opts) do
    main_root = opts[:main_root]
    codes = Enum.map(members, & &1.task.code)

    case Integration.chain(built.bench, main_root, built.head, codes) do
      {:ok, %{chained: chained, conflicts: conflicts, top: top}} ->
        # `deferred` is not settled here: that task conflicts only with a neighbour not proven yet,
        # so it stays in `in_testing` for its own job, with no cycle and no event.
        by_code = Map.new(members, &{&1.task.code, &1})

        for %{code: code, files: files} <- conflicts do
          output = "conflict with the main in: " <> Enum.join(files, ", ")

          _ =
            settle_member(
              Map.fetch!(by_code, code),
              [integration_failure(main_root, output)],
              nil,
              opts
            )
        end

        survivors = Enum.map(chained, &Map.put(Map.fetch!(by_code, &1.code), :link, &1))
        prove_lot(survivors, Map.put(built, :top, top), opts)

      {:error, reason} ->
        without_lot(members, "the chain of the lot failed", reason, opts)
    end
  end

  defp prove_lot(survivors, _built, opts) when length(survivors) < 2,
    do: run_group(survivors, opts)

  defp prove_lot(survivors, built, opts) do
    lists =
      Enum.map(survivors, fn member ->
        Enum.map(member.task.criteria, &mechanical_criterion/1)
      end)

    lead = Keyword.fetch!(opts, :lot_lead)

    # The chain may bring the lockfile of a task not integrated yet: the bench installs again.
    _ = Integration.refresh_setup(opts[:main_root], built, Workspace.worktree_opts(opts))

    case with_battery(lead, opts, fn -> Integration.run_criteria(lists, built.bench) end) do
      {:wall, seconds} ->
        lot_wall(seconds, opts)

      per_task ->
        proven = Enum.zip(survivors, per_task)

        if Enum.all?(proven, &green?/1),
          do: integrate_lot(proven, built, opts),
          else: split_lot(survivors, opts)
    end
  end

  defp green?({member, results}) do
    match?({:in_review, _, _}, judge(:verifier, member.work, no_session_summary(results)))
  end

  # No verdict comes out of a red top: each half is a lot of its own, the second one rebuilt on
  # the main the first one left.
  defp split_lot(survivors, opts) do
    {first, second} = Enum.split(survivors, div(length(survivors) + 1, 2))

    case run_group(first, opts) do
      :ok -> run_group(second, opts)
      wall -> wall
    end
  end

  # Under the exclusive gate: the loose management files are committed; if the main moved only in
  # `_management/` since the bench was built, the chain is rebuilt on it WITHOUT a new battery;
  # moved in code, the lot starts over (a wall). Then the main fast-forwards to the top.
  defp integrate_lot(proven, built, opts) do
    main_root = opts[:main_root]
    lead = Keyword.fetch!(opts, :lot_lead)
    wt_opts = Workspace.worktree_opts(opts)
    gate_opts = Keyword.put_new(opts, :gate_attempts, @integration_gate_attempts)

    result =
      Workspace.exclusively(lead.project_id, gate_opts, fn ->
        Worktree.clear_stale_lock(main_root, wt_opts)

        with :ok <- Workspace.sync_management(main_root),
             {:ok, chain} <- current_chain(proven, built, lead, opts),
             {:ok, from} <- main_head(main_root),
             {:ok, hash} <- Worktree.fast_forward(main_root, "batch", chain.top) do
          record_lot(main_root, proven, from, chain.commits)
          {:ok, hash, chain.commits}
        end
      end)

    case result do
      {:ok, hash, commits} ->
        settle_lot(proven, hash, commits, opts)

      {:wait, :gate_busy, seconds} ->
        lot_wall(seconds, opts)

      {:wall, seconds} ->
        lot_wall(seconds, opts)

      {:error, :not_fast_forward} ->
        lot_wall(@integration_wall_seconds, opts)

      {:error, reason} ->
        lot_error("the integration of the lot failed: " <> inspect(reason), opts)
    end
  end

  # The chain is linear: each member's commits sit between the previous member's and its own.
  defp record_lot(main_root, proven, from, commits) do
    Enum.reduce(proven, from, fn {member, _results}, previous ->
      to = Map.fetch!(commits, member.task.code)
      record_range(main_root, member.task.code, previous, to)
      to
    end)
  end

  defp current_chain(proven, built, lead, opts) do
    main_root = opts[:main_root]
    commits = Map.new(proven, fn {member, _results} -> {member.task.code, member.link.commit} end)

    with {:ok, current} <- main_head(main_root) do
      cond do
        current == built.head ->
          {:ok, %{top: built.top, commits: commits}}

        management_only?(main_root, built.head, current) ->
          rebuild_chain(proven, lead, opts)

        true ->
          {:wall, @integration_wall_seconds}
      end
    end
  end

  defp management_only?(main_root, from, to) do
    case Integration.moved_paths(main_root, from, to) do
      {:ok, paths} -> Enum.all?(paths, &String.starts_with?(&1, "_management/"))
      _ -> false
    end
  end

  defp rebuild_chain(proven, lead, opts) do
    main_root = opts[:main_root]
    codes = Enum.map(proven, fn {member, _results} -> member.task.code end)

    with {:ok, bench, head} <-
           Integration.start(main_root, lead.project_id, Workspace.worktree_opts(opts)),
         {:ok, %{chained: chained, conflicts: [], deferred: [], top: top}} <-
           Integration.chain(bench, main_root, head, codes) do
      {:ok, %{top: top, commits: Map.new(chained, &{&1.code, &1.commit})}}
    else
      {:ok, _left_out} -> {:wall, @integration_wall_seconds}
      error -> error
    end
  end

  # The main already has the lot. From here a fall is harmless: the next job finds the commits
  # on the main and approves without a battery. The branches move only now, and the cycles follow.
  defp settle_lot(proven, hash, commits, opts) do
    if lot_hook(opts) == :crash do
      :ok
    else
      main_root = opts[:main_root]
      note = "Integrated into #{main_name(main_root)}: `#{hash}` (batch of #{length(proven)})"

      for {member, results} <- proven do
        reset_branch(member, Map.fetch!(commits, member.task.code))
        _ = settle_member(member, results, note, opts)
      end

      :ok
    end
  end

  # A seam for tests: called once the main has the lot; `:crash` stops before any transition.
  defp lot_hook(opts) do
    case Keyword.get(opts, :after_ff) do
      fun when is_function(fun, 0) -> fun.()
      _none -> :go
    end
  end

  # Nothing was judged: the lead's job goes back to the queue (no transition, no attempt). The
  # stop event is the lead's, and only if the lead was not settled in the meantime.
  defp lot_wall(seconds, opts) do
    lead = Keyword.fetch!(opts, :lot_lead)

    if Repo.get!(Task, lead.id).status == :in_testing do
      Events.dispatch_start(%{task_id: lead.id, role: :verifier, model: "none"})

      Events.dispatch_stop(%{
        task_id: lead.id,
        outcome: {:wall, :integration},
        turns: 0,
        spent_usd: 0.0
      })
    end

    {:wall, seconds}
  end

  defp lot_error(motive, opts), do: lot_failure(@integration_error_wall_seconds, motive, opts)

  defp lot_failure(seconds, motive, opts) do
    lead = Keyword.fetch!(opts, :lot_lead)

    case integration_wall(lead, :verifier, seconds, motive) do
      {:halt, reason} ->
        halt_integration(lead, reason)
        :ok

      {:wall, seconds} ->
        lot_wall(seconds, opts)
    end
  end

  # Runs the agent, or, when the machine alone decides the verifier gate, skips the session and
  # answers with an empty summary (no turns, no usage, no spend): the cycle and the dispatch are
  # still recorded and the stop event still fires.
  defp run_or_skip(task, :verifier, plan, results, opts) do
    track = Tracks.for_domain(task.project.domain)

    if Verifier.agent_needed?(track, results, verifier_agent_mode(opts)) and
         not waits_for_suite_owner?(task, results) do
      message =
        plan.message <> "\n\n" <> Verifier.mechanical_block(Criteria.report(results))

      message = Context.append(%{text: message}, Dispatch.memory_block(task))

      case run_agent(task, :verifier, %{plan | message: message}, opts) do
        {:finished, summary} -> {:finished, Map.put(summary, :mechanical, results)}
        other -> other
      end
    else
      {:finished, no_session_summary(results)}
    end
  end

  defp run_or_skip(task, :reviewer, plan, _mechanical, opts) do
    run_agent(task, :reviewer, %{plan | message: plan.message <> diff_block(task)}, opts)
  end

  defp run_or_skip(task, :builder, plan, _mechanical, opts) do
    message = Context.append(%{text: plan.message}, Keyword.get(opts, :inheritance))
    run_agent(task, :builder, %{plan | message: message}, opts)
  end

  # The reviewer's message ends with the task's committed diff (after the cached prefix, like the
  # verifier's `<mechanical-pass>`): what the machine knows for free is not hunted with turns.
  # No commit, or git failing: no block (a warning in the log), the dispatch goes on.
  defp diff_block(task) do
    case Git.task_diff(task.project.path, task.code, Enum.map(task.areas, & &1.path)) do
      {:ok, %{commits: []}} ->
        ""

      {:ok, diff} ->
        render_diff(diff)

      {:error, reason} ->
        Logger.warning(
          "queue: task #{task.id} - the reviewer's diff could not be built: #{inspect(reason)}"
        )

        ""
    end
  end

  defp render_diff(diff) do
    commits = Enum.join(diff.commits, " ")

    note =
      if diff.truncated? do
        "\n\n[patch truncated: these files are NOT shown, read them with `read`: " <>
          Enum.join(diff.omitted, ", ") <> "]"
      else
        ""
      end

    foreign =
      case diff.foreign do
        [] ->
          ""

        hashes ->
          "[other commits changed these paths between this task's commits (" <>
            Enum.join(hashes, " ") <>
            "); the patch shows this task's commits one by one]\n\n"
      end

    "\n\n" <>
      ~s(<diff commits="#{commits}" truncated="#{diff.truncated?}">\n) <>
      diff.stat <> "\n\n" <> foreign <> diff.patch <> note <> "\n</diff>"
  end

  defp verifier_agent_mode(opts) do
    Keyword.get_lazy(opts, :verifier_agent, fn ->
      Application.get_env(:factory, :verifier_agent, :when_needed)
    end)
  end

  defp no_session_summary(results) do
    %{
      outcome: :end_turn,
      turns: 0,
      spent_usd: 0.0,
      usages: [],
      messages: [],
      reports: [],
      requested_entries: [],
      mechanical: results,
      no_session: true
    }
  end

  # The dispatch of a verification with no session records model "none".
  defp plan_for(plan, %{no_session: true}), do: %{plan | model: "none"}
  defp plan_for(plan, _summary), do: plan

  # How this dispatch runs: model, turn cap, message and a note for the cycle report. Only the
  # builder asks the ladder; a first run (`attempts == 0`) gets the base model and the whole
  # task. `attempts` is read here, never written (only `Transition` writes it).
  defp plan(task, :builder, opts) do
    finished = finished_runs(task)

    situation = %{
      replanned_from: task.replanned_from_id,
      dispatches_in_round:
        Keyword.get_lazy(opts, :dispatches_in_round, fn -> dispatches_in_round(task) end),
      specialists_used: specialists_used(task, finished)
    }

    with :ok <- check_redispatch_budget(task),
         step <- Ladder.next_step(Map.put(situation, :attempts, finished)) do
      plan_from_step(task, step, finished)
    end
  end

  defp plan(task, role, _opts), do: {:ok, first_plan(task, role)}

  # A task being dispatched AGAIN (`attempts >= 1`) must fit in its own cap — checked only
  # here, before anything starts, so no dispatch in flight is ever cut. A task over its cap
  # is blocked: left `in_progress` with no job it would keep the autopilot waiting forever.
  defp check_redispatch_budget(task) do
    case redispatch_check(task) do
      :ok ->
        :ok

      {:stop, reason} ->
        # Spend is a sign of SIZE like exhausted cycles: same decision (`exhausted/3`), so a
        # task never replanned is split instead of left to a human.
        # The motive quotes the pilot's cap, so it is written BEFORE the transition: the event
        # of `blocked` can make the pilot decide (and stop) before this process reads it.
        motive = budget_motive(task)

        _ =
          with {:ok, blocked} <- Transition.apply(task, :blocked) do
            exhausted(blocked, motive)
          end

        # The stop event is emitted once, by `execute/3`, for every `{:stop, _}` of the plan.
        {:stop, reason}
    end
  end

  # The first run (zero attempts) is not a redispatch: nothing to check.
  defp redispatch_check(task) when task.attempts == 0, do: :ok
  defp redispatch_check(task), do: History.check_redispatch(task)

  defp plan_from_step(task, step, finished) do
    case step do
      {:stop, reason} -> {:stop, reason}
      {:ok, _decision} when finished == 0 -> {:ok, first_plan(task, :builder)}
      {:ok, %{step: step}} when step in [:replan, :block] -> {:stop, step}
      {:ok, decision} -> {:ok, rework_plan(task, decision, finished)}
    end
  end

  defp first_plan(task, role) do
    model = model_for(role, :base, Tracks.for_domain(task.project.domain))

    planned = Dispatch.plan_entries(task, role: role)
    message_for = &initial_message(&1, role, model, planned)

    {message, doctrine} = message_for.(task)

    %{
      model: model,
      max_turns: @max_turns,
      message: message,
      doctrine: doctrine,
      message_for: message_for,
      entries: planned,
      note: nil
    }
  end

  defp rework_plan(task, decision, finished) do
    gate_cycle = last_gate_cycle(task)

    policy =
      Diagnosis.diagnose(last_failure(task, gate_cycle), Keyword.put([], :attempts, finished))

    resolution = resolve_specialist(task, decision)
    model = model_for(:builder, decision.model)
    planned = Dispatch.plan_entries(task, role: :builder)

    message_for = fn t ->
      {initial, doctrine} = initial_message(t, :builder, model, planned)

      text =
        [Policy.for_dispatch(policy), rejection_block(gate_cycle), initial]
        |> Enum.reject(&is_nil/1)
        |> Enum.join("\n\n")

      {text, doctrine}
    end

    {message, doctrine} = message_for.(task)

    %{
      model: model,
      max_turns: policy.turns,
      message: message,
      doctrine: doctrine,
      message_for: message_for,
      entries: planned,
      note: "Ladder: #{decision.step} (#{decision.reason}). #{describe(resolution)}"
    }
  end

  defp rejection_block(nil), do: nil

  defp rejection_block(cycle),
    do: Rejection.block(gate_of(cycle), cycle.number, cycle.report)

  # `attempts` counts builder HAND-OFFS: it already includes the run in flight (a rework
  # transition into `in_progress` spends it). The ladder reasons about runs that FINISHED and
  # failed, so a task in `in_progress` has `attempts - 1` of them; the 1st dispatch of a
  # `ready` task has none. Feeding the raw counter made cycle 2 look like the 2nd failure and
  # cycle 3 look exhausted.
  defp finished_runs(%Task{status: :in_progress} = task), do: max(task.attempts - 1, 0)
  defp finished_runs(_task), do: 0

  # A "round" does not exist in the Oban queue, so it is a time window: dispatches RECORDED for
  # the task in the last `@round_window_hours`. A quota wall (snooze) records no dispatch, so
  # a task that only hit a wall never fills the cap; old dispatches age out, so the task is
  # never stuck for good. A legitimate task has at most 9 (3 cycles x 3 roles).
  defp dispatches_in_round(%Task{id: task_id}) do
    since = DateTime.add(DateTime.utc_now(), -@round_window_hours * 3600, :second)

    Repo.one(
      from d in DispatchRow,
        join: c in Cycle,
        on: c.id == d.cycle_id,
        where: c.task_id == ^task_id and d.inserted_at >= ^since,
        select: count(d.id)
    )
  end

  # Seconds until the OLDEST dispatch inside the round window leaves it (floor
  # `@round_wait_floor_seconds`, also used when none is recorded: the count came from `opts`).
  defp round_frees_in(%Task{id: task_id}) do
    window = @round_window_hours * 3600
    since = DateTime.add(DateTime.utc_now(), -window, :second)

    oldest =
      Repo.one(
        from d in DispatchRow,
          join: c in Cycle,
          on: c.id == d.cycle_id,
          where: c.task_id == ^task_id and d.inserted_at >= ^since,
          select: min(d.inserted_at)
      )

    case oldest do
      nil ->
        @round_wait_floor_seconds

      at ->
        at
        |> DateTime.add(window, :second)
        |> DateTime.diff(DateTime.utc_now(), :second)
        |> max(@round_wait_floor_seconds)
    end
  end

  @doc """
  The concrete model id the ladder tier (`:base | :reinforced`) maps to for `role` on `track`.

  On the `:generic` track a role's `generic:` entry wins over the tier; without one (or on the
  `:software` track) the tier decides, and a missing tier falls back to `base`. A role map
  configured by hand replaces the default one whole, so a hand-set `verifier.base` with no
  `generic:` holds on both tracks.
  """
  @spec model_for(atom(), :base | :reinforced, Tracks.t()) :: String.t()
  def model_for(role, tier, track \\ :software) do
    models = Application.get_env(:factory, :models, @default_models)
    by_role = Map.get(models, role) || Map.fetch!(@default_models, role)
    track_model(by_role, track) || Map.get(by_role, tier) || Map.fetch!(by_role, :base)
  end

  defp track_model(by_role, :generic), do: Map.get(by_role, :generic)
  defp track_model(_by_role, _track), do: nil

  # The specialist is dropped (generic reinforced builder) only on `:switch_specialist`.
  defp resolve_specialist(_task, %{specialist: :generic_reinforced}),
    do: Resolution.resolve(:builder, nil, [])

  defp resolve_specialist(task, _decision), do: Team.resolve(task, :builder)

  defp describe(%Resolution{specialist: nil}), do: "Specialist: none (generic builder)."
  defp describe(%Resolution{specialist: s}), do: "Specialist: #{s.identifier}."

  # Every builder run so far used the task's specialist: the switch is what ends that.
  defp specialists_used(%Task{specialist_id: nil}, _finished), do: []

  defp specialists_used(task, finished) do
    identifier =
      case Team.resolve(task, :builder) do
        %Resolution{specialist: %{identifier: identifier}} -> identifier
        _other -> nil
      end

    List.duplicate(identifier, finished)
  end

  # The cycle that sent the task back last: a verifier or reviewer that did not approve, or a
  # builder whose commit was refused (changes outside the areas). An approval is not a
  # rejection, and any other builder cycle is not a gate.
  defp last_gate_cycle(task) do
    Repo.one(
      from c in Cycle,
        where:
          c.task_id == ^task.id and
            ((c.role in ["verifier", "reviewer"] and c.outcome != "approved") or
               (c.role == "builder" and c.outcome == "commit_refused")),
        order_by: [desc: c.id],
        limit: 1
    )
  end

  defp gate_of(%Cycle{role: "verifier"}), do: :verifier
  defp gate_of(%Cycle{role: "reviewer"}), do: :reviewer
  defp gate_of(%Cycle{role: "builder"}), do: :commit

  # The failure of the last gate, read from its recorded report: the findings and conformance
  # the reviewer wrote, the criteria the verifier's command pass failed, and the blocker the
  # builder declared in its own last cycle.
  defp last_failure(task, cycle) do
    report = if cycle, do: cycle.report || "", else: ""

    %{
      findings: Reviewer.parse_findings(report),
      conformance: Reviewer.parse_conformance(report),
      failed_criteria: failed_criteria(cycle, report),
      blocker: declared_blocker(task),
      goal: task.goal || task.title
    }
  end

  defp failed_criteria(%Cycle{role: "verifier"}, report) do
    report |> Criteria.failed_from_report() |> Enum.map(&"#{&1.text} (`#{&1.command}`)")
  end

  defp failed_criteria(_cycle, _report), do: []

  # `## blocker` is the section `ReportResult` writes into the builder's cycle report.
  @blocker_section ~r/^## blocker\n(.*?)(?:\n\n## |\n\n---|\z)/ms

  defp declared_blocker(task) do
    report =
      Repo.one(
        from c in Cycle,
          where: c.task_id == ^task.id and c.role == "builder",
          order_by: [desc: c.id],
          limit: 1,
          select: c.report
      )

    with true <- is_binary(report),
         [_whole, text] <- Regex.run(@blocker_section, report),
         trimmed when trimmed != "" <- String.trim(text) do
      trimmed
    else
      _no_blocker -> nil
    end
  end

  defp load(task_id) do
    Task
    |> Repo.get!(task_id)
    |> Repo.preload([:project, :specialist, :areas, :criteria])
  end

  # Only the builder of a still `ready` task marks the start of execution (and spends the
  # attempt). Other roles, or a re-dispatch, leave the state alone until judgement.
  defp ensure_in_progress(%Task{status: :ready} = task, :builder) do
    {:ok, _} = Transition.apply(task, :in_progress)
    :ok
  end

  defp ensure_in_progress(_task, _role), do: :ok

  # Under a `:full_agent` provider (the CLI) the doctrine band leaves the message and travels as
  # the request's prefix, which the adapter puts in the system prompt: same bytes on every task of
  # the project and role, so the next session reads it from the cache. Any other provider, or a
  # message that does not hold the band exactly once, keeps the whole message as it always was.
  defp split_doctrine(%{message: message} = plan) do
    doctrine = Map.get(plan, :doctrine)

    with :full_agent <- Provider.family(Provider.configured()),
         {:ok, rest} <- Dispatch.without_doctrine(message, doctrine) do
      {[%Factory.Provider.Block{text: doctrine, cache_breakpoint: true}], rest}
    else
      _ -> {[], message}
    end
  end

  defp run_agent(task, role, plan, opts) do
    owner = self()
    ref = make_ref()
    {prefix, content} = split_doctrine(plan)
    messages = [%{role: :user, content: content}]

    # In-memory collector for `report_result` calls: the `cycles` row only exists at the END
    # of the dispatch. It lives and dies with this dispatch.
    {:ok, collector} = ReportResult.start_collector()
    {:ok, catalog_log} = CatalogEntry.start_log()

    function = fn ->
      result =
        Loop.run(
          task_id: task.id,
          root: task.project.path,
          model: plan.model,
          role: Atom.to_string(role),
          prefix: prefix,
          messages: messages,
          max_turns: plan.max_turns,
          tools:
            tools_for(
              task,
              role,
              injected_entries(plan, task, role),
              collector,
              catalog_log,
              opts
            ),
          run_prefixes: Criteria.rehearsable_commands(task.criteria)
        )

      send(owner, {ref, :finished, result})
    end

    on_crash = fn _task_id, reason -> send(owner, {ref, :dead, reason}) end

    {:ok, _pid} = AgentSupervisor.start_agent(task.id, role, function, on_crash: on_crash)

    result =
      receive do
        {^ref, :finished, {:ok, summary}} ->
          summary = Map.put(summary, :requested_entries, CatalogEntry.requested(catalog_log))
          {:finished, attach_reports(summary, collector)}

        {^ref, :dead, reason} ->
          {:dead, reason}
      after
        @agent_wait -> {:dead, :no_response}
      end

    ReportResult.stop_collector(collector)
    CatalogEntry.stop_log(catalog_log)
    result
  end

  # Under the `claude` CLI `report_result` is served by `ClaudeCLI.ToolServer` from the same
  # bound tools; with the server off the collector stays empty and the report lives in the
  # fenced block of the final text. A real report always wins.
  defp attach_reports(summary, collector) do
    case ReportResult.reports(collector) do
      [] -> Map.put(summary, :reports, reports_from_final_text(summary))
      reports -> Map.put(summary, :reports, reports)
    end
  end

  defp reports_from_final_text(summary) do
    {reports, _warnings} = ReportResult.extract_from_text(final_message(summary))
    reports
  end

  # `role in @roles` is always known to the catalog, so `{:ok, _}` is an assertion.
  defp tools_for(task, role, injected, collector, catalog_log, opts) do
    {:ok, tools} =
      AgentTools.build(
        Atom.to_string(role),
        task.project.path,
        task.areas,
        collector,
        [
          catalog_log: catalog_log,
          hints: %{
            injected: injected,
            stack: task.project.stack || []
          }
        ] ++ battery_option(task, role, opts)
      )

    tools
  end

  # The `run` tool of a builder (or of the verifier's session) waits for the battery slot only
  # when it runs what the verifier runs: a rehearsable criterion or the suite.
  defp battery_option(task, role, opts) when role in [:builder, :verifier] do
    case battery_slot(opts) do
      nil ->
        []

      slot ->
        slot = if role == :builder, do: builder_slot(slot), else: slot

        [
          battery: %{
            commands: battery_commands(task),
            enter: fn -> Battery.enter(task.project_id, slot) end,
            leave: fn -> Battery.leave(task.project_id, slot) end
          }
        ]
    end
  end

  defp battery_option(_task, _role, _opts), do: []

  # A builder's `run` waits inside one tool call, and the session's prompt cache lives five
  # minutes (`ClaudeCLI.cache_env/0`): past that, the next turn writes the whole context again
  # and the slot in flight sat idle. So a builder waits at most `:builder_battery_wait_ms`
  # (4 min) and gets the busy refusal, free to do something else and try again. The verifier
  # keeps the long wait: its battery is the gate. `nil` is `Battery.enter/2`'s default (the
  # suite's timeout plus a minute).
  defp builder_slot(slot) do
    cap = Application.get_env(:factory, :builder_battery_wait_ms, 240_000)
    %{slot | wait_ms: min(slot.wait_ms || Suite.default_timeout() + 60_000, cap)}
  end

  defp battery_commands(task) do
    suite =
      case Suite.command(task.project.path, detect: false) do
        {:ok, command, _origin} -> [command]
        _ -> []
      end

    Enum.uniq(Criteria.rehearsable_commands(task.criteria) ++ suite)
  end

  # What the plan injected, not a recomputation (the selection ran once, in the plan). A plan
  # built without it (a test seam) recomputes, without registering gaps again.
  defp injected_entries(%{entries: %{project: project, task: task_ids}}, _task, _role),
    do: project ++ task_ids

  defp injected_entries(_plan, task, role), do: Dispatch.entries(task, gap: :none, role: role)

  defp initial_message(task, role, model, planned) do
    # The verifier's memory block is added only if its gate needs an agent (`run_or_skip/5`).
    {:ok, prefix} =
      Dispatch.build(task, role, doctrine_for(task, role),
        model: model,
        planned: planned,
        memory: role != :verifier
      )

    {prefix.text, Dispatch.doctrine_text(prefix)}
  end

  @doc """
  The doctrine (role text) `task` receives for `role`, chosen by the project's track
  (`Factory.Tracks.for_domain/1`). Public so tests can inspect what reaches the agent.
  """
  @spec doctrine_for(Task.t(), atom(), keyword()) :: String.t()
  def doctrine_for(task, role, opts \\ []) do
    text =
      task.project.domain
      |> Tracks.for_domain()
      |> doctrine_file(role)
      |> read_doctrine()

    if Levers.on?(:l2, opts) and role in @catalog_line_roles,
      do: text <> "\n" <> catalog_line() <> "\n",
      else: text
  end

  # Lever L2 (FAB-707.23): one line, in the builder, verifier and reviewer doctrines of both
  # tracks, telling the role to call `catalog(id)` for index entries that match its work.
  defp catalog_line do
    :factory
    |> Application.app_dir("priv")
    |> Path.join("doctrine/catalog-line.md")
    |> File.read!()
    |> String.trim()
  end

  defp doctrine_file(:software, role), do: Map.fetch!(@doctrine_by_role, role)
  defp doctrine_file(:generic, role), do: "generic/#{Tracks.agent(:generic, role)}.md"

  defp read_doctrine(file) do
    :factory
    |> Application.app_dir("priv")
    |> Path.join("doctrine/#{file}")
    |> File.read!()
  end

  defp finish(task, role, summary, plan, started_at, opts) do
    case judge(role, task, summary) do
      {:retry_environment, motive} ->
        retry_environment(task, role, summary, motive)

      {:retry_reviewer, motive} ->
        retry_reviewer(task, role, summary, motive)

      {:suite_owner, road} ->
        suite_road(task, role, summary, road)

      {to, gate_reason, gate_report} ->
        case gate_git(task, role, to, opts) do
          {:ok, note} ->
            report = join_reports(join_reports(gate_report, opts[:commit_retry_note]), note)
            verdict = {to, gate_reason, report, false}
            finish_settled(task, role, summary, plan, started_at, verdict, opts)

          {:wall, seconds} ->
            emit_stop(task, {:wall, :integration}, summary)
            {:wall, seconds}

          {:halt, motive} ->
            halt_integration(task, motive)
            emit_stop(task, summary.outcome, summary)
            :ok
        end

      # The fourth element says the stop is a defect of the PLAN (a broken criterion), so the
      # gate's own report is the motive `exhausted/3` receives.
      {to, gate_reason, gate_report, :plan_defect} ->
        finish_settled(
          task,
          role,
          summary,
          plan,
          started_at,
          {to, gate_reason, gate_report, true},
          opts
        )
    end
  end

  # The git side of a verdict in `:worktree` mode: an approved verification integrates
  # (`integrate/2`), a refused review reverts it (`revert/2`). Every other verdict, and every
  # verdict in `:shared` mode, goes straight on.
  defp gate_git(task, :reviewer, to, opts) when to != :done do
    if Keyword.has_key?(opts, :main_root), do: revert(task, opts), else: {:ok, nil}
  end

  defp gate_git(task, role, to, opts), do: integrate_if_approved(task, role, to, opts)

  defp integrate_if_approved(task, :verifier, :in_review, opts) do
    cond do
      Keyword.has_key?(opts, :pre_integrated) -> {:ok, Keyword.fetch!(opts, :pre_integrated)}
      Keyword.has_key?(opts, :main_root) -> integrate(task, opts)
      true -> {:ok, nil}
    end
  end

  defp integrate_if_approved(_task, _role, _to, _opts), do: {:ok, nil}

  defp join_reports(report, nil), do: report
  defp join_reports(nil, note), do: note
  defp join_reports(report, note), do: report <> "

" <> note

  # The streak of exceptions is the only one zeroed AFTER `settle/7` returns: recording the
  # verdict can itself raise (the `INSERT` of the cycle), and that exception has to find the
  # streak it adds to, or it is the 1st forever and the gate runs again without end. The lot
  # closes each member through here too, so the lead's streak follows the same rule.
  defp finish_settled(task, role, summary, plan, started_at, verdict, opts) do
    forget_environment_walls(task.id, role)
    forget_reviewer_walls(task.id, role)
    forget_integration_walls(task.id, role)
    result = settle(task, role, summary, plan, started_at, verdict, opts)
    forget_exception_walls(task.id, role)
    result
  end

  defp settle(
         task,
         role,
         summary,
         plan,
         started_at,
         {to, gate_reason, gate_report, plan_defect?},
         opts
       ) do
    # Only the builder commits, BEFORE `dispatch/3` applies the transition below.
    {commit_report, commit_status} = commit_for(role, task, opts)
    leaked? = commit_status == :leaked

    # A secret in the work BLOCKS the task (never the testing queue): a human must remove it,
    # and a replan would only re-split work that is not too big. A refused commit (changes
    # outside the areas) is a rejection of the builder: the work is not delivered, so the task
    # takes the same ladder as any rework (counts an attempt, blocks once exhausted).
    {to, gate_reason} =
      case commit_status do
        :leaked -> {:blocked, :secrets_found}
        :refused -> {if_approved(false, :in_testing, task), :commit_refused}
        :ok -> {to, gate_reason}
      end

    outcome = to_string(gate_reason)

    dispatch_opts = [
      role: Atom.to_string(role),
      outcome: outcome,
      report: cycle_report(role, summary, gate_report, commit_report, plan),
      dispatch: %{
        provider: inspect(Provider.configured()),
        model: plan.model,
        turns: summary.turns,
        outcome: outcome,
        injected_entries: injected_entries(plan, task, role),
        requested_entries: Map.get(summary, :requested_entries, []),
        started_at: started_at,
        finished_at: DateTime.utc_now()
      },
      usages: usages_to_record(summary, plan.model)
    ]

    requeue = Map.get(Scheduler.role_by_status(), to) == role

    case dispatch(task.id, to, [{:requeue, requeue} | dispatch_opts]) do
      {:ok, %Task{status: :blocked}} when leaked? ->
        Logger.warning("queue: task #{task.code} blocked: secret found in the work")
        emit_stop(task, summary.outcome, summary)

      # A criterion whose command cannot run is a defect of the PLAN, which only the planner can
      # fix: it goes through the single exit `exhausted/3` like any task that cannot go on, with
      # the gate's motive as the reason (first in its lineage: replanned, so the planner rewrites
      # the criterion; already replanned: `blocked`).
      {:ok, %Task{status: :blocked} = blocked} ->
        _ =
          exhausted(
            blocked,
            stop_reason(gate_reason, gate_report, plan_defect?),
            preserve_opts(task, opts)
          )

        emit_stop(task, summary.outcome, summary)

      {:ok, _} ->
        _ = if to == :done, do: after_done(main_task(task, opts), opts)
        emit_stop(task, summary.outcome, summary)

      {:error, reason} ->
        # The target transition became illegal while the agent was in flight (the task was
        # blocked or cancelled) and the whole transaction rolled back, usages included.
        # Emitting the stop event anyway keeps the measured spend in telemetry.
        Logger.warning(
          "queue: end of task #{task.id} (#{role}) did not apply the transition to " <>
            "#{to}: #{inspect(reason)}; emitting stop with outcome :error to keep the spend"
        )

        emit_stop(task, :error, summary)
    end

    :ok
  end

  # What follows a verdict on the whole project (promotion, memory, audit, phases) reads the
  # project's real root, not the task's worktree.
  defp main_task(task, opts) do
    if Keyword.has_key?(opts, :main_root),
      do: Repo.preload(task, :project, force: true),
      else: task
  end

  # In `:worktree` mode the partial work of an exhausted task is kept on ITS branch, inside its
  # worktree (the root the dispatch ran in), never on the main tree.
  defp preserve_opts(task, opts) do
    sweep =
      Keyword.take(opts, [:isolation, :worktree_base, :gate_opts, :gate_attempts, :gate_sleep_ms])

    if Keyword.has_key?(opts, :main_root),
      do: [{:preserve_root, task.project.path} | sweep],
      else: sweep
  end

  # An exception inside a gate (the verifier or the reviewer) is the factory's failure, never a
  # rejection of the delivery: it does not move the task, record a cycle or spend an attempt (the
  # builder would be handed the factory's stack as a defect). It is a counted wall, in the mold of
  # `retry_environment/4`: up to `@exception_walls` in a row the job runs again; the next blocks
  # the task, straight, without the planner. The builder keeps the old recovery: its exception
  # hands the work to `in_testing`.
  @exception_walls 2

  defp recover_from_exception(task, role, exception, stacktrace) when role != :builder do
    report = Exception.format(:error, exception, stacktrace)
    Logger.error("queue: task #{task.id} (#{role}) raised inside its gate: " <> report)

    key = exception_key(task.id, role)
    streak = :persistent_term.get(key, 0) + 1
    summary = %{turns: 0, spent_usd: 0.0}

    if streak <= @exception_walls do
      :persistent_term.put(key, streak)
      emit_stop(task, {:wall, :error}, summary)
      {:wall, wait_seconds(:exception)}
    else
      forget_exception_walls(task.id, role)
      motive = "the #{role} raised: " <> exception_motive(exception, stacktrace)
      result = block(task, motive)
      sweep_worktrees(task, [])
      emit_stop(task, :error, summary)
      result
    end
  end

  defp recover_from_exception(task, role, exception, stacktrace) do
    report = Exception.format(:error, exception, stacktrace)

    Logger.error(
      "queue: task #{task.id} (#{role}) raised before completing the dispatch: " <> report
    )

    opts = [role: Atom.to_string(role), outcome: "error", report: report]

    case dispatch(task.id, :in_testing, opts) do
      {:ok, %Task{status: :blocked} = blocked} ->
        _ = exhausted(blocked, exhaustion_reason())
        :ok

      {:ok, _} ->
        :ok

      {:error, reason} ->
        Logger.warning(
          "queue: task #{task.id} (#{role}) did not leave its state after an exception: " <>
            inspect(reason)
        )
    end

    emit_stop(task, :error, %{turns: 0, spent_usd: 0.0})
    :reraise
  end

  # The message and the first three lines of the stack: the full stack stays in the log.
  defp exception_motive(exception, stacktrace) do
    frames =
      stacktrace
      |> Enum.take(3)
      |> Enum.map_join(
        "
",
        &("  " <> Exception.format_stacktrace_entry(&1))
      )

    Exception.message(exception) <> "
" <> frames
  end

  defp forget_exception_walls(task_id, role) do
    _ = :persistent_term.erase(exception_key(task_id, role))
    :ok
  end

  defp exception_key(task_id, role), do: {Factory.Queue.Worker, :exception_walls, task_id, role}

  # Everything that follows a completion. The phase security audit is enqueued last and may
  # never undo or delay the completion: a failure to enqueue only warns.
  defp after_done(task, opts) do
    promote_dependents(task)
    feed_memory(task)
    release_refs(task, opts)

    try do
      case Audit.maybe_enqueue(task) do
        {:ok, _new_jobs} -> :ok
        :disabled -> :ok
      end

      _ = Phases.maybe_enqueue(task)
      :ok
    rescue
      exception ->
        Logger.warning(
          "queue: task #{task.id} completed, but enqueuing the phase audit or the roadmap " <>
            "failed: " <> Exception.message(exception)
        )
    end

    sweep_worktrees(task, opts)
  end

  # A completed task leaves no ref (R-W2b): its integrated range and the mark of a refusal the main
  # kept go away. `:shared` (no `:main_root`) never wrote them.
  defp release_refs(task, opts) do
    case Keyword.fetch(opts, :main_root) do
      {:ok, main_root} -> Integration.release(main_root, task.code)
      :error -> :ok
    end
  end

  # Every worktree whose task stopped goes away (`Workspace.sweep/2`; a no-op in `:shared`). It
  # reads the project from the database: the task in hand may carry its worktree as `project.path`.
  # Never raises.
  defp sweep_worktrees(task, opts) do
    project = Repo.preload(task, :project, force: true).project

    # `busy: :defer`: the sweep holding the gate may have read this task before it stopped, and
    # after the last task no round comes to sweep again.
    sweep_opts =
      opts
      |> Keyword.take([:isolation, :worktree_base, :gate_opts, :gate_attempts, :gate_sleep_ms])
      |> Keyword.put(:busy, :defer)

    _ = Workspace.sweep(project, sweep_opts)
    :ok
  rescue
    exception ->
      Logger.warning(
        "queue: worktree sweep after task #{task.id} failed: #{Exception.message(exception)}"
      )
  end

  # A finished task is new history (its notes, verification and review): ingest the project's
  # management files so the NEXT dispatch can retrieve it. Incremental by chunk hash, so files
  # that did not change cost nothing. `Feed.run/1` never raises or stops the completion.
  defp feed_memory(task) do
    Context.forget(task.id)
    _ = Feed.run(task.project)
    :ok
  end

  # Called only when the task completes. Promotion failures only warn: the completion is
  # already applied and must not be undone.
  defp promote_dependents(task) do
    case task.project_id |> load_project_tasks() |> Scheduler.promote() do
      {:ok, %{promote: promotable}} ->
        Enum.each(promotable, &promote_to_ready(task, &1))

      {:error, reason} ->
        Logger.warning(
          "queue: task #{task.id} completed, but promoting its dependents failed: " <>
            inspect(reason)
        )
    end
  end

  defp load_project_tasks(project_id) do
    Repo.all(
      from(t in Task, where: t.project_id == ^project_id, preload: [:areas, :dependencies])
    )
  end

  defp promote_to_ready(completed, dependent) do
    case Transition.apply(dependent, :ready) do
      {:ok, _} ->
        :ok

      {:error, reason} ->
        Logger.warning(
          "queue: task #{completed.id} completed, but promoting #{dependent.code} " <>
            "to ready failed: " <> inspect(reason)
        )
    end
  end

  defp emit_stop(task, outcome, summary) do
    Events.dispatch_stop(%{
      task_id: task.id,
      outcome: outcome,
      turns: summary.turns,
      spent_usd: summary.spent_usd
    })
  end

  # A wall only when the outcome IS `:error` and the reason is a quota hit, an unavailable
  # sandbox or unreadable provider output: the turn stopped before producing any work.
  defp classify_outcome(%{outcome: :error, error_reason: reason}, task_id, role),
    do: classify_wall(reason, task_id, role)

  # Any other outcome is normal judgement and breaks the unreadable-output streak.
  defp classify_outcome(_summary, task_id, role) do
    forget_walls(task_id, role)
    :judge
  end

  # Quota and sandbox: a legitimate wait with no cap, but they reset the unreadable streak.
  defp classify_wall({:quota, _reopens_at}, task_id, role) do
    forget_walls(task_id, role)
    :wall
  end

  defp classify_wall(:sandbox_unavailable, task_id, role) do
    forget_walls(task_id, role)
    :wall
  end

  defp classify_wall(:unreadable_output, task_id, role) do
    if count_wall(task_id, role) < @unreadable_output_wall_limit do
      :wall
    else
      forget_walls(task_id, role)
      :judge
    end
  end

  # An error that IS the work's (`:timeout`, `:outside_confinement`, turn cap).
  defp classify_wall(_other, task_id, role) do
    forget_walls(task_id, role)
    :judge
  end

  # The streak of consecutive unreadable-output walls, keyed by the same pair as the job's
  # `unique`. Increments and returns the new total.
  defp count_wall(task_id, role) do
    key = walls_key(task_id, role)
    total = :persistent_term.get(key, 0) + 1
    :persistent_term.put(key, total)
    total
  end

  defp forget_walls(task_id, role) do
    _ = :persistent_term.erase(walls_key(task_id, role))
    :ok
  end

  defp walls_key(task_id, role), do: {Factory.Queue.Worker, :unreadable_output_walls, task_id, role}

  # The verifier's command came back inconclusive because of the MACHINE (FAB-405.5): the same
  # job runs again — no transition, no cycle, no attempt — up to `@environment_retries` times in
  # a row for the same `{task_id, role}`; the next one blocks the task with a motive, straight,
  # without the planner (replanning does not fix an environment). Any other outcome resets the
  # streak (`finish/5`). The stop event still goes out, in the shape of a wall, so the autopilot
  # keeps counting the turn.
  @environment_retries 2

  defp retry_environment(task, role, summary, motive) do
    key = environment_key(task.id, role)
    streak = :persistent_term.get(key, 0) + 1

    if streak <= @environment_retries do
      :persistent_term.put(key, streak)

      Logger.warning(
        "queue: task #{task.id} (#{role}) proved nothing because of the environment " <>
          "(#{streak}/#{@environment_retries}); the job runs again without judgement"
      )

      emit_stop(task, {:wall, :environment}, summary)
      {:wall, wait_seconds(:environment)}
    else
      forget_environment_walls(task.id, role)
      _ = block(task, motive)
      sweep_worktrees(task, [])
      emit_stop(task, summary.outcome, summary)
      :ok
    end
  end

  # A reviewer that closed its session with no verdict at all (no report, no conformance line, or
  # a turn cap / error) reviewed nothing, and "nothing found" is not approval. The same job
  # runs again — no transition, no attempt of the builder — up to `@reviewer_retries` times in a
  # row for the same `{task_id, role}`; the next one blocks the task with a motive. A review
  # that DID declare a verdict resets the streak (`finish_settled/6`). The streak has its own
  # key: `classify_outcome/3` erases the unreadable-output one on every normal outcome.
  @reviewer_retries 2

  defp retry_reviewer(task, role, summary, motive) do
    key = reviewer_key(task.id, role)
    streak = :persistent_term.get(key, 0) + 1

    if streak <= @reviewer_retries do
      :persistent_term.put(key, streak)

      Logger.warning(
        "queue: task #{task.id} (#{role}) produced no review " <>
          "(#{streak}/#{@reviewer_retries}); the job runs again without judgement"
      )

      emit_stop(task, {:wall, :no_report}, summary)
      {:wall, wait_seconds(:no_report)}
    else
      forget_reviewer_walls(task.id, role)
      _ = block(task, motive)
      sweep_worktrees(task, [])
      emit_stop(task, summary.outcome, summary)
      :ok
    end
  end

  defp forget_reviewer_walls(task_id, role) do
    _ = :persistent_term.erase(reviewer_key(task_id, role))
    :ok
  end

  defp reviewer_key(task_id, role), do: {Factory.Queue.Worker, :reviewer_walls, task_id, role}

  defp forget_environment_walls(task_id, role) do
    _ = :persistent_term.erase(environment_key(task_id, role))
    :ok
  end

  defp environment_key(task_id, role), do: {Factory.Queue.Worker, :environment_walls, task_id, role}

  # No transition, no judgement, no cycle: only the stop event, so the turn's spend is not
  # lost, and `{:wall, seconds}` for `perform/1` to snooze.
  defp hold(task, role, summary) do
    Logger.warning(
      "queue: task #{task.id} (#{role}) hit a wall (#{inspect(summary.error_reason)}); " <>
        "returned to the queue without judgement"
    )

    emit_stop(task, {:wall, summary.error_reason}, summary)
    {:wall, wait_seconds(summary.error_reason)}
  end

  @default_wait_after_wall_seconds 300
  @min_wait_after_wall_seconds 30
  @wait_after_unreadable_output_seconds 60

  # With a reopen time (quota), honour it with a floor; without one, use the default.
  defp wait_seconds({:quota, %DateTime{} = reopens_at}) do
    reopens_at
    |> DateTime.diff(DateTime.utc_now(), :second)
    |> max(@min_wait_after_wall_seconds)
  end

  defp wait_seconds(:unreadable_output), do: @wait_after_unreadable_output_seconds
  defp wait_seconds(:environment), do: @wait_after_unreadable_output_seconds
  defp wait_seconds(:exception), do: @wait_after_unreadable_output_seconds
  defp wait_seconds(:no_report), do: @wait_after_unreadable_output_seconds
  defp wait_seconds(_other), do: @default_wait_after_wall_seconds

  defp judge(:builder, _task, _summary), do: {:in_testing, :end_turn, nil}

  # The software track judges the mechanical pass alone. The generic track also merges the proof
  # levels the checker reported, and keeps the gate report (its `Proof levels:` line is the only
  # written proof of which level closed each criterion).
  #
  # Two things the gate cannot read from the labels alone (FAB-404.4). A `blocker` the verifier
  # reported, with no criterion failed, is a defect of the PLAN: it goes to the planner. And a
  # session that RAN but closed with no report, or by turn cap / error, gave no verdict: what
  # would otherwise approve (or fail by a label it never had the chance to give) runs again
  # without a cycle (`retry_reviewer/4`), and the third time blocks.
  defp judge(:verifier, task, summary) do
    results = Map.fetch!(summary, :mechanical)
    reports = Map.get(summary, :reports, [])

    verdict =
      case Tracks.for_domain(task.project.domain) do
        :software -> Verifier.judge(results, reports)
        :generic -> Verifier.judge_generic(results, reports, task_text(task))
      end

    blocker = Verifier.declared_blocker(reports)
    undecided? = verdict.approved or verdict.reason == :missing_label

    cond do
      blocker != nil and undecided? ->
        {:blocked, :criterion_unprovable, Verifier.unprovable_motive(blocker), :plan_defect}

      undecided? and session_without_verdict?(summary, results, reports) ->
        {:retry_reviewer, "the verifier produced no report"}

      true ->
        verifier_outcome(verdict, task)
    end
  end

  # Findings and the conformance line come from the structured reports and the agent's FINAL
  # message only: a draft retracted two turns earlier, or a finding quoted from a previous
  # cycle, is narration and never a finding. A review with no verdict declared anywhere, or one
  # that ended by turn cap / error and would approve, approves nothing (`retry_reviewer/4`).
  defp judge(:reviewer, task, summary) do
    reports = ReportResult.format_reports(Map.get(summary, :reports, []))
    final = final_message(summary)
    conformance = Reviewer.parse_conformance(reports <> "\n" <> final)

    findings = Enum.uniq(Reviewer.parse_findings(final) ++ Reviewer.parse_findings(reports))
    verdict = Reviewer.judge(conformance, findings)

    declared? = Reviewer.conformance_declared?(reports) or Reviewer.conformance_declared?(final)
    complete? = declared? and summary.outcome == :end_turn

    if verdict.approved and not complete? do
      {:retry_reviewer, "the reviewer produced no report"}
    else
      judged_review(task, verdict)
    end
  end

  # The session ran, was needed (some criterion has no command: that is all it is for) and left
  # without a report, or stopped by turn cap / error. A verification the machine decided alone
  # (`no_session`) owes no verdict; neither does one whose criteria all carry a command.
  defp session_without_verdict?(summary, results, reports) do
    not Map.get(summary, :no_session, false) and Enum.any?(results, &is_nil(&1.command)) and
      (summary.outcome != :end_turn or reports == [])
  end

  # Approval only closes a task whose work is committed: HEAD holds it, or there was nothing
  # left to commit. Work still loose in the areas goes back to the builder.
  defp judged_review(task, verdict) do
    case if(verdict.approved, do: uncommitted_areas(task), else: []) do
      [] ->
        {if_approved(verdict.approved, :done, task), verdict.reason, warnings_text(verdict)}

      loose ->
        {if_approved(false, :done, task), :uncommitted_work,
         "Not done: the work is not committed (changes in the task's areas): " <>
           Enum.join(loose, ", ")}
    end
  end

  # Loose changes inside the task's areas. A repository that cannot be read does not block: it
  # is the infrastructure, not the work (the same rule as the commit itself).
  defp uncommitted_areas(task) do
    case Git.uncommitted(task.project.path, Enum.map(task.areas, & &1.path)) do
      {:ok, loose} -> loose
      _ -> []
    end
  end

  # `:criterion_unrunnable` stops the task at once (reworking cannot fix a criterion; the worker
  # then asks `exhausted/3` what to do), with the motive as the cycle report.
  defp verifier_outcome(%{reason: :criterion_unrunnable} = verdict, _task) do
    {:blocked, :criterion_unrunnable, Verifier.unrunnable_motive(verdict.results), :plan_defect}
  end

  # A command that proved nothing is not always the delivery's fault (FAB-405.5). Who has to act
  # decides the road: the builder (it spends an attempt), the machine (the same verifier job
  # runs again, spending nothing) or the plan (the single exit `exhausted/3`).
  defp verifier_outcome(%{reason: :no_proof, results: results} = verdict, task) do
    class = no_proof_class(results)

    cond do
      Criteria.failed?(results) or FailureClass.counts_cycle?(class) ->
        {if_approved(false, :in_progress, task), :no_proof, verdict.report}

      FailureClass.fixer(class) == :machine ->
        {:retry_environment, Verifier.no_proof_motive(results, class)}

      Verifier.only_suite_broken?(results) ->
        suite_outcome(verdict, task)

      true ->
        {:blocked, :no_proof, Verifier.no_proof_motive(results, class), :plan_defect}
    end
  end

  # No rubric for a judged criterion is a defect of the plan: no rework can write it.
  defp verifier_outcome(%{reason: :missing_rubric} = verdict, _task) do
    {:blocked, :missing_rubric, Verifier.missing_rubric_motive(verdict.results), :plan_defect}
  end

  # The label is the checker's to give; the builder cannot fix its absence. Kept with the
  # builder for now (the checker's side is tightened elsewhere), but the report says whose it is.
  defp verifier_outcome(%{reason: :missing_label} = verdict, task) do
    note =
      "\n\nNote: a criterion has no proof level because the checker did not report one — " <>
        "this is not a defect of the delivery."

    {if_approved(false, :in_progress, task), :missing_label, verdict.report <> note}
  end

  defp verifier_outcome(verdict, task) do
    {if_approved(verdict.approved, :in_review, task), verdict.reason, verdict.report}
  end

  # Only the project's suite proved nothing (R-N1, FAB-405.5): the task whose areas cover a file
  # that defines it (`Suite.defining_files/1`) answers for it, never the plan.
  #
  #   * this task -> its builder, spending an attempt (the delivery broke the suite);
  #   * another OPEN task -> this one waits, unjudged (no cycle, no attempt), and is judged again
  #     when that task settles; then a suite still broken falls in the next case;
  #   * nobody open -> blocked with the motive, WITHOUT the planner: replanning an innocent task
  #     does not fix the suite, a corrective task does.
  defp suite_outcome(%{results: results} = verdict, task) do
    files = Suite.defining_files(task.project.path)

    case suite_owner(task, files) do
      :self ->
        {if_approved(false, :in_progress, task), :suite_broken,
         verdict.report <> "\n\n" <> Verifier.suite_owner_note(results, files)}

      {:other, owner} ->
        {:suite_owner, {:wait, owner}}

      :nobody ->
        {:suite_owner, {:block, Verifier.suite_orphan_motive(results, files)}}
    end
  end

  @settled_statuses [:done, :blocked, :cancelled]

  defp suite_owner(task, files) do
    if owns_any?(task.areas, files) do
      :self
    else
      case open_suite_owner(task, files) do
        nil -> :nobody
        owner -> {:other, owner}
      end
    end
  end

  defp owns_any?(areas, files),
    do: Enum.any?(areas, fn area -> Enum.any?(files, &AreaPath.covers?(area.path, &1)) end)

  # An owner that waits (directly or through others) on the judged task would never settle
  # before it: it is not open, so the wait always has an end.
  defp open_suite_owner(task, files) do
    tasks = load_project_tasks(task.project_id)
    edges = Map.new(tasks, &{&1.id, Enum.map(&1.dependencies, fn dep -> dep.depends_on_id end)})

    Enum.find(tasks, fn other ->
      other.id != task.id and other.status not in @settled_statuses and
        owns_any?(other.areas, files) and not waits_on?(edges, [other.id], task.id, [])
    end)
  end

  defp waits_on?(_edges, [], _target, _seen), do: false

  defp waits_on?(edges, [id | rest], target, seen) do
    if id in seen do
      waits_on?(edges, rest, target, seen)
    else
      next = Map.get(edges, id, [])
      target in next or waits_on?(edges, next ++ rest, target, [id | seen])
    end
  end

  # The verifier session would be paid on every pass of the wait and its verdict could not
  # change the road: on the software track a pass whose only problem is a suite owned by
  # another open task skips it.
  defp waits_for_suite_owner?(task, results) do
    Tracks.for_domain(task.project.domain) == :software and Criteria.refused(results) == [] and
      not Criteria.failed?(results) and Verifier.only_suite_broken?(results) and
      match?({:other, _owner}, suite_owner(task, Suite.defining_files(task.project.path)))
  end

  # The two roads of `suite_outcome/2` that settle nothing through the gate: the wait for another
  # open owner (a wall: no transition, no cycle, no attempt) and the block when nobody owns it.
  defp suite_road(task, role, summary, {:wait, owner}) do
    Logger.warning(
      "queue: task #{task.id} (#{role}): the project's suite proved nothing and its command " <>
        "belongs to #{owner.code} (#{owner.status}); the job waits for it without judgement"
    )

    emit_stop(task, {:wall, :suite_owner}, summary)
    {:wall, wait_seconds(:suite_owner)}
  end

  defp suite_road(task, role, summary, {:block, motive}) do
    forget_environment_walls(task.id, role)
    _ = block(task, motive)
    sweep_worktrees(task, [])
    emit_stop(task, summary.outcome, summary)
    :ok
  end

  # What the inconclusive criteria say as a whole: one broken tool is enough to make it the
  # criterion's problem; otherwise the machine got in the way.
  defp no_proof_class(results) do
    if Criteria.broken_criteria(results) != [], do: :broken_tool, else: :environment
  end

  # A `low` finding does not reject (`Reviewer.judge/2`): it rides in the cycle report as a
  # warning, so it stays visible without costing a cycle.
  defp warnings_text(%{approved: true, warnings: [_ | _] = warnings}) do
    "Warnings (low severity, not a rejection):
" <>
      Enum.map_join(warnings, "
", &("- " <> Reviewer.format(&1)))
  end

  defp warnings_text(_verdict), do: nil

  defp task_text(task), do: (task.goal || "") <> "\n\n" <> (task.context || "")

  defp if_approved(true, target, _task), do: target

  # Attempts exhausted: block instead of going back to `in_progress`; `maybe_enqueue/3` enqueues
  # nothing because `blocked` has no role.
  defp if_approved(false, _target, task) do
    if task.attempts >= Ladder.max_attempts(), do: :blocked, else: :in_progress
  end

  defp budget_motive(task) do
    "spent US$ #{money(History.task_spent(task.id))}, above the redispatch cap " <>
      money(History.redispatch_cap(task))
  end

  defp money(nil), do: "?"
  defp money(number), do: :erlang.float_to_binary(number / 1, decimals: 2)

  # The gate's own report is the motive when the stop is a defect of the plan: the verdict says
  # so explicitly (`:plan_defect`), never by searching its text.
  defp stop_reason(_gate_reason, gate_report, true), do: gate_report
  defp stop_reason(_gate_reason, _gate_report, false), do: exhaustion_reason()

  defp exhaustion_reason, do: "exhausted the #{Ladder.max_attempts()} cycles"

  @doc """
  THE decision for a task that cannot go on — the one place where "what now?" is answered,
  whatever stopped it (cycles exhausted, spend above the redispatch cap).

    * no `replanned_from` -> the planner splits it (`Factory.Planner.replan/3`): the original is
      cancelled and 2 to 4 substitutes are born, in one transaction. Returns
      `{:replanned, substitutes}`;
    * already the result of a replan (self-correction happens once per lineage), or the
      planner's answer was refused (invalid JSON, wrong size, provider error) -> `blocked`
      with the motive recorded in a `ladder` cycle, nothing else written. Returns
      `{:blocked, motive}`.

  `reason` says why the task stopped; the planner receives it with the cycle reports.
  Option `:planner` carries the options of `Factory.Planner.replan/3`.
  """
  @spec exhausted(Task.t(), String.t(), keyword()) ::
          {:replanned, [Task.t()]} | {:blocked, String.t()}
  def exhausted(%Task{} = task, reason, opts \\ []) do
    result = do_exhausted(task, reason, opts)
    sweep_worktrees(task, opts)
    result
  end

  defp do_exhausted(task, reason, opts) do
    if task.replanned_from_id in [nil, ""] do
      announce_replan(task, :requested)
      _ = preserve_partial_work(task, Keyword.get(opts, :preserve_root), opts)
      before = History.task_spent(task.id)
      result = replan(task, reason, Keyword.get(opts, :planner, []))
      # The substitutes with nothing to wait for are `ready` BEFORE the autopilot is told the
      # planner is done: that event lifts its brake, and it must find them dispatchable.
      promote_substitutes(result, task)
      announce_replan(task, :done)
      # The planner run is a dispatch like any other: its spend reaches the autopilot cap.
      Events.dispatch_stop(%{
        task_id: task.id,
        outcome: :replanned,
        turns: 1,
        spent_usd: max(History.task_spent(task.id) - before, 0.0)
      })

      case result do
        {:ok, %{tasks: substitutes}} ->
          Logger.warning("queue: task #{task.code} replanned into #{length(substitutes)} tasks")
          {:replanned, substitutes}

        {:error, error} ->
          block(task, "#{reason}; replanning refused: #{inspect(error)}")
      end
    else
      block(task, "#{reason}; it is already the result of a replan: once per lineage")
    end
  end

  # The original's uncommitted work inside its areas would stay in the tree after the cancel and
  # make the substitutes' commits fail with `changes_outside_areas`: it is committed first
  # (same code as the crash recovery). Never raises.
  #
  # In `:worktree` the work lives on the task's own branch, inside its worktree: with no
  # `preserve_root` (a path that never entered the worktree) nothing is committed in the main tree
  # — `Workspace.sweep/2` keeps it there once the task stops.
  defp preserve_partial_work(task, nil, opts) do
    if Workspace.isolation(opts) == :worktree, do: nil, else: commit_partial_work(task, nil)
  end

  defp preserve_partial_work(task, root, _opts), do: commit_partial_work(task, root)

  defp commit_partial_work(task, root) do
    task = Repo.preload(task, [:areas, :project])

    Recovery.preserve_work(
      task,
      root || task.project.path,
      "#{task.code}: partial work kept before the replan"
    )
  rescue
    exception ->
      Logger.warning(
        "queue: partial work of #{task.code} not kept: #{Exception.message(exception)}"
      )

      nil
  end

  defp promote_substitutes({:ok, _written}, task), do: promote_dependents(task)
  defp promote_substitutes({:error, _reason}, _task), do: :ok

  # The autopilot listens: while a task is being split it must not keep launching rounds.
  defp announce_replan(task, phase) do
    Events.task_replan(%{task_id: task.id, project_id: task.project_id, phase: phase})
  end

  # Never raises: a crash in the planner must end as a block with a motive, not as a task
  # left half-way.
  defp replan(task, reason, planner_opts) do
    result = Planner.replan(task, reason, planner_opts)
    _ = if match?({:ok, _}, result), do: Phases.maybe_enqueue_reassess(task.project_id)
    result
  rescue
    exception -> {:error, {:crashed, Exception.message(exception)}}
  end

  defp block(task, motive) do
    attrs = [role: "ladder", outcome: "blocked", report: motive]

    case task.status do
      :blocked ->
        Repo.insert(
          Cycle.changeset(%Cycle{}, %{
            task_id: task.id,
            number: max(task.attempts, 1),
            role: "ladder",
            outcome: "blocked",
            # The one cycle written outside `Transition`: the motive carries text from outside.
            report: Output.storable(motive)
          }),
          on_conflict: :nothing
        )

      _other ->
        Transition.apply(task, :blocked, attrs)
    end

    Logger.warning("queue: task #{task.code} blocked: #{motive}")
    {:blocked, motive}
  end

  # What the engine observed, merged with what the agent reported via `report_result`, then the
  # gate report and the commit report when there are any.
  defp cycle_report(role, summary, gate_report, commit_report, plan) do
    system =
      if Map.get(summary, :no_session, false) do
        "Role #{role}: decided by the mechanical pass, no model session."
      else
        "Role #{role}: loop ended with #{summary.outcome} after #{summary.turns} turn(s); " <>
          "estimated spend US$ #{summary.spent_usd}. Model: #{plan.model}." <>
          if(plan.note, do: " " <> plan.note, else: "")
      end

    base =
      case ReportResult.format_reports(Map.get(summary, :reports, [])) do
        "" -> system
        agent_report -> system <> "\n\n---\n\n" <> agent_report
      end

    # Findings the reviewer wrote only in its message must survive into the cycle row: the next
    # rework diagnoses from it.
    from_text =
      if role == :reviewer do
        summary
        |> final_message()
        |> Reviewer.parse_findings()
        |> Enum.map(&Reviewer.format/1)
        |> Enum.reject(&String.contains?(base, &1))
        |> Enum.join("
")
      end

    [base, gate_report, commit_report, from_text]
    |> Enum.reject(&(&1 in [nil, ""]))
    |> Enum.join("\n\n---\n\n")
  end

  # The task's `areas` PLUS its markdown file: the file the builder ALWAYS touches. Without it
  # `Git.commit/3` would refuse the whole commit as "changes outside the areas".
  # The areas of the project's OTHER tasks still in flight (builder, verifier or reviewer): their
  # uncommitted work shares this tree. `Factory.Publishing.Git.commit/4` tolerates it.
  defp sibling_areas(task) do
    Repo.all(
      from(a in Factory.Tasks.Area,
        join: t in Task,
        on: t.id == a.task_id,
        where:
          t.project_id == ^task.project_id and t.id != ^task.id and
            t.status in [:in_progress, :in_testing, :in_review],
        select: a.path
      )
    )
  end

  # In `:worktree` mode the tree holds only the task's own work: nothing is tolerated.
  defp tolerated(task, opts) do
    if Keyword.has_key?(opts, :main_root), do: [], else: sibling_areas(task)
  end

  defp commit_paths(task) do
    Enum.map(task.areas, & &1.path) ++ task_markdown(task) ++ security_reports(task)
  end

  # The phase audit (`Factory.Security.Audit`) writes `_management/security/phase-*.md` and
  # commits nothing: left untracked, it refused EVERY later builder commit as "outside the
  # areas" (Q10b, p1b). The next task's commit carries it, like the task's own markdown.
  defp security_reports(task) do
    task.project.path
    |> Path.join("_management/security/phase-*.md")
    |> String.replace("\\", "/")
    |> Path.wildcard()
    |> Enum.map(&("_management/security/" <> Path.basename(&1)))
  end

  # The relative path of `_management/tasks/<code>-*.md`, found by glob since the slug is not in
  # the database. Empty when the file does not exist. Backslashes are normalised BEFORE the glob:
  # a Windows project path with them makes `Path.wildcard/1` match nothing.
  defp task_markdown(task) do
    task.project.path
    |> Path.join("_management/tasks/#{task.code}-*.md")
    |> String.replace("\\", "/")
    |> Path.wildcard()
    |> Enum.map(&("_management/tasks/" <> Path.basename(&1)))
  end

  # Commits the task's areas. Returns the text to append to the cycle report, or `nil` when
  # there is nothing to say. Failures only warn: it is the commit infrastructure that was
  # unavailable, not the task's work that failed. The `rescue` covers `Command.run/4` raising
  # when the working directory does not exist.
  defp commit_areas(task, opts) do
    case git_commit(task, opts) do
      {:ok, _output} ->
        commit_text(task)

      {:error, {:changes_outside_areas, outside}} ->
        Logger.warning(
          "queue: task #{task.id} has changes outside its `areas`; commit refused: " <>
            inspect(outside)
        )

        {:refused,
         "commit refused: changes outside the task's areas: " <> Enum.join(outside, ", ")}

      {:error, {:secrets, findings}} ->
        {:secrets, secrets_text(task, findings)}

      {:error, {:git_failed, %{stdout: output}}} ->
        warn_commit_failure(task, output, opts)

      {:error, reason} ->
        Logger.warning(
          "queue: task #{task.id} - the areas commit could not be attempted: " <> inspect(reason)
        )

        nil
    end
  rescue
    error ->
      Logger.warning(
        "queue: task #{task.id} - the areas commit raised: " <>
          Exception.format(:error, error, __STACKTRACE__)
      )

      nil
  end

  defp git_commit(task, opts) do
    Git.commit(task.project.path, commit_paths(task), Git.message(task.code, task.title),
      tolerate: tolerated(task, opts)
    )
  end

  defp commit_for(:builder, task, opts) do
    case commit_areas(task, opts) do
      {:secrets, text} -> {text, :leaked}
      {:refused, text} -> {text, :refused}
      text -> {text, :ok}
    end
  end

  defp commit_for(_role, _task, _opts), do: {nil, :ok}

  # Where and which kind — never the value, which must not reach the database or the logs.
  defp secrets_text(task, findings) do
    where = Enum.map_join(findings, ", ", &"#{&1.file}:#{&1.line} (#{&1.pattern})")
    Logger.warning("queue: task #{task.id} - commit refused, secret found: #{where}")
    "Commit refused: secret found in the work (remove it and rerun): " <> where
  end

  defp commit_text(task) do
    case Git.hash(task.project.path) do
      {:ok, hash} ->
        "Commit: `#{hash}`"

      {:error, reason} ->
        Logger.warning(
          "queue: task #{task.id} committed its areas, but could not read the hash: " <>
            inspect(reason)
        )

        nil
    end
  end

  # "nothing to commit" is not an error: the agent already committed, or changed nothing inside
  # the areas. Anything else only warns while the areas hold nothing loose (a repository git
  # cannot even read is the infrastructure), and always in `:worktree`, where the verifier commits
  # again what is loose on the task's branch (`verify_committed/2`). In `:shared` nobody does: a
  # commit git refused with the work still loose in the areas (an area matching no file makes
  # `git add` refuse everything) did not deliver it, so the task goes back to the builder like
  # any refused commit, never on to testing with the work loose in the tree its neighbours are
  # judged in (R-N1, item 7).
  defp warn_commit_failure(task, output, opts) do
    cond do
      String.contains?(output, "nothing to commit") ->
        nil

      Keyword.has_key?(opts, :main_root) or uncommitted_areas(task) == [] ->
        Logger.warning("queue: task #{task.id} - git failed to commit the areas: " <> output)
        nil

      true ->
        Logger.warning("queue: task #{task.id} - git refused the commit of its areas: " <> output)

        {:refused,
         "commit refused: git did not commit the work in the task's areas: " <>
           (output |> String.split(~r/\r?\n/, trim: true) |> Enum.join(" | "))}
    end
  end

  # What the agent CONCLUDED: the text of the message that ended its session. A session that
  # ended with no message (turn cap, error) has none, and then the last assistant text on the
  # way is the best there is. Never the narration of every turn.
  defp final_message(%{final_text: text}) when is_binary(text), do: text

  defp final_message(summary) do
    summary.messages
    |> Enum.filter(&(&1.role == :assistant))
    |> Enum.map(&message_text/1)
    |> Enum.reject(&(&1 == ""))
    |> List.last("")
  end

  defp message_text(%{content: blocks}) do
    blocks
    |> List.wrap()
    |> Enum.filter(&(&1[:type] == :text))
    |> Enum.map_join("\n", &(&1[:text] || ""))
  end

  defp usages_to_record(summary, model) do
    summary.usages
    |> Enum.with_index(1)
    |> Enum.map(fn {reported, turn} ->
      # `dispatch_id: 0` is a placeholder; `Transition` replaces it with the real id. An
      # unpriced model still yields its row (tokens kept, `cost_known: false`).
      {:ok, record} = CostUsage.to_record(model, reported, dispatch_id: 0, turn: turn)
      record
    end)
  end
end
