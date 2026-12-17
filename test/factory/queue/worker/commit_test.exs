defmodule Factory.Queue.Worker.CommitTest do
  @moduledoc """
  The commit a cycle leaves (`Factory.Queue.Worker.Commit`): the task's areas and its markdown
  file, what is refused, what is tolerated and what never enters it.
  """

  # async: false: the sandboxed connection is shared with the processes the dispatch starts
  # (and, in `Factory.Queue.WorkerTest`, with a REAL Oban), which is global to the Repo.
  use Factory.QueueWorkerCase, async: false

  alias Factory.Provider.Fake
  alias Factory.Publishing.Git
  alias Factory.Queue.Worker
  alias Factory.Quota
  alias Factory.Tasks.Cycle
  alias Factory.Tasks.Task, as: TaskSchema
  alias Mix.Tasks.Factory.Plan, as: PlanTask

  describe "execute/2 — the glue between the queue and the real agent" do
    # Swaps the configured provider for the local double and points `test_controller` at this
    # process. Restores everything afterwards so global env does not leak.
    setup do
      provider_before = Application.get_env(:factory, :provider)
      Application.put_env(:factory, :provider, TestProvider)
      Application.put_env(:factory, :test_controller, self())

      on_exit(fn ->
        # The quota-wall modes mark the GLOBAL `Factory.Quota` as hit and pause the Oban
        # queues; rearm so the wall does not leak into later test files. No-op when not hit.
        if Process.whereis(Factory.Quota), do: :ok = Quota.rearm(Factory.Quota)

        case provider_before do
          nil -> Application.delete_env(:factory, :provider)
          module -> Application.put_env(:factory, :provider, module)
        end

        Application.delete_env(:factory, :test_controller)
        Application.delete_env(:factory, :test_mode)
        Application.delete_env(:factory, :test_needle)
        Application.delete_env(:factory, :hang_after_needle)
        Application.delete_env(:factory, :test_reopens_at)
      end)

      :ok
    end

    test "the builder's end of turn commits the task's areas before in_testing, and the hash enters the report" do
      root = git_root!()
      write(root, "lib/a.ex", "code written by the builder")

      project = project_at!(root)
      task = task!(project, %{status: :ready, code: "T-200", title: "fix module a"})
      area!(task, "lib/a.ex")

      Application.put_env(:factory, :test_mode, :respond)

      assert :ok = Worker.execute(task.id, :builder)

      assert Repo.get!(TaskSchema, task.id).status == :in_testing
      assert last_commit_subject(root) == "T-200: fix module a"

      assert {:ok, %{code: 0, stdout: status}} = git(root, ["status", "--porcelain"])
      assert String.trim(status) == ""

      assert {:ok, hash} = Git.hash(root)
      assert [cycle] = Repo.all(from(c in Cycle, where: c.task_id == ^task.id))
      assert cycle.report =~ "Commit: `#{hash}`"
    end

    test "the task's markdown file, touched along with the areas, goes into the commit instead of refusing it" do
      root = git_root!()
      write(root, "lib/a.ex", "code written by the builder")
      # The builder normally touches its OWN task file, which is not in `areas`.
      write(root, "_management/tasks/T-300-fix-module-a.md", "# T-300\n\nNotes.\n")

      project = project_at!(root)
      task = task!(project, %{status: :ready, code: "T-300", title: "fix module a"})
      area!(task, "lib/a.ex")

      Application.put_env(:factory, :test_mode, :respond)

      assert :ok = Worker.execute(task.id, :builder)

      assert Repo.get!(TaskSchema, task.id).status == :in_testing
      assert last_commit_subject(root) == "T-300: fix module a"

      # Both files were committed: nothing is left outside the commit.
      assert {:ok, %{code: 0, stdout: status}} = git(root, ["status", "--porcelain"])
      assert String.trim(status) == ""

      assert {:ok, hash} = Git.hash(root)
      assert [cycle] = Repo.all(from(c in Cycle, where: c.task_id == ^task.id))
      assert cycle.report =~ "Commit: `#{hash}`"
    end

    test "with no change in the areas (the agent already committed), it goes on with no error and no new commit" do
      root = git_root!()
      write(root, "lib/a.ex", "code already committed")
      {:ok, _} = git(root, ["add", "--", "lib/a.ex"])
      {:ok, _} = git(root, ["commit", "-m", "base"])

      project = project_at!(root)
      task = task!(project, %{status: :ready, code: "T-201", title: "task without changes"})
      area!(task, "lib/a.ex")

      Application.put_env(:factory, :test_mode, :respond)

      assert :ok = Worker.execute(task.id, :builder)

      assert Repo.get!(TaskSchema, task.id).status == :in_testing
      assert last_commit_subject(root) == "base"
    end

    @tag :capture_log
    test "a change outside the areas refuses the commit and the task goes BACK to the builder with the motive" do
      root = git_root!()
      write(root, "lib/a.ex", "declared")

      project = project_at!(root)
      task = task!(project, %{status: :ready, code: "T-202", title: "task with a leak"})
      area!(task, "lib/a.ex")

      write(root, "lib/outside.ex", "outside the area, by mistake")
      Application.put_env(:factory, :test_mode, :respond)

      assert :ok = Worker.execute(task.id, :builder)

      # Not delivered: never reaches testing, counts an attempt and the builder is enqueued.
      reloaded = Repo.get!(TaskSchema, task.id)
      assert reloaded.status == :in_progress
      assert reloaded.attempts == 2
      assert {:ok, %{code: 128}} = git(root, ["rev-parse", "HEAD"])

      assert [cycle] = Repo.all(from(c in Cycle, where: c.task_id == ^task.id))
      assert cycle.outcome == "commit_refused"
      assert cycle.report =~ "commit refused: changes outside the task's areas: lib/outside.ex"
      assert_enqueued(worker: Worker, args: %{task_id: task.id, role: "builder"})
    end

    # R-N7 (FAB-407.7): an area that holds no file (`package-lock.json` never written) used to
    # make `git add` refuse the whole commit. The commit now carries the areas that changed, and
    # the cycle report names the area with no file, for the reviewer to judge.
    test "an area never written: the commit carries the others and the report names it" do
      root = git_root!()
      write(root, "lib/a.ex", "declared")
      write(root, "_management/tasks/T-210-lockfile-never-written.md", "# T-210\n")

      project = project_at!(root)
      task = task!(project, %{status: :ready, code: "T-210", title: "lockfile never written"})
      area!(task, "lib/a.ex")
      area!(task, "package-lock.json")

      Application.put_env(:factory, :test_mode, :respond)

      assert :ok = Worker.execute(task.id, :builder)

      assert Repo.get!(TaskSchema, task.id).status == :in_testing
      assert last_commit_subject(root) == "T-210: lockfile never written"
      assert tracked?(root, "HEAD", "lib/a.ex")

      assert [cycle] = Repo.all(from(c in Cycle, where: c.task_id == ^task.id))
      refute cycle.outcome == "commit_refused"
      assert cycle.report =~ "Areas with no file in the commit: package-lock.json."
      refute cycle.report =~ ~r/Areas with no file in the commit:[^\n]*_management/
    end

    # R-N1, item 7, by another cause: a commit git refuses (here a `pre-commit` hook) with the
    # work still loose in the shared tree goes back to the builder, never on to testing.
    @tag :capture_log
    test "a commit git refuses leaves the work loose: the task goes BACK to the builder with git's output, not to testing" do
      root = git_root!()
      write(root, "lib/a.ex", "declared")
      install_hook!(root, "echo 'lint: refused by the hook'\nexit 1\n")

      project = project_at!(root)
      task = task!(project, %{status: :ready, code: "T-211", title: "hook refuses"})
      area!(task, "lib/a.ex")
      area!(task, "package-lock.json")

      Application.put_env(:factory, :test_mode, :respond)

      assert :ok = Worker.execute(task.id, :builder)

      reloaded = Repo.get!(TaskSchema, task.id)
      assert reloaded.status == :in_progress
      assert reloaded.attempts == 2
      assert [cycle] = Repo.all(from(c in Cycle, where: c.task_id == ^task.id))
      assert cycle.outcome == "commit_refused"
      assert cycle.report =~ "git did not commit"
      assert cycle.report =~ "lint: refused by the hook"
      assert_enqueued(worker: Worker, args: %{task_id: task.id, role: "builder"})
    end

    # A `pre-commit` hook in the repository's hooks directory (copied from
    # `mechanical_pass_test.exs`).
    defp install_hook!(root, body) do
      hook = Path.join(root, ".git/hooks/pre-commit")
      File.write!(hook, "#!/bin/sh\n" <> body)
      hook
    end

    @tag :capture_log
    test "a refused commit inside the RUNNING builder job still enqueues the next builder job" do
      root = git_root!()
      write(root, "lib/a.ex", "declared")

      project = project_at!(root)
      task = task!(project, %{status: :ready, code: "T-206", title: "refused while executing"})
      area!(task, "lib/a.ex")
      write(root, "lib/outside.ex", "outside the area")

      # The job that is running this very builder: under `executing` it used to swallow the
      # requeue through the unique constraint.
      {:ok, running} = Oban.insert(Worker.new_job(task.id, :builder))

      Repo.update_all(from(j in Oban.Job, where: j.id == ^running.id),
        set: [state: "executing", attempted_at: DateTime.utc_now()]
      )

      Application.put_env(:factory, :test_mode, :respond)

      assert :ok = Worker.execute(task.id, :builder)

      assert Repo.get!(TaskSchema, task.id).status == :in_progress

      waiting =
        Repo.all(
          from(j in Oban.Job,
            where: j.worker == "Factory.Queue.Worker" and j.state == "available",
            select: j.args
          )
        )

      assert %{"task_id" => task.id, "role" => "builder"} in waiting
    end

    test "a parallel sibling's uncommitted work neither refuses this commit nor enters it" do
      root = git_root!()
      write(root, "lib/a.ex", "mine")
      write(root, "lib/b.ex", "the sibling's work in progress")

      project = project_at!(root)
      task = task!(project, %{status: :ready, code: "T-208", title: "mine"})
      area!(task, "lib/a.ex")
      sibling = task!(project, %{status: :in_progress, code: "T-209", title: "sibling"})
      area!(sibling, "lib/b.ex")

      Application.put_env(:factory, :test_mode, :respond)

      assert :ok = Worker.execute(task.id, :builder)

      assert Repo.get!(TaskSchema, task.id).status == :in_testing
      assert last_commit_subject(root) == "T-208: mine"
      assert {:ok, %{code: 0, stdout: status}} = git(root, ["status", "--porcelain"])
      assert status =~ "lib/b.ex"
      refute status =~ "lib/a.ex"
    end

    test "the phase audit's untracked report does not refuse the next task's commit" do
      root = git_root!()
      write(root, "lib/a.ex", "declared")
      write(root, "_management/security/phase-v1.md", "# audit")

      project = project_at!(root)
      task = task!(project, %{status: :ready, code: "T-207", title: "after the audit"})
      area!(task, "lib/a.ex")

      Application.put_env(:factory, :test_mode, :respond)

      assert :ok = Worker.execute(task.id, :builder)

      assert Repo.get!(TaskSchema, task.id).status == :in_testing
      assert {:ok, %{code: 0, stdout: status}} = git(root, ["status", "--porcelain"])
      assert String.trim(status) == ""
    end

    @tag :capture_log
    test "a refused commit on the last attempt blocks the task instead of sending it back" do
      root = git_root!()
      write(root, "lib/a.ex", "declared")
      write(root, "lib/outside.ex", "outside the area")

      project = project_at!(root)
      task = task!(project, %{status: :in_progress, attempts: 3, code: "T-205", title: "stuck"})
      area!(task, "lib/a.ex")

      Application.put_env(:factory, :test_mode, :respond)

      assert :ok = Worker.execute(task.id, :builder)

      assert Repo.get!(TaskSchema, task.id).status in [:blocked, :cancelled]
      refute_enqueued(worker: Worker, args: %{task_id: task.id, role: "builder"})
    end

    test "with __pycache__ generated and the initial .gitignore, the commit passes" do
      root = git_root!()
      write(root, ".gitignore", PlanTask.default_gitignore())
      {:ok, _} = git(root, ["add", "--", ".gitignore"])
      {:ok, _} = git(root, ["commit", "-m", "init"])
      write(root, "lib/a.ex", "code")
      write(root, "lib/__pycache__/x.pyc", "bytecode")

      project = project_at!(root)
      task = task!(project, %{status: :ready, code: "T-206", title: "with cache"})
      area!(task, "lib/a.ex")

      Application.put_env(:factory, :test_mode, :respond)

      assert :ok = Worker.execute(task.id, :builder)

      assert Repo.get!(TaskSchema, task.id).status == :in_testing
      assert last_commit_subject(root) == "T-206: with cache"
    end

    @tag :capture_log
    test "the REVIEWER does not take a task to done while its areas hold uncommitted work" do
      root = git_root!()
      write(root, "lib/a.ex", "loose work, never committed")

      project = project_at!(root)
      task = task!(project, %{status: :in_review, code: "T-207", title: "loose"})
      area!(task, "lib/a.ex")

      {:ok, needle} =
        Fake.start(
          script: [
            Fake.response(
              blocks: [
                %{
                  type: :tool_use,
                  id: "1",
                  name: "report_result",
                  arguments: %{"summary" => "[conformance] conforming"}
                }
              ],
              stop_reason: :tool_use
            ),
            Fake.response()
          ]
        )

      Application.put_env(:factory, :test_needle, needle)

      assert :ok = Worker.execute(task.id, :reviewer)

      assert Repo.get!(TaskSchema, task.id).status == :in_progress
      assert [cycle] = Repo.all(from(c in Cycle, where: c.task_id == ^task.id))
      assert cycle.outcome == "uncommitted_work"
      assert cycle.report =~ "lib/a.ex"
    end

    @tag :capture_log
    test "a secret written by the builder blocks the task, commits nothing and records where, not the value" do
      root = git_root!()
      key = "AKIA" <> "ABCDEFGHIJKLMNOP"
      write(root, "lib/a.ex", "ok\nkey = \"#{key}\"\n")

      project = project_at!(root)
      task = task!(project, %{status: :ready, code: "T-204", title: "leaky task"})
      area!(task, "lib/a.ex")

      Application.put_env(:factory, :test_mode, :respond)

      assert :ok = Worker.execute(task.id, :builder)

      assert Repo.get!(TaskSchema, task.id).status == :blocked
      assert {:ok, %{code: 128}} = git(root, ["rev-parse", "HEAD"])

      cycles = Repo.all(from(c in Cycle, where: c.task_id == ^task.id))
      assert Enum.any?(cycles, &(&1.report =~ "lib/a.ex:2 (aws_key)"))
      refute Enum.any?(cycles, &(&1.report =~ key))
    end

    @tag :capture_log
    test "without a git repository the commit failure only warns and the task goes on" do
      root =
        Path.join(System.tmp_dir!(), "worker-no-git-#{System.unique_integer([:positive])}")

      File.mkdir_p!(Path.join(root, "lib"))
      on_exit(fn -> File.rm_rf(root) end)

      project = project_at!(root)
      task = task!(project, %{status: :ready, code: "T-203", title: "no repository"})
      area!(task, "lib/a.ex")

      Application.put_env(:factory, :test_mode, :respond)

      assert :ok = Worker.execute(task.id, :builder)

      assert Repo.get!(TaskSchema, task.id).status == :in_testing
    end
  end
end
