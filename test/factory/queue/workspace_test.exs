defmodule Factory.Queue.WorkspaceTest do
  @moduledoc """
  `Factory.Queue.Workspace`: where each dispatch works. `:shared` is the project tree itself;
  `:worktree` is the task's own tree, created under the gate, with the loose management files
  committed first and the builder rebased onto the main.
  """

  use ExUnit.Case, async: true

  alias Factory.CI
  alias Factory.Criteria.Suite
  alias Factory.Publishing.Worktree
  alias Factory.Queue.ProjectGate
  alias Factory.Queue.Workspace
  alias Factory.Tools.Command

  setup do
    base = Path.join(System.tmp_dir!(), "ws-#{System.unique_integer([:positive])}")
    root = Path.join(base, "repo")
    wt = Path.join(base, "wt")
    File.mkdir_p!(root)
    File.mkdir_p!(wt)

    git!(root, ["init", "-b", "main"])
    git!(root, ["config", "user.email", "factory@test.local"])
    git!(root, ["config", "user.name", "Factory Test"])
    write(root, "README.md", "hello\n")
    git!(root, ["add", "-A"])
    git!(root, ["commit", "-m", "initial"])

    on_exit(fn -> File.rm_rf(base) end)

    task = %{code: "T-001", project: %{id: System.unique_integer([:positive]), path: root}}

    opts = [
      isolation: :worktree,
      worktree_base: wt,
      free_mb: fn _ -> {:ok, 100_000} end,
      gate_attempts: 2,
      gate_sleep_ms: 5
    ]

    %{root: root, wt: wt, task: task, opts: opts}
  end

  defp git!(dir, args) do
    {:ok, %{code: 0, stdout: out}} = Command.run(dir, "git", args)
    String.trim(out)
  end

  # git may check files out with CRLF on Windows.
  defp read(root, path), do: root |> Path.join(path) |> File.read!() |> String.trim()

  defp write(root, path, content) do
    absolute = Path.join(root, path)
    File.mkdir_p!(Path.dirname(absolute))
    File.write!(absolute, content)
  end

  test "shared: the project's own root, nothing created", %{task: task, wt: wt, root: root} do
    assert {:ok, %{root: ^root, mode: :shared}} =
             Workspace.for_task(task, :builder, isolation: :shared, worktree_base: wt)

    assert File.ls!(wt) == []
    assert git!(root, ["branch", "--list", "task/*"]) == ""
  end

  test "worktree: creates the tree; a loose management file is committed first and present there",
       %{task: task, root: root, opts: opts} do
    write(root, "_management/tasks/T-001-x.md", "# T-001\n")

    assert {:ok, %{root: tree, mode: :worktree}} = Workspace.for_task(task, :builder, opts)

    assert tree == Worktree.path(task.project.id, "T-001", base: opts[:worktree_base])
    assert read(tree, "_management/tasks/T-001-x.md") == "# T-001"
    assert git!(root, ["log", "-1", "--pretty=%s"]) == "chore(management): sync"
    assert git!(root, ["status", "--porcelain"]) == ""

    assert {:ok, %{root: ^tree}} = Workspace.for_task(task, :verifier, opts)
    assert {:ok, %{root: ^tree}} = Workspace.for_task(task, :builder, opts)
  end

  test "builder: a main that moved on is merged in; a conflict keeps the old branch aside",
       %{task: task, root: root, opts: opts} do
    {:ok, %{root: tree}} = Workspace.for_task(task, :builder, opts)
    write(tree, "mine.txt", "mine\n")
    write(tree, "README.md", "task version\n")
    git!(tree, ["add", "-A"])
    git!(tree, ["commit", "-m", "T-001: work"])

    write(root, "other.txt", "other\n")
    git!(root, ["add", "-A"])
    git!(root, ["commit", "-m", "main moves"])

    assert {:ok, %{root: ^tree}} = Workspace.for_task(task, :builder, opts)
    assert File.exists?(Path.join(tree, "other.txt"))
    assert File.exists?(Path.join(tree, "mine.txt"))

    write(root, "README.md", "main version\n")
    git!(root, ["add", "-A"])
    git!(root, ["commit", "-m", "main edits the same file"])

    assert {:ok, %{root: ^tree}} = Workspace.for_task(task, :builder, opts)
    assert git!(root, ["rev-parse", "task/T-001-conflict-1"]) != ""
    assert git!(tree, ["rev-parse", "HEAD"]) == git!(root, ["rev-parse", "main"])
    assert read(tree, "README.md") == "main version"
    refute File.exists?(Path.join(tree, "mine.txt"))
  end

  test "a restart deletes the set-aside worktree outside the gate",
       %{task: task, root: root, opts: opts} do
    start_supervised!({ProjectGate, name: :ws_restart_gate})
    test = self()

    slow = fn path ->
      send(test, {:discarding, self(), path})

      receive do
        :go -> Worktree.discard(path)
      after
        2_000 -> :timeout
      end
    end

    opts = Keyword.merge(opts, gate_opts: [server: :ws_restart_gate], discard_fun: slow)
    {:ok, %{root: tree}} = Workspace.for_task(task, :builder, opts)
    write(tree, "mine.txt", "mine\n")
    write(tree, "README.md", "task version\n")
    git!(tree, ["add", "-A"])
    git!(tree, ["commit", "-m", "T-001: work"])
    write(root, "README.md", "main version\n")
    git!(root, ["add", "-A"])
    git!(root, ["commit", "-m", "main edits the same file"])

    assert {:ok, %{root: ^tree}} = Workspace.for_task(task, :builder, opts)
    assert_receive {:discarding, pid, path}, 1_000
    assert path =~ ".removing-"
    assert File.dir?(path)

    other =
      Elixir.Task.async(fn ->
        ProjectGate.enter(task.project.id, :exclusive, server: :ws_restart_gate)
      end)

    assert Elixir.Task.await(other) == :ok
    send(pid, :go)
  end

  test "low disk is a wait; a gate held by someone else is a wait",
       %{task: task, opts: opts} do
    low = Keyword.merge(opts, free_mb: fn _ -> {:ok, 10} end, min_free_mb: 1024)
    assert {:wait, :low_disk, 300} = Workspace.for_task(task, :builder, low)

    start_supervised!({ProjectGate, name: :ws_gate})
    test = self()

    holder =
      spawn_link(fn ->
        :ok = ProjectGate.enter(task.project.id, :shared, server: :ws_gate)
        send(test, :held)

        receive do
          :release -> :ok
        end
      end)

    assert_receive :held
    busy = Keyword.put(opts, :gate_opts, server: :ws_gate)

    assert {:wait, :gate_busy, seconds} = Workspace.for_task(task, :builder, busy)
    assert seconds > 0

    send(holder, :release)
  end

  test "exclusively/3 waits its turn in the gate's queue instead of polling", %{task: task} do
    start_supervised!({ProjectGate, name: :ws_gate_queue})
    test = self()
    project_id = task.project.id

    holder =
      spawn_link(fn ->
        :ok = ProjectGate.enter(project_id, :shared, server: :ws_gate_queue)
        send(test, :held)

        receive do
          :release -> ProjectGate.leave(project_id, server: :ws_gate_queue)
        end
      end)

    assert_receive :held
    opts = [gate_opts: [server: :ws_gate_queue], gate_wait_ms: 5_000]
    waiting = Elixir.Task.async(fn -> Workspace.exclusively(project_id, opts, fn -> :ran end) end)

    Process.sleep(700)
    send(holder, :release)

    assert Elixir.Task.await(waiting) == :ran
  end

  describe "restart/4 keeps the loose work" do
    test "an uncommitted file is in the last commit of the kept branch", ctx do
      %{task: task, root: root, opts: opts} = ctx
      {:ok, %{root: tree}} = Workspace.for_task(task, :builder, opts)
      write(tree, "unsaved.txt", "not committed\n")

      assert :ok =
               Workspace.restart(root, task.project.id, "T-001", Workspace.worktree_opts(opts))

      kept = "task/T-001-conflict-1"
      assert git!(root, ["show", "#{kept}:unsaved.txt"]) == "not committed"

      assert git!(root, ["log", "-1", "--pretty=%s", kept]) ==
               "T-001: work kept before restarting from the main"

      {:ok, fresh} =
        Worktree.ensure(root, task.project.id, "T-001", Workspace.worktree_opts(opts))

      refute File.exists?(Path.join(fresh, "unsaved.txt"))
    end
  end

  describe "the setup stage" do
    defp declare_setup(root, command) do
      stages = [
        %{name: "setup", command: command},
        %{name: "tests", command: "git status"}
      ]

      write(root, "_management/ci.json", Jason.encode!(%{stages: stages}))
      git!(root, ["add", "-A"])
      git!(root, ["commit", "-m", "declare ci"])
    end

    defp runs(root), do: root |> git!(["config", "--get-all", "setup.ran"]) |> String.split("\n")

    test "runs once, when the worktree is created, not when it is reused", ctx do
      %{task: task, root: root, opts: opts} = ctx
      declare_setup(root, "git config --add setup.ran yes")

      assert {:ok, _} = Workspace.for_task(task, :builder, opts)
      assert {:ok, _} = Workspace.for_task(task, :verifier, opts)
      assert {:ok, _} = Workspace.for_task(task, :builder, opts)

      assert runs(root) == ["yes"]
    end

    test "the setup runs after the gate is released and the result says the tree was created",
         ctx do
      %{task: task, root: root, opts: opts, wt: wt} = ctx
      start_supervised!({ProjectGate, name: :setup_gate})
      opts = Keyword.put(opts, :gate_opts, server: :setup_gate)

      started = Path.join(wt, "setup-started")
      release = Path.join(wt, "setup-release")
      script = Path.join(wt, "slow_setup.exs")

      File.write!(script, """
      File.write!(#{inspect(started)}, "x")
      wait = fn wait -> if File.exists?(#{inspect(release)}), do: :ok, else: (Process.sleep(20); wait.(wait)) end
      wait.(wait)
      """)

      on_exit(fn -> File.write(release, "go") end)
      declare_setup(root, "elixir #{script}")

      job = Elixir.Task.async(fn -> Workspace.for_task(task, :builder, opts) end)
      assert wait_until(fn -> File.exists?(started) end), "the setup never started"

      assert :ok = ProjectGate.enter(task.project.id, :exclusive, server: :setup_gate)
      ProjectGate.leave(task.project.id, server: :setup_gate)

      File.write!(release, "go")
      assert {:ok, %{created?: true, mode: :worktree}} = Elixir.Task.await(job, 30_000)

      assert {:ok, %{created?: false}} = Workspace.for_task(task, :builder, opts)
    end

    defp wait_until(fun, tries \\ 300) do
      cond do
        fun.() -> true
        tries == 0 -> false
        true -> Process.sleep(50) && wait_until(fun, tries - 1)
      end
    end

    test "an unregistered leftover at the path still gets its setup", ctx do
      %{task: task, root: root, opts: opts, wt: wt} = ctx
      declare_setup(root, "git config --add setup.ran yes")
      write(Worktree.path(task.project.id, "T-001", base: wt), "stale.txt", "old\n")

      assert {:ok, %{root: tree, created?: true}} = Workspace.for_task(task, :builder, opts)
      refute File.exists?(Path.join(tree, "stale.txt"))
      assert runs(root) == ["yes"]
    end

    test "a failing setup only warns: the dispatch goes on", ctx do
      %{task: task, root: root, opts: opts} = ctx
      declare_setup(root, "git definitely-not-a-command")

      assert {:ok, %{root: tree, mode: :worktree}} = Workspace.for_task(task, :builder, opts)
      assert File.dir?(tree)
    end

    test "no setup declared: nothing runs", %{task: task, opts: opts} do
      assert {:ok, _} = Workspace.for_task(task, :builder, opts)
    end

    test "the stage is not part of the battery", %{root: root} do
      declare_setup(root, "git config --add setup.ran yes")
      path = Path.join(root, "_management/ci.json")

      assert {:ok, stages} = CI.stages(path: path)
      assert Enum.map(stages, & &1.name) == ["tests"]

      assert {:ok, "git status", _origin} = Suite.command(root, detect: false)
    end
  end
end
