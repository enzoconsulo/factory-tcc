defmodule Factory.Recovery do
  @moduledoc """
  Cleans up what a previous session left half-done when the node died mid-execution. Two
  sources of truth, crossed per task: **the database** (who was in a transient state) and
  **the git tree** (what was written and never committed).

  A task in `in_progress`, `in_testing` or `in_review` always has an agent working on it
  (builder, verifier or reviewer). Such a task WITHOUT a live entry in
  `Factory.Agents.Supervisor` is an orphan: its agent died with the node.

    * `in_progress` stays as it is: `Factory.Tasks.Scheduler.role_by_status/0` already maps
      it to `:builder`, the same role as `ready`, so it is dispatchable again without any
      write. The reason is still reported.
    * `in_testing` and `in_review` go back to `in_progress` through the same edges a failed
      verification or review uses, with outcome `"recovery"`. A gate that died left an
      unknown verdict, never a favourable one, so treating it as a failure is the conservative
      reading. It spends an attempt, like a real failure.

  Uncommitted changes inside an orphan task's `areas` are real work: they are committed with
  `Factory.Publishing.Git.commit/3`, scoped to those areas, with a message marking the
  recovery — never silently discarded.

  `reconcile/1` always returns a report and logs each finding, even when there is nothing to
  do; a cleanup that only speaks when it finds something cannot be told apart from a broken one.
  """

  import Ecto.Query, only: [from: 2]

  require Logger

  alias Factory.Agents.Supervisor, as: AgentSupervisor
  alias Factory.Publishing.Git
  alias Factory.Repo
  alias Factory.Tasks.Task
  alias Factory.Tasks.Transition
  alias Factory.Tools.Command

  @transient_states [:in_progress, :in_testing, :in_review]

  # The only backward edges `Factory.Tasks.StateMachine` knows.
  @previous_state %{in_testing: :in_progress, in_review: :in_progress}
  @orphan_role %{in_testing: "verifier", in_review: "reviewer"}

  @typedoc "What happened to an orphan task: where it was, where it went, and why."
  @type finding :: %{
          task_id: term(),
          code: String.t(),
          status_found: atom(),
          status_after: atom(),
          reason: String.t(),
          commit: String.t() | nil
        }

  @typedoc "The report of one cleanup pass — always returned, even when empty."
  @type report :: %{orphans: [finding()], nothing_to_do?: boolean()}

  @doc """
  For each task in a transient state without a live process: moves it back to its previous
  state (when there is one) and commits, in a marked commit, any uncommitted change inside its
  `areas`. Returns the report.

  ## Options

    * `:alive` — the `task_id`s with a live agent now (list or `MapSet`). Defaults to
      `Factory.Agents.Supervisor.list/0`.
    * `:root` — forces the git root for ALL tasks, ignoring `project.path` (tests).
    * `:tasks` — the candidate tasks, with `:areas` and `:project` preloaded. Defaults to every
      task in a transient state (tests pass it to stay independent of other suites' data).
  """
  @spec reconcile(keyword()) :: report()
  def reconcile(opts \\ []) do
    alive = opts |> Keyword.get_lazy(:alive, &alive_tasks/0) |> MapSet.new()
    forced_root = Keyword.get(opts, :root)

    tasks =
      Keyword.get_lazy(opts, :tasks, fn -> load_transient(@transient_states) end)

    orphans =
      tasks
      |> Enum.filter(&(&1.status in @transient_states))
      |> Enum.reject(&MapSet.member?(alive, &1.id))
      |> Enum.map(&reconcile_one(&1, forced_root))

    log_report(%{orphans: orphans, nothing_to_do?: orphans == []})
  end

  defp alive_tasks do
    AgentSupervisor.list() |> Enum.map(& &1.task_id)
  end

  defp load_transient(states) do
    Repo.all(from t in Task, where: t.status in ^states, preload: [:areas, :project])
  end

  defp reconcile_one(task, forced_root) do
    {status_after, reason} = restore_state(task)
    root = forced_root || task.project.path
    commit = recover_work(task, root)

    %{
      task_id: task.id,
      code: task.code,
      status_found: task.status,
      status_after: status_after,
      reason: reason,
      commit: commit
    }
  end

  defp restore_state(%Task{status: :in_progress} = task) do
    reason =
      "no live dispatch in the Registry; in_progress is already dispatchable as :builder " <>
        "(Factory.Tasks.Scheduler), no state transition needed"

    {task.status, reason}
  end

  defp restore_state(task) do
    previous = Map.fetch!(@previous_state, task.status)
    role = Map.fetch!(@orphan_role, task.status)
    reason = "no live dispatch in the Registry; moved back from #{task.status} to #{previous}"

    case Transition.apply(task, previous,
           role: role,
           outcome: "recovery",
           report: reason
         ) do
      {:ok, _moved} -> {previous, reason}
      {:error, error} -> {task.status, "#{reason} — failed: #{inspect(error)}"}
    end
  end

  defp recover_work(task, root),
    do: preserve_work(task, root, "#{task.code}: recovery after crash — partial work preserved")

  @doc """
  Commits whatever is uncommitted inside the task's `areas` (needs `:areas` preloaded) with
  `message`. Returns the commit hash, or `nil` when there was nothing to commit or the commit
  was refused. Used on an orphan (above) and before a replan cancels a task, so that its work
  does not stay in the tree and block the substitutes' commits.
  """
  @spec preserve_work(Task.t(), Path.t(), String.t()) :: String.t() | nil
  def preserve_work(%Task{areas: areas}, _root, _message) when areas in [nil, []], do: nil

  def preserve_work(task, root, message) do
    paths = Enum.map(task.areas, & &1.path)

    with {:ok, %{code: 0, stdout: output}} <- areas_status(root, paths),
         true <- String.trim(output) != "" do
      commit_recovery(task, root, paths, message)
    else
      _ -> nil
    end
  end

  defp areas_status(root, paths) do
    Command.run(
      root,
      "git",
      ["status", "--porcelain", "--untracked-files=all", "--"] ++ paths
    )
  end

  defp commit_recovery(task, root, paths, message) do
    case Git.commit(root, paths, message) do
      {:ok, _} ->
        case Git.hash(root) do
          {:ok, hash} -> hash
          _ -> nil
        end

      {:error, {:secrets, findings}} ->
        where = Enum.map_join(findings, ", ", &"#{&1.file}:#{&1.line} (#{&1.pattern})")

        Logger.warning(
          "recovery: #{task.code} had partial work but the commit was refused, " <>
            "secret found: #{where}"
        )

        nil

      {:error, reason} ->
        Logger.warning(
          "recovery: #{task.code} had partial work but the commit failed: " <>
            inspect(reason)
        )

        nil
    end
  end

  defp log_report(%{nothing_to_do?: true} = report) do
    Logger.info("recovery: nothing to reconcile — no orphan task found")
    report
  end

  defp log_report(report) do
    Enum.each(report.orphans, &log_finding/1)
    report
  end

  defp log_finding(finding) do
    commit = if finding.commit, do: " (commit #{finding.commit})", else: ""

    Logger.warning(
      "recovery: #{finding.code} #{finding.status_found} -> #{finding.status_after} " <>
        "— #{finding.reason}#{commit}"
    )
  end
end
