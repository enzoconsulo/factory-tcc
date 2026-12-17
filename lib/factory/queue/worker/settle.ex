defmodule Factory.Queue.Worker.Settle do
  @moduledoc """
  Closing a verdict: the gate's git step, the transition with its cycle, dispatch and usages,
  what follows a completion (promotion of dependents, memory, audit, worktree sweep), and the
  decision for a task that cannot go on (replanning or blocking).

  Part of `Factory.Queue.Worker`, which holds the job and the orchestration; the functions here
  are called by it and by its other parts, never from outside the queue — except `replan_now/3`,
  the human's replan (`Factory.Tasks.Reopen`), which takes the same road as the machine's.
  """

  import Ecto.Query, only: [from: 2]

  require Logger

  alias Ecto.Multi
  alias Factory.Autopilot.History
  alias Factory.Conception.Phases
  alias Factory.Events
  alias Factory.Memory.Context
  alias Factory.Memory.Feed
  alias Factory.Planner
  alias Factory.Provider
  alias Factory.Queue.Integration
  alias Factory.Queue.Worker
  alias Factory.Queue.Worker.Commit
  alias Factory.Queue.Worker.Judge
  alias Factory.Queue.Worker.Mainline
  alias Factory.Queue.Worker.Plan
  alias Factory.Queue.Worker.Session
  alias Factory.Queue.Worker.Walls
  alias Factory.Queue.Workspace
  alias Factory.Recovery
  alias Factory.Repo
  alias Factory.Rework.Ladder
  alias Factory.Security.Audit
  alias Factory.Tasks.Area
  alias Factory.Tasks.AreaPath
  alias Factory.Tasks.Cycle
  alias Factory.Tasks.Scheduler
  alias Factory.Tasks.Task
  alias Factory.Tasks.Transition
  alias Factory.Tools.Confinement
  alias Factory.Tools.Output

  @doc false
  def finish(task, role, summary, plan, started_at, opts) do
    case Judge.judge(role, task, summary) do
      {:retry_environment, motive} ->
        Walls.retry_environment(task, role, summary, motive)

      {:retry_reviewer, motive} ->
        Walls.retry_reviewer(task, role, summary, motive)

      {:suite_owner, road} ->
        Judge.suite_road(task, role, summary, road)

      {to, gate_reason, gate_report} ->
        case gate_git(task, role, to, Keyword.put(opts, :mechanical, summary[:mechanical])) do
          {:ok, note} ->
            report = join_reports(join_reports(gate_report, opts[:commit_retry_note]), note)
            verdict = {to, gate_reason, report, false}
            finish_settled(task, role, summary, plan, started_at, verdict, opts)

          {:wall, seconds} ->
            Walls.emit_stop(task, {:wall, :integration}, summary)
            {:wall, seconds}

          {:halt, motive} ->
            Walls.halt_integration(task, motive)
            Walls.emit_stop(task, summary.outcome, summary)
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
    if Keyword.has_key?(opts, :main_root), do: Mainline.revert(task, opts), else: {:ok, nil}
  end

  defp gate_git(task, role, to, opts), do: integrate_if_approved(task, role, to, opts)

  defp integrate_if_approved(task, :verifier, :in_review, opts) do
    cond do
      Keyword.has_key?(opts, :pre_integrated) -> {:ok, Keyword.fetch!(opts, :pre_integrated)}
      Keyword.has_key?(opts, :main_root) -> Mainline.integrate(task, opts)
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
    Walls.forget_environment_walls(task.id, role)
    Walls.forget_reviewer_walls(task.id, role)
    Walls.forget_integration_walls(task.id, role)
    result = settle(task, role, summary, plan, started_at, verdict, opts)
    Walls.forget_exception_walls(task.id, role)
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
    {commit_report, commit_status} = Commit.commit_for(role, task, opts)
    leaked? = commit_status == :leaked

    # A secret in the work BLOCKS the task (never the testing queue): a human must remove it,
    # and a replan would only re-split work that is not too big. A refused commit (changes
    # outside the areas) is a rejection of the builder: the work is not delivered, so the task
    # takes the same ladder as any rework (counts an attempt, blocks once exhausted).
    {to, gate_reason} =
      case commit_status do
        :leaked -> {:blocked, :secrets_found}
        :refused -> {Judge.if_approved(false, :in_testing, task), :commit_refused}
        :ok -> {to, gate_reason}
      end

    outcome = to_string(gate_reason)

    # Read BEFORE the transition records this dispatch's cycle: it is the blocker `if_approved/3`
    # saw when it chose `:blocked` (for a refused commit, the one of the previous builder cycle).
    builder_blocker = blocker_behind(to, commit_status, task)

    # A blocker of scope that names the files it needs is answered with an area grant, once per
    # task, instead of the replan (FAB-405.9): the task goes back to its builder as a rework.
    {to, grant} = answer_with_grant(to, builder_blocker, plan_defect?, task)

    dispatch_opts = [
      role: Atom.to_string(role),
      outcome: outcome,
      report: Commit.cycle_report(role, summary, gate_report, commit_report, plan),
      dispatch: %{
        provider: inspect(Provider.configured()),
        model: plan.model,
        # The provider's model turns; a summary built by hand has only `turns`.
        turns: Map.get(summary, :model_turns, summary.turns),
        outcome: outcome,
        injected_entries: Session.injected_entries(plan, task, role),
        requested_entries: Map.get(summary, :requested_entries, []),
        started_at: started_at,
        finished_at: DateTime.utc_now()
      },
      usages: Commit.usages_to_record(summary, plan.model)
    ]

    requeue = Map.get(Scheduler.role_by_status(), to) == role

    case dispatch(task.id, to, [{:requeue, requeue} | dispatch_opts], grant) do
      {:ok, %Task{status: :blocked}} when leaked? ->
        Logger.warning("queue: task #{task.code} blocked: secret found in the work")
        Walls.emit_stop(task, summary.outcome, summary)

      # A criterion whose command cannot run is a defect of the PLAN, which only the planner can
      # fix: it goes through the single exit `exhausted/3` like any task that cannot go on, with
      # the gate's motive as the reason (first in its lineage: replanned, so the planner rewrites
      # the criterion; already replanned: `blocked`). A blocker of the ENVIRONMENT the builder
      # declared takes the same exit with the motive `environment: <text>`, no ladder, no model
      # step (FAB-405.5, R-Z28): the planner once, then a human fixes the machine and reopens it.
      {:ok, %Task{status: :blocked} = blocked} ->
        _ = stop(blocked, {gate_reason, gate_report, plan_defect?}, builder_blocker, task, opts)
        Walls.emit_stop(task, summary.outcome, summary)

      {:ok, _} ->
        _ = if to == :done, do: after_done(main_task(task, opts), opts)
        Walls.emit_stop(task, summary.outcome, summary)

      {:error, reason} ->
        # The target transition became illegal while the agent was in flight (the task was
        # blocked or cancelled) and the whole transaction rolled back, usages included.
        # Emitting the stop event anyway keeps the measured spend in telemetry.
        Logger.warning(
          "queue: end of task #{task.id} (#{role}) did not apply the transition to " <>
            "#{to}: #{inspect(reason)}; emitting stop with outcome :error to keep the spend"
        )

        Walls.emit_stop(task, :error, summary)
    end

    :ok
  end

  # The blocker the builder declared, when the task is stopping for anything but a secret: it is
  # the reason `exhausted/3` gives the planner; one of the environment as `environment: <text>`
  # (FAB-405.5). With the builder confined to the approved commands, "environment" is nearly
  # always a plan asking what no approved command does: the planner's, once per lineage (R-Z28).
  defp blocker_behind(:blocked, commit_status, task) when commit_status != :leaked,
    do: Plan.declared_blocker(task)

  defp blocker_behind(_to, _commit_status, _task), do: nil

  defp stop(blocked, {_reason, _report, false}, {:environment, text, _files}, task, opts),
    do: exhausted(blocked, environment_motive(text), preserve_opts(task, opts))

  defp stop(blocked, {gate_reason, gate_report, plan_defect?}, blocker, task, opts) do
    reason = Judge.stop_reason(gate_reason, gate_report, plan_defect?, Plan.blocker_text(blocker))
    exhausted(blocked, reason, preserve_opts(task, opts))
  end

  # The transition of the verdict, with the area grant's writes in the SAME transaction when there
  # is one: the granted areas and the `ladder` cycle `areas_granted` exist only if the task really
  # went back to its builder.
  defp dispatch(task_id, to, opts, nil), do: Worker.dispatch(task_id, to, opts)

  defp dispatch(task_id, to, opts, grant) do
    task_id
    |> Worker.build(to, opts)
    |> grant_steps(task_id, grant)
    |> Repo.transaction()
    |> Transition.announce()
    |> case do
      {:ok, %{task: task}} ->
        Logger.warning("queue: task #{task.code} #{Plan.grant_line(grant.files)}")
        {:ok, task}

      {:error, _step, reason, _done} ->
        {:error, reason}
    end
  end

  defp answer_with_grant(to, blocker, plan_defect?, task) do
    case area_grant(to, blocker, plan_defect?, task) do
      nil -> {to, nil}
      grant -> {:in_progress, grant}
    end
  end

  defp grant_steps(multi, task_id, %{files: files, text: text}) do
    multi
    |> Multi.run(:granted_areas, fn repo, _done -> insert_areas(repo, task_id, files) end)
    |> Multi.insert(:grant_cycle, fn %{current: current} ->
      Cycle.changeset(%Cycle{}, %{
        task_id: task_id,
        # The number of the cycle that just failed, as the verdict's own cycle.
        number: max(current.attempts, 1),
        role: "ladder",
        outcome: Plan.granted_outcome(),
        report: Output.storable(Plan.grant_line(files) <> "\n\n" <> text)
      })
    end)
  end

  defp insert_areas(repo, task_id, files) do
    Enum.reduce_while(files, {:ok, files}, fn path, ok ->
      case repo.insert(Area.changeset(%Area{}, %{task_id: task_id, path: path})) do
        {:ok, _area} -> {:cont, ok}
        {:error, changeset} -> {:halt, {:error, changeset}}
      end
    end)
  end

  @max_granted 5
  @management "_management"
  @closed_statuses [:done, :cancelled]

  # THE decision of the area grant (FAB-405.9), asked only of a task the verdict is stopping
  # because its builder declared a blocker of scope with a `files:` line. It grants when ALL hold:
  #
  #   a. 1 to `@max_granted` paths, relative, inside the project, outside `_management/` and
  #      `.git` (a path the task's areas already cover is dropped from the list first, R-Z12b);
  #   b. the task never had a grant (its `ladder` cycle `areas_granted` is the memory);
  #   c. the task still has an attempt on the ladder;
  #   d. no path is in the areas of another task of the project that is not `done`, `cancelled`
  #      or a dependent (direct or transitive) of this one.
  #
  # Otherwise `nil`, and the stop takes the road of before (`exhausted/3`). The grant is not a
  # replan, so "once per lineage" does not apply: a substitute may have one too.
  defp area_grant(:blocked, {:scope, text, [_ | _] = files}, false, task) do
    task = Repo.preload(task, :areas, force: true)
    root = project_root(task)
    own = Enum.map(task.areas, & &1.path)

    paths =
      files |> Enum.map(&grantable_path(&1, root, own)) |> Enum.uniq() |> List.delete(:owned)

    if paths != [] and length(paths) <= @max_granted and :refused not in paths and
         task.attempts < Ladder.max_attempts() and not granted_before?(task) and
         free_of_others?(task, paths),
       do: %{files: paths, text: text}
  end

  defp area_grant(_to, _blocker, _plan_defect?, _task), do: nil

  defp project_root(%Task{project: %{path: path}}) when is_binary(path), do: path
  defp project_root(_task), do: nil

  # The path as it joins the areas (forward slashes, no `.` segment), `:owned` when the task's
  # areas already cover it (it needs no grant), or `:refused`. A directory is refused: an area
  # covers everything below it, so `files: src` would grant a tree (a file not yet created is fine).
  defp grantable_path(path, root, own) do
    segments = path |> String.replace("\\", "/") |> String.split("/", trim: true)
    relative = segments |> Enum.reject(&(&1 == ".")) |> Enum.join("/")

    cond do
      refused?(path, segments, relative, root) -> :refused
      Enum.any?(own, &AreaPath.covers?(&1, relative)) -> :owned
      root != nil and not match?({:ok, _}, Confinement.resolve(root, relative)) -> :refused
      true -> relative
    end
  end

  # Empty, absolute, out of the project, under `.git` or `_management/`, or a directory.
  defp refused?(path, segments, relative, root) do
    relative == "" or Path.type(path) != :relative or
      Enum.any?(segments, &(&1 in ["..", ".git"])) or AreaPath.covers?(@management, relative) or
      String.ends_with?(path, ["/", "\\"]) or
      (root != nil and File.dir?(Path.join(root, relative)))
  end

  defp granted_before?(task) do
    Repo.exists?(
      from(c in Cycle,
        where:
          c.task_id == ^task.id and c.role == "ladder" and c.outcome == ^Plan.granted_outcome()
      )
    )
  end

  defp free_of_others?(task, paths) do
    tasks = load_project_tasks(task.project_id)
    edges = Judge.dependency_edges(tasks)

    tasks
    |> Enum.filter(fn other ->
      other.id != task.id and other.status not in @closed_statuses and
        not Judge.waits_on?(edges, [other.id], task.id, [])
    end)
    |> Enum.all?(fn other -> AreaPath.disjoint?(paths, Enum.map(other.areas, & &1.path)) end)
  end

  @doc "The motive of a task the environment stopped: `environment: <what the machine did>`."
  @spec environment_motive(String.t()) :: String.t()
  def environment_motive(text), do: "environment: " <> text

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
  @doc false
  def sweep_worktrees(task, opts) do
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

  @doc false
  def load_project_tasks(project_id) do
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
      case replan_now(task, reason, opts) do
        {:ok, substitutes} -> {:replanned, substitutes}
        {:error, error} -> block(task, "#{reason}; replanning refused: #{inspect(error)}")
      end
    else
      block(task, "#{reason}; it is already the result of a replan: once per lineage")
    end
  end

  @doc """
  The replan itself, with no question about the lineage: the partial work kept, the planner
  run (`Factory.Planner.replan/3`), the substitutes promoted, the autopilot told and the
  planner's spend sent out. `exhausted/3` calls it for the first of a lineage; a HUMAN asking
  for a replan from the screen (`Factory.Tasks.Reopen.replan/3`) calls it for any blocked task.
  Returns `{:ok, substitutes}` or `{:error, reason}` having written no task; never raises.
  """
  @spec replan_now(Task.t(), String.t(), keyword()) :: {:ok, [Task.t()]} | {:error, term()}
  def replan_now(%Task{} = task, reason, opts \\ []) do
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
        {:ok, substitutes}

      {:error, error} ->
        {:error, error}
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

  @doc false
  def block(task, motive) do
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
end
