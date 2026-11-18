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
  alias Factory.Events
  alias Factory.Queue.ProjectGate
  alias Factory.Queue.Worker.Lots
  alias Factory.Queue.Worker.MechanicalPass
  alias Factory.Queue.Worker.Plan
  alias Factory.Queue.Worker.Session
  alias Factory.Queue.Worker.Settle
  alias Factory.Queue.Worker.Walls
  alias Factory.Queue.Workspace
  alias Factory.Repo
  alias Factory.Tasks.Scheduler
  alias Factory.Tasks.Task
  alias Factory.Tasks.Transition
  alias Factory.Tracks

  @roles [:builder, :verifier, :reviewer]

  @doc "The roles the queue knows — the same queues configured in `config :factory, Oban`."
  @spec roles() :: [atom()]
  def roles, do: @roles

  @doc "The concrete model id of `role` at `tier`: see `Factory.Queue.Worker.Plan.model_for/3`."
  @spec model_for(atom(), :base | :reinforced, Tracks.t()) :: String.t()
  defdelegate model_for(role, tier, track \\ :software), to: Plan

  @doc "The doctrine `task` receives for `role`: see `Factory.Queue.Worker.Session.doctrine_for/3`."
  @spec doctrine_for(Task.t(), atom(), keyword()) :: String.t()
  defdelegate doctrine_for(task, role, opts \\ []), to: Session

  @doc "THE decision for a task that cannot go on: see `Factory.Queue.Worker.Settle.exhausted/3`."
  @spec exhausted(Task.t(), String.t(), keyword()) ::
          {:replanned, [Task.t()]} | {:blocked, String.t()}
  defdelegate exhausted(task, reason, opts \\ []), to: Settle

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

  `opts[:run_runner]` is a double of `Factory.Tools.Command.run/4` for the `run` tool of the
  agent (the foundation proof, FAB-506.2); without it the tool runs the real command.
  """
  @spec execute(integer(), atom(), keyword()) :: :ok | {:wall, pos_integer()}
  def execute(task_id, role, opts \\ []) when role in @roles do
    task = load(task_id)

    # A verifier job whose task already left `in_testing` (a lot verified it along with another
    # task) has nothing to do: no transition, no event.
    if Lots.lot_mode?(role, opts) and task.status != :in_testing,
      do: :ok,
      else: execute_loaded(task, role, opts)
  end

  defp execute_loaded(task, role, opts) do
    task_id = task.id
    track = Tracks.for_domain(task.project.domain)
    Logger.info("queue: starting #{role} agent (#{track}) for task #{task_id}")

    case Plan.plan(task, role, opts) do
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
  defp after_round_stop(task, :max_dispatches), do: {:wall, Plan.round_frees_in(task)}
  defp after_round_stop(_task, _reason), do: :ok

  defp in_workspace(task, role, plan, opts) do
    with_workspace(task, role, opts, fn work, work_opts ->
      _ = ensure_in_progress(task, role)

      if Lots.lot_mode?(role, work_opts) and Keyword.has_key?(work_opts, :main_root),
        do: Lots.verify_in_lots(task, work, plan, work_opts),
        else: run_and_judge(work, role, plan, work_opts, &plan_in(&1, task, work, work_opts))
    end)
  end

  # In `:worktree` the plan carries no message (FAB-503.9): it is built HERE, once, from the
  # task's own tree (what the task already created there). `:shared` keeps the plan as it is,
  # byte for byte; a plan without a message is built here whatever the tree, so no reader ever
  # gets an empty one. It runs INSIDE the protected section of `run_and_judge/5`.
  # `opts[:message_for]` replaces the builder of the message (a seam for tests; the plan's own is
  # used otherwise).
  @doc false
  def plan_in(plan, task, work, opts) do
    if work.project.path == task.project.path and is_binary(plan.message) do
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

        case Walls.integration_wall(
               task,
               role,
               seconds,
               "the workspace could not be prepared by git"
             ) do
          {:halt, motive} -> Walls.halt_integration(task, motive)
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

  @doc false
  def gate_opts(opts) do
    case Keyword.get(opts, :gate) do
      name when is_atom(name) and name not in [nil, true, false] -> [server: name]
      _ -> []
    end
  end

  @doc false
  def run_and_judge(task, role, plan, opts, rewrite) do
    task_id = task.id

    Events.dispatch_start(%{task_id: task_id, role: role, model: plan.model})

    started_at = DateTime.utc_now()

    try do
      plan = rewrite.(plan)

      # The verifier's mechanical pass runs HERE, once, inside the same `try` as the agent: an
      # exception in it takes the same recovery path. `nil` for the other roles.
      case MechanicalPass.mechanical_pass(task, role, opts) do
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
          Walls.halt_integration(task, motive)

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
        case Walls.recover_from_exception(task, role, exception, __STACKTRACE__) do
          :reraise -> reraise exception, __STACKTRACE__
          outcome -> outcome
        end
    end
  end

  defp dispatch_and_judge(task, role, plan, mechanical, opts, started_at) do
    case Session.run_or_skip(task, role, plan, mechanical, opts) do
      {:finished, summary} ->
        case Walls.classify_outcome(summary, task.id, role) do
          :wall ->
            Walls.hold(task, role, summary)

          {:retry_environment, motive} ->
            Walls.retry_environment(task, role, summary, motive)

          :judge ->
            Settle.finish(task, role, summary, Session.plan_for(plan, summary), started_at, opts)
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
end
