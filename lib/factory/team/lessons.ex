defmodule Factory.Team.Lessons do
  @moduledoc """
  Specialist lessons - Plus FAB-707.8: incremental deltas, never a rewrite.

  ## The trigger is the task reaching `done`

  `Factory.Tasks.Transition` calls `propose/2` inside the SAME transaction that closes the
  task (see `maybe_lessons/2` there). This is the only automatic entry point; this module
  never reads the database on its own to decide that a task finished.

  ## One finding, one proposal

  Every rejected cycle (`verifier` or `reviewer`, `outcome` other than `"approved"`) of the
  task has its `report` read by `Factory.Gates.Reviewer.parse_findings/1` - the reviewer's
  own parser, reused. The `problem` of each finding (without the `file:line`, which is what
  makes it comparable across tasks) is the normalized `text` of the lesson. A rejection with
  no finding in the `[severity] file:line - problem` format (typical of the verifier, whose
  report is the proof ladder rather than a list of findings) produces no proposal - that is
  the absence of a signal, not a defect.

  ## Promotion: by repetition, or by human approval

  Two DIFFERENT tasks of the same identifier with the SAME `text` promote on their own, the
  moment the second proposal is written. With a single task, the lesson stays `proposed`
  until (a) a second task repeats the finding, or (b) `promote/1`, called by the "Promote"
  button on the board, decides not to wait.

  Promoting **never overwrites** the prompt: `Factory.Team.define/2` inserts a new version
  with the previous prompt plus a line in the `## Lessons` section (created if missing) - the
  earlier text is only ever appended to.
  """

  import Ecto.Query, only: [from: 2]

  alias Factory.Gates.Reviewer
  alias Factory.Projects.Specialist
  alias Factory.Repo
  alias Factory.Tasks.Cycle
  alias Factory.Tasks.Task
  alias Factory.Team
  alias Factory.Team.Lesson

  @gate_roles ["verifier", "reviewer"]

  @doc """
  Generates the proposals of ONE finished task. Called by `Factory.Tasks.Transition` inside
  the transition's transaction - `repo` is the same repo it uses, so the proposal is born (or
  not) in the SAME transaction that closes the task.

  Without a referenced specialist there is nobody to propose to: returns `:ok` without
  touching the database.
  """
  @spec propose(module(), Task.t()) :: :ok
  def propose(_repo, %Task{specialist_id: nil}), do: :ok

  def propose(repo, %Task{} = task) do
    case repo.get(Specialist, task.specialist_id) do
      nil ->
        :ok

      specialist ->
        repo
        |> findings_of(task.id)
        |> Enum.each(&propose_one(repo, task, specialist, &1))

        :ok
    end
  end

  @doc """
  Promotes ONE pending proposal manually - the board's "Promote" button, which does not wait
  for a second task to repeat the finding.
  """
  @spec promote(pos_integer()) :: {:ok, Specialist.t()} | {:error, term()}
  def promote(lesson_id) do
    case Repo.get(Lesson, lesson_id) do
      nil -> {:error, :lesson_not_found}
      %Lesson{state: :proposed} = lesson -> promote_text(Repo, lesson)
      %Lesson{state: other} -> {:error, {:not_pending, other}}
    end
  end

  @doc "Rejects ONE pending proposal. Never creates a version."
  @spec reject(pos_integer()) :: {:ok, Lesson.t()} | {:error, term()}
  def reject(lesson_id) do
    case Repo.get(Lesson, lesson_id) do
      nil -> {:error, :lesson_not_found}
      lesson -> lesson |> Lesson.changeset(%{state: :rejected}) |> Repo.update()
    end
  end

  @doc "The project's pending proposals, for the Team section to decide on."
  @spec pending(pos_integer()) :: [Lesson.t()]
  def pending(project_id) do
    Repo.all(
      from(l in Lesson,
        where: l.project_id == ^project_id and l.state == :proposed,
        order_by: [desc: l.id]
      )
    )
  end

  defp findings_of(repo, task_id) do
    repo.all(
      from(c in Cycle,
        where:
          c.task_id == ^task_id and c.role in @gate_roles and
            not is_nil(c.outcome) and c.outcome != "approved",
        select: c.report
      )
    )
    |> Enum.flat_map(&Reviewer.parse_findings/1)
    |> Enum.map(&String.trim(&1.problem))
    |> Enum.uniq()
  end

  defp propose_one(repo, task, specialist, text) do
    if already_proposed_by_task?(repo, task.id, text) do
      :ok
    else
      insert_proposal(repo, task, specialist, text)
      maybe_promote_by_repetition(repo, task.project_id, specialist.identifier, text)
    end
  end

  defp already_proposed_by_task?(repo, task_id, text) do
    repo.exists?(from(l in Lesson, where: l.task_id == ^task_id and l.text == ^text))
  end

  defp insert_proposal(repo, task, specialist, text) do
    %Lesson{}
    |> Lesson.changeset(%{
      project_id: task.project_id,
      task_id: task.id,
      identifier: specialist.identifier,
      text: text
    })
    |> repo.insert!()
  end

  # The SECOND different task with the SAME text promotes on its own - see the @moduledoc. A
  # lesson already `:promoted` does not promote again: the prompt already has the line.
  defp maybe_promote_by_repetition(repo, project_id, identifier, text) do
    rows = repo.all(same_lesson_query(project_id, identifier, text))
    distinct_tasks = rows |> Enum.map(& &1.task_id) |> Enum.uniq()
    already_promoted? = Enum.any?(rows, &(&1.state == :promoted))

    if length(distinct_tasks) >= 2 and not already_promoted? do
      case List.first(rows) do
        nil -> :ok
        lesson -> promote_text(repo, lesson)
      end
    else
      :ok
    end
  end

  defp same_lesson_query(project_id, identifier, text) do
    from(l in Lesson,
      where:
        l.project_id == ^project_id and l.identifier == ^identifier and
          l.text == ^text and l.state != :rejected
    )
  end

  defp promote_text(repo, %Lesson{} = lesson) do
    case Team.active(lesson.project_id, lesson.identifier) do
      nil ->
        {:error, :specialist_not_found}

      active ->
        attrs = %{
          identifier: active.identifier,
          name: active.name,
          prompt: append_lesson(active.prompt, lesson.text),
          origin: active.origin,
          base: active.base
        }

        case Team.define(lesson.project_id, attrs) do
          {:ok, new_version} ->
            mark_promoted(repo, lesson.project_id, lesson.identifier, lesson.text)
            {:ok, new_version}

          {:error, reason} ->
            {:error, reason}
        end
    end
  end

  defp mark_promoted(repo, project_id, identifier, text) do
    repo.update_all(same_lesson_query(project_id, identifier, text),
      set: [state: :promoted, updated_at: DateTime.utc_now()]
    )
  end

  defp append_lesson(prompt, text) do
    base = String.trim_trailing(prompt)

    if String.contains?(base, "## Lessons") do
      base <> "\n- #{text}"
    else
      base <> "\n\n## Lessons\n- #{text}"
    end
  end
end
