defmodule Factory.Queue.Worker.Judge do
  @moduledoc """
  The judgement of a finished dispatch, by role: where the task goes next, why, and the gate's
  report. The builder is not judged; the verifier is judged from the mechanical pass (and, on
  the generic track, the proof levels); the reviewer from conformance and findings. It also
  decides who owns a failing suite and what stops a task whose attempts ran out.

  Part of `Factory.Queue.Worker`, which holds the job and the orchestration; the functions here
  are called by it and by its other parts, never from outside the queue.
  """

  require Logger

  alias Factory.Autopilot.History
  alias Factory.Criteria
  alias Factory.Criteria.FailureClass
  alias Factory.Criteria.Suite
  alias Factory.Gates.Reviewer
  alias Factory.Gates.Verifier
  alias Factory.Publishing.Git
  alias Factory.Queue.Worker.Plan
  alias Factory.Queue.Worker.Session
  alias Factory.Queue.Worker.Settle
  alias Factory.Queue.Worker.Walls
  alias Factory.Rework.Ladder
  alias Factory.Tasks.AreaPath
  alias Factory.Tools.ReportResult
  alias Factory.Tracks

  @doc false
  def judge(:builder, _task, summary), do: {:in_testing, :end_turn, summary[:closed_report]}

  # The software track judges the mechanical pass alone. The generic track also merges the proof
  # levels the checker reported, and keeps the gate report (its `Proof levels:` line is the only
  # written proof of which level closed each criterion).
  #
  # Two things the gate cannot read from the labels alone (FAB-404.4). A `blocker` the verifier
  # reported, with no criterion failed, is a defect of the PLAN: it goes to the planner. And a
  # session that RAN but closed with no report, or by turn cap / error, gave no verdict: what
  # would otherwise approve (or fail by a label it never had the chance to give) runs again
  # without a cycle (`retry_reviewer/4`), and the third time blocks.
  def judge(:verifier, task, summary) do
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
  def judge(:reviewer, task, summary) do
    reports = ReportResult.format_reports(Map.get(summary, :reports, []))
    final = Session.final_message(summary)
    conformance = Reviewer.parse_conformance(reports <> "\n" <> final)

    findings = Enum.uniq(Reviewer.parse_findings(final) ++ Reviewer.parse_findings(reports))
    verdict = Reviewer.judge(conformance, findings)

    declared? = Reviewer.conformance_declared?(reports) or Reviewer.conformance_declared?(final)
    complete? = declared? and summary.outcome == :end_turn

    if verdict.approved and not complete? do
      {:retry_reviewer, "the reviewer produced no report"}
    else
      judged_review(task, verdict, summary[:closed_report])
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
  defp judged_review(task, verdict, closed_report) do
    case if(verdict.approved, do: uncommitted_areas(task), else: []) do
      [] ->
        {if_approved(verdict.approved, :done, task), verdict.reason,
         warnings_text(verdict) || closed_report}

      loose ->
        {if_approved(false, :done, task), :uncommitted_work,
         "Not done: the work is not committed (changes in the task's areas): " <>
           Enum.join(loose, ", ")}
    end
  end

  # Loose changes inside the task's areas. A repository that cannot be read does not block: it
  # is the infrastructure, not the work (the same rule as the commit itself).
  @doc false
  def uncommitted_areas(task) do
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
    tasks = Settle.load_project_tasks(task.project_id)
    edges = dependency_edges(tasks)

    Enum.find(tasks, fn other ->
      other.id != task.id and other.status not in @settled_statuses and
        owns_any?(other.areas, files) and not waits_on?(edges, [other.id], task.id, [])
    end)
  end

  # The project's dependency graph, `task id => ids it depends on`, for `waits_on?/4`; the tasks
  # come from `Settle.load_project_tasks/1` (dependencies preloaded).
  @doc false
  def dependency_edges(tasks),
    do: Map.new(tasks, &{&1.id, Enum.map(&1.dependencies, fn dep -> dep.depends_on_id end)})

  # Does any task of `ids` wait, directly or through others, on `target`?
  @doc false
  def waits_on?(_edges, [], _target, _seen), do: false

  def waits_on?(edges, [id | rest], target, seen) do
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
  @doc false
  def waits_for_suite_owner?(task, results) do
    Tracks.for_domain(task.project.domain) == :software and Criteria.refused(results) == [] and
      not Criteria.failed?(results) and Verifier.only_suite_broken?(results) and
      match?({:other, _owner}, suite_owner(task, Suite.defining_files(task.project.path)))
  end

  # The two roads of `suite_outcome/2` that settle nothing through the gate: the wait for another
  # open owner (a wall: no transition, no cycle, no attempt) and the block when nobody owns it.
  @doc false
  def suite_road(task, role, summary, {:wait, owner}) do
    Logger.warning(
      "queue: task #{task.id} (#{role}): the project's suite proved nothing and its command " <>
        "belongs to #{owner.code} (#{owner.status}); the job waits for it without judgement"
    )

    Walls.emit_stop(task, {:wall, :suite_owner}, summary)
    {:wall, Walls.wait_seconds(:suite_owner)}
  end

  def suite_road(task, role, summary, {:block, motive}) do
    Walls.forget_environment_walls(task.id, role)
    _ = Settle.block(task, motive)
    Settle.sweep_worktrees(task, [])
    Walls.emit_stop(task, summary.outcome, summary)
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

  @doc false
  def if_approved(true, target, _task), do: target

  # Attempts exhausted: block instead of going back to `in_progress`; `maybe_enqueue/3` enqueues
  # nothing because `blocked` has no role.
  #
  # A refused cycle whose builder declared a `blocker` takes the same exit at once (FAB-405.5):
  # the builder said no change inside its areas meets the criteria, so another cycle would only
  # repeat the warning. A blocker goes to the planner, who owns criteria and scope, through
  # `exhausted/3`, once per lineage and without the ladder or a model step; one of the
  # `:environment` with the motive `environment: <text>` (R-Z28; `Settle`,
  # `Plan.declared_blocker/1`). One of `:scope` that names its files may still be answered by
  # `Settle` with an area grant (FAB-405.9).
  # The blocker that counts is the one of the last builder cycle ALREADY recorded.
  def if_approved(false, _target, task) do
    if task.attempts >= Ladder.max_attempts() or Plan.declared_blocker(task) != nil,
      do: :blocked,
      else: :in_progress
  end

  @doc false
  def budget_motive(task) do
    "spent US$ #{money(History.task_spent(task.id))}, above the redispatch cap " <>
      money(History.redispatch_cap(task))
  end

  defp money(nil), do: "?"
  defp money(number), do: :erlang.float_to_binary(number / 1, decimals: 2)

  # The gate's own report is the motive when the stop is a defect of the plan: the verdict says
  # so explicitly (`:plan_defect`), never by searching its text. Otherwise a blocker the builder
  # declared is the motive, whole, followed by what the gate refused; with neither, the cycles
  # ran out.
  @doc false
  def stop_reason(_gate_reason, gate_report, true, _blocker), do: gate_report
  def stop_reason(_gate_reason, _gate_report, false, nil), do: exhaustion_reason()

  def stop_reason(gate_reason, _gate_report, false, blocker),
    do: "#{builder_blocker_prefix()}#{blocker}; the gate refused the cycle (#{gate_reason})"

  @doc false
  def builder_blocker_prefix, do: "the builder declared a blocker: "

  @doc false
  def exhaustion_reason, do: "exhausted the #{Ladder.max_attempts()} cycles"
end
