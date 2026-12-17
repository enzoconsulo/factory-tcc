defmodule Factory.Queue.Worker.CommitManagementTest do
  @moduledoc """
  FAB-407.16: the builder's commit is the reserve refusal of what the session should have caught
  itself. A `_management/ci.json` that breaks the schema (written past the `write`/`edit` tools),
  and a `package.json` that declares dependencies with no lockfile, refuse the commit with ONE
  line the rework reads, and an advice of its own (not the one about the areas). The verifier is
  never dispatched on such a delivery.
  """

  # async: false: the sandboxed connection is shared with the processes the dispatch starts.
  use Factory.QueueWorkerCase, async: false

  alias Factory.Queue.Worker
  alias Factory.Quota
  alias Factory.Tasks.Cycle
  alias Factory.Tasks.Task, as: TaskSchema

  setup do
    provider_before = Application.get_env(:factory, :provider)
    Application.put_env(:factory, :provider, TestProvider)
    Application.put_env(:factory, :test_controller, self())
    Application.put_env(:factory, :test_mode, :respond)

    on_exit(fn ->
      if Process.whereis(Factory.Quota), do: :ok = Quota.rearm(Factory.Quota)

      case provider_before do
        nil -> Application.delete_env(:factory, :provider)
        module -> Application.put_env(:factory, :provider, module)
      end

      Application.delete_env(:factory, :test_controller)
      Application.delete_env(:factory, :test_mode)
    end)

    :ok
  end

  defp task_at!(root, code, areas) do
    project = project_at!(root)
    task = task!(project, %{status: :ready, code: code, title: "a task"})
    Enum.each(areas, &area!(task, &1))
    task
  end

  defp cycles(task), do: Repo.all(from(c in Cycle, where: c.task_id == ^task.id))

  defp builder_message do
    assert_receive {:requested, request}, 2_000
    [%{content: message}] = request.messages
    message
  end

  defp refused!(task) do
    assert :ok = Worker.execute(task.id, :builder)
    assert_receive {:requested, _first}, 2_000
    assert Repo.get!(TaskSchema, task.id).status == :in_progress
    refute_enqueued(worker: Worker, args: %{task_id: task.id, role: "verifier"})
    assert [cycle] = cycles(task)
    assert cycle.outcome == "commit_refused"
    cycle
  end

  defp committed!(task, root) do
    assert :ok = Worker.execute(task.id, :builder)
    assert Repo.get!(TaskSchema, task.id).status == :in_testing
    assert last_commit_subject(root) == "#{task.code}: a task"
  end

  describe "an invalid _management/ci.json" do
    @tag :capture_log
    test "refuses the commit, no verifier, and the rework reads the line and its own advice" do
      root = git_root!()
      write(root, "_management/ci.json", ~s({"stages": {"tests": "npm test"}}))
      task = task_at!(root, "T-901", ["_management/ci.json"])

      cycle = refused!(task)
      assert cycle.report =~ "commit refused: _management/ci.json invalid: stages must be a list"

      assert :ok = Worker.execute(task.id, :builder)
      message = builder_message()
      assert message =~ ~s(<last-rejection gate="commit")
      assert message =~ "commit refused: _management/ci.json invalid: stages must be a list"
      assert message =~ "Fix _management/ci.json"
      refute message =~ "Only the task's areas may change"
    end

    test "a valid ci.json commits" do
      root = git_root!()
      write(root, "_management/ci.json", ~s({"stages": [{"name": "tests", "command": "x"}]}))
      task = task_at!(root, "T-902", ["_management/ci.json"])
      committed!(task, root)
    end
  end

  describe "a package.json that declares dependencies with no lockfile" do
    @deps ~s({"name": "x", "devDependencies": {"vitest": "^2.0.0"}})

    @tag :capture_log
    test "refuses the commit with the command to run, and the rework reads it" do
      root = git_root!()
      write(root, "package.json", @deps)
      task = task_at!(root, "T-903", ["package.json", "package-lock.json"])

      cycle = refused!(task)

      assert cycle.report =~
               ~s(commit refused: package.json declares dependencies and there is no lockfile: run "npm install" so the lockfile is part of this task)

      assert :ok = Worker.execute(task.id, :builder)
      message = builder_message()
      assert message =~ ~s(run "npm install")
      refute message =~ "Only the task's areas may change"
    end

    test "with a lockfile it commits" do
      root = git_root!()
      write(root, "package.json", @deps)
      write(root, "package-lock.json", ~s({"lockfileVersion": 3}))
      task = task_at!(root, "T-904", ["package.json", "package-lock.json"])
      committed!(task, root)
    end

    test "a package.json without dependencies and without lockfile commits" do
      root = git_root!()
      write(root, "package.json", ~s({"name": "x", "dependencies": {}, "scripts": {}}))
      task = task_at!(root, "T-905", ["package.json"])
      committed!(task, root)
    end

    test "a task that did not change the manifest commits" do
      root = git_root!()
      write(root, "package.json", @deps)
      {:ok, _} = git(root, ["add", "--", "package.json"])
      {:ok, _} = git(root, ["commit", "-m", "base"])
      write(root, "src/a.js", "code")
      task = task_at!(root, "T-906", ["src/a.js", "package.json"])
      committed!(task, root)
    end
  end
end
