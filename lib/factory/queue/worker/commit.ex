defmodule Factory.Queue.Worker.Commit do
  @moduledoc """
  What a cycle leaves written: the cycle report, the commit of the task's `areas` plus its
  markdown file (with the secrets check and the areas of sibling tasks kept out), and the usage
  rows of the session.

  Part of `Factory.Queue.Worker`, which holds the job and the orchestration; the functions here
  are called by it and by its other parts, never from outside the queue.
  """

  import Ecto.Query, only: [from: 2]

  require Logger

  alias Factory.Cost.Usage, as: CostUsage
  alias Factory.Ecosystems
  alias Factory.Gates.Reviewer
  alias Factory.Management.CiFile
  alias Factory.Publishing.Git
  alias Factory.Queue.Worker.Judge
  alias Factory.Queue.Worker.Session
  alias Factory.Repo
  alias Factory.Tasks.Task
  alias Factory.Tools.ReportResult

  # What the engine observed, merged with what the agent reported via `report_result`, then the
  # gate report and the commit report when there are any.
  @doc false
  def cycle_report(role, summary, gate_report, commit_report, plan) do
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
        |> Session.final_message()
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

      {:error, {:refused, text}} ->
        Logger.warning("queue: task #{task.id} - " <> text)
        {:refused, text}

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

  @doc false
  def git_commit(task, opts) do
    with :ok <- deliverable(task) do
      Git.commit(task.project.path, commit_paths(task), Git.message(task.code, task.title),
        tolerate: tolerated(task, opts)
      )
    end
  end

  # What the builder changed in its areas and the factory will read later is checked BEFORE the
  # commit (FAB-407.16), here so the verifier's `retry_commit` gets it too: a `_management/ci.json`
  # that breaks the schema (written past the `write`/`edit` tools) and a manifest that declares
  # dependencies with no lockfile. Each is ONE `commit refused` line the rework reads
  # (`Factory.Rework.Rejection`). Only what THIS task changed is checked: a task that did not touch
  # the file cannot fix it. A git failure here says nothing; `Git.commit/4` reports it.
  defp deliverable(task) do
    root = task.project.path

    case Git.uncommitted(root, commit_paths(task)) do
      {:ok, changed} -> ci_file(root, changed)
      {:error, _reason} -> :ok
    end
  end

  defp ci_file(root, changed) do
    with true <- CiFile.path() in changed,
         {:error, message} <- CiFile.read(root) do
      {:error, {:refused, "commit refused: #{CiFile.path()} invalid: #{message}"}}
    else
      _valid_or_untouched -> lockfile(root, changed)
    end
  end

  defp lockfile(root, changed) do
    case Ecosystems.missing_lock(root, changed) do
      nil ->
        :ok

      {manifest, installer} ->
        {:error,
         {:refused,
          "commit refused: #{manifest} declares dependencies and there is no lockfile: " <>
            ~s(run "#{installer}" so the lockfile is part of this task)}}
    end
  end

  @doc false
  def commit_for(:builder, task, opts) do
    case commit_areas(task, opts) do
      {:secrets, text} -> {text, :leaked}
      {:refused, text} -> {text, :refused}
      text -> {text, :ok}
    end
  end

  def commit_for(_role, _task, _opts), do: {nil, :ok}

  # Where and which kind — never the value, which must not reach the database or the logs.
  defp secrets_text(task, findings) do
    where = Enum.map_join(findings, ", ", &"#{&1.file}:#{&1.line} (#{&1.pattern})")
    Logger.warning("queue: task #{task.id} - commit refused, secret found: #{where}")
    "Commit refused: secret found in the work (remove it and rerun): " <> where
  end

  defp commit_text(task) do
    case Git.hash(task.project.path) do
      {:ok, hash} ->
        "Commit: `#{hash}`" <> absent_line(task)

      {:error, reason} ->
        Logger.warning(
          "queue: task #{task.id} committed its areas, but could not read the hash: " <>
            inspect(reason)
        )

        nil
    end
  end

  # The commit carries the areas that changed (`Git.commit/4`); an area that holds no file is
  # named for the reviewer, who judges whether the task needed it (R-N7, FAB-407.7). Only the
  # areas: the task's markdown and the security reports are not the plan's. Git failing here
  # only warns, and the report keeps the hash alone.
  defp absent_line(task) do
    case Git.absent(task.project.path, Enum.map(task.areas, & &1.path)) do
      {:ok, []} ->
        ""

      {:ok, absent} ->
        "\nAreas with no file in the commit: " <> Enum.join(absent, ", ") <> "."

      {:error, reason} ->
        Logger.warning(
          "queue: task #{task.id} - the areas with no file could not be read: " <>
            inspect(reason)
        )

        ""
    end
  end

  # "nothing to commit" is not an error: the agent already committed, or changed nothing inside
  # the areas. Anything else only warns while the areas hold nothing loose (a repository git
  # cannot even read is the infrastructure), and always in `:worktree`, where the verifier commits
  # again what is loose on the task's branch (`verify_committed/2`). In `:shared` nobody does: a
  # commit git refused with the work still loose in the areas (a hook, or another failure of git)
  # did not deliver it, so the task goes back to the builder like any refused commit, never on to
  # testing with the work loose in the tree its neighbours are judged in (R-N1, item 7).
  defp warn_commit_failure(task, output, opts) do
    cond do
      String.contains?(output, "nothing to commit") ->
        nil

      Keyword.has_key?(opts, :main_root) or Judge.uncommitted_areas(task) == [] ->
        Logger.warning("queue: task #{task.id} - git failed to commit the areas: " <> output)
        nil

      true ->
        Logger.warning("queue: task #{task.id} - git refused the commit of its areas: " <> output)

        {:refused,
         "commit refused: git did not commit the work in the task's areas: " <>
           (output |> String.split(~r/\r?\n/, trim: true) |> Enum.join(" | "))}
    end
  end

  @doc false
  def usages_to_record(summary, model) do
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
