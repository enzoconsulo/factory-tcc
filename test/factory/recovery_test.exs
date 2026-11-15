defmodule Factory.RecoveryTest do
  @moduledoc """
  An orphan task (no live process) returns to its previous state with a recorded reason;
  uncommitted changes in an orphan's `areas` are recovered in a marked commit; and the cleanup
  always reports, even when there is nothing to do.

  Most tests pass `tasks:` explicitly: `Factory.BackupTest` deliberately writes a real task
  outside the sandbox, so the report must not depend on the test database being clean.
  """

  use Factory.DataCase, async: true

  alias Factory.Projects.Project
  alias Factory.Recovery
  alias Factory.Tasks.Area
  alias Factory.Tasks.Cycle
  alias Factory.Tasks.Task
  alias Factory.Tools.Command

  @moduletag :capture_log

  defp git_root do
    root = Path.join([File.cwd!(), "_build", "test", "tmp", "recovery-#{unique()}"])

    File.mkdir_p!(root)
    {:ok, _} = git(root, ["init"])
    {:ok, _} = git(root, ["config", "user.email", "factory@test.local"])
    {:ok, _} = git(root, ["config", "user.name", "Test Factory"])

    on_exit(fn -> File.rm_rf(root) end)
    root
  end

  defp git(root, args), do: Command.run(root, "git", args)

  defp unique, do: System.unique_integer([:positive])

  defp project!(attrs \\ %{}) do
    defaults = %{name: "project-#{unique()}", path: "C:/tmp/no-git-#{unique()}"}

    %Project{}
    |> Project.changeset(Map.merge(defaults, attrs))
    |> Repo.insert!()
  end

  defp task!(project, attrs) do
    defaults = %{
      project_id: project.id,
      code: "T-#{100 + unique()}",
      title: "a task"
    }

    %Task{}
    |> Task.changeset(Map.merge(defaults, attrs))
    |> Repo.insert!()
    |> Repo.preload([:areas, :project])
  end

  defp area!(task, path) do
    %Area{}
    |> Area.changeset(%{task_id: task.id, path: path})
    |> Repo.insert!()

    Repo.preload(task, :areas, force: true)
  end

  defp write(root, path, content) do
    absolute = Path.join(root, path)
    File.mkdir_p!(Path.dirname(absolute))
    File.write!(absolute, content)
  end

  defp log(root) do
    {:ok, %{stdout: output}} = git(root, ["log", "-1", "--pretty=%s"])
    String.trim(output)
  end

  defp count(schema, task_id) do
    Repo.aggregate(from(c in schema, where: c.task_id == ^task_id), :count)
  end

  describe "an orphan task returns to its previous state, with a reason" do
    test "in_testing without a live dispatch goes back to in_progress, spends an attempt and records the cycle" do
      project = project!()
      task = task!(project, %{status: :in_testing, attempts: 1})

      report = Recovery.reconcile(alive: [], tasks: [task])

      assert [finding] = report.orphans
      assert finding.task_id == task.id
      assert finding.status_found == :in_testing
      assert finding.status_after == :in_progress
      assert finding.reason =~ "in_progress"

      reloaded = Repo.get!(Task, task.id)
      assert reloaded.status == :in_progress
      assert reloaded.attempts == 2

      cycle = Repo.one!(from(c in Cycle, where: c.task_id == ^task.id))
      assert cycle.role == "verifier"
      assert cycle.outcome == "recovery"
    end

    test "in_review without a live dispatch goes back to in_progress, with the reviewer role" do
      project = project!()
      task = task!(project, %{status: :in_review, attempts: 1})

      report = Recovery.reconcile(alive: [], tasks: [task])

      assert [finding] = report.orphans
      assert finding.status_after == :in_progress
      assert Repo.get!(Task, task.id).status == :in_progress

      cycle = Repo.one!(from(c in Cycle, where: c.task_id == ^task.id))
      assert cycle.role == "reviewer"
    end

    test "in_progress without a live dispatch stays in_progress — already dispatchable, no transition" do
      project = project!()
      task = task!(project, %{status: :in_progress, attempts: 1})

      report = Recovery.reconcile(alive: [], tasks: [task])

      assert [finding] = report.orphans
      assert finding.status_found == :in_progress
      assert finding.status_after == :in_progress

      reloaded = Repo.get!(Task, task.id)
      assert reloaded.status == :in_progress
      assert reloaded.attempts == 1
      assert count(Cycle, task.id) == 0
    end

    test "a task with a live dispatch is not treated as an orphan" do
      project = project!()
      task = task!(project, %{status: :in_testing, attempts: 1})

      report = Recovery.reconcile(alive: [task.id], tasks: [task])

      assert report.orphans == []
      assert Repo.get!(Task, task.id).status == :in_testing
    end

    test "tasks outside the transient states never appear in the report" do
      project = project!()

      candidates =
        for status <- [:backlog, :ready, :done], do: task!(project, %{status: status})

      report = Recovery.reconcile(alive: [], tasks: candidates)

      assert report.orphans == []
      assert report.nothing_to_do? == true
    end

    test "the real Registry is the default source of :alive" do
      project = project!()
      task = task!(project, %{status: :in_testing, attempts: 1})

      {:ok, pid} =
        Factory.Agents.Supervisor.start_agent(task.id, :verifier, fn ->
          receive do
            :finish -> :ok
          end
        end)

      report = Recovery.reconcile(tasks: [task])

      refute Enum.any?(report.orphans, &(&1.task_id == task.id))
      assert Repo.get!(Task, task.id).status == :in_testing

      ref = Process.monitor(pid)
      send(pid, :finish)
      assert_receive {:DOWN, ^ref, _, _, _}, 5_000
    end
  end

  describe "uncommitted work in an orphan task's areas" do
    test "is recovered in a commit marked as recovery" do
      root = git_root()
      project = project!(%{path: root})
      task = task!(project, %{status: :in_progress, attempts: 1})
      task = area!(task, "lib/partial.ex")

      write(root, "lib/partial.ex", "defmodule Partial, do: :ok")

      report = Recovery.reconcile(alive: [], tasks: [task])

      assert [finding] = report.orphans
      assert finding.commit != nil
      assert log(root) =~ "recovery"
      assert log(root) =~ task.code

      assert {:ok, %{code: 0, stdout: status}} = git(root, ["status", "--porcelain"])
      assert String.trim(status) == ""
    end

    # R-N7 (FAB-407.7): an area never created used to make `git add` refuse the recovery commit.
    test "an area never created does not stop the recovery commit of the other" do
      root = git_root()
      project = project!(%{path: root})
      task = task!(project, %{status: :in_progress, attempts: 1})
      task = area!(task, "lib/partial.ex")
      task = area!(task, "e2e/never.spec.ts")

      write(root, "lib/partial.ex", "defmodule Partial, do: :ok")

      report = Recovery.reconcile(alive: [], tasks: [task])

      assert [finding] = report.orphans
      assert finding.commit != nil
      assert log(root) =~ "recovery"

      assert {:ok, %{code: 0, stdout: status}} =
               git(root, ["status", "--porcelain", "--untracked-files=all"])

      assert String.trim(status) == ""
    end

    test "nothing to recover when the areas are already clean" do
      root = git_root()
      project = project!(%{path: root})
      task = task!(project, %{status: :in_progress, attempts: 1})
      task = area!(task, "lib/partial.ex")

      write(root, "lib/partial.ex", "defmodule Partial, do: :ok")
      {:ok, _} = git(root, ["add", "--", "lib/partial.ex"])
      {:ok, _} = git(root, ["commit", "-m", "committed before the crash"])

      report = Recovery.reconcile(alive: [], tasks: [task])

      assert [finding] = report.orphans
      assert finding.commit == nil
      assert log(root) == "committed before the crash"
    end

    test "a task without declared areas does not try to commit anything" do
      root = git_root()
      project = project!(%{path: root})
      task = task!(project, %{status: :in_progress, attempts: 1})

      report = Recovery.reconcile(alive: [], tasks: [task])

      assert [finding] = report.orphans
      assert finding.commit == nil
    end
  end

  describe "the cleanup always reports" do
    test "no orphan task still yields an explicit nothing-to-do report" do
      assert %{orphans: [], nothing_to_do?: true} = Recovery.reconcile(alive: [], tasks: [])
    end

    test "with orphans, nothing_to_do? is false and each one appears in the report" do
      project = project!()
      task = task!(project, %{status: :in_testing, attempts: 1})

      report = Recovery.reconcile(alive: [], tasks: [task])

      assert report.nothing_to_do? == false
      assert report.orphans != []
    end
  end
end
