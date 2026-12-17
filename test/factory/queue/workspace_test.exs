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
  alias Factory.Queue.Setup
  alias Factory.Queue.Workspace
  alias Factory.Tools.Command

  # How long the slow setup of "the setup runs after the gate is released" may take to start: the
  # worktree is created under the gate and then a whole `elixir` VM boots. Measured on Windows over
  # 26 runs of the three R-CI11 tests (12 repeats each, with `mix test test/factory/queue` and then
  # also `test/factory/autopilot test/factory/publishing` running beside them in the same
  # partition): 7.4-38.3 s, median about 10 s; the old 300 x 50 ms polls were 15 s. 3x the worst.
  # Once released, the setup was over in 0.32-2.45 s; the old 30 s await is kept above its 3x.
  @setup_start_ms 115_000
  @setup_done_ms 30_000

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

  # R-W3: the replan cancels the original and its work stays on `task/<origin>`; the substitutes'
  # criteria take that work for granted, so the substitute's builder starts from it.
  describe "a replanned task starts from the work its original left" do
    # The original built `lib/page.ex` (and wrote its own markdown), was cancelled, its worktree
    # swept (the branch stays, as `sweep/2` keeps an unmerged one); the main moved meanwhile.
    defp cancelled_original(ctx, page \\ "the original page\n") do
      %{task: task, root: root, opts: opts} = ctx
      write(root, "_management/tasks/T-001-x.md", "status: in_progress\n")
      {:ok, %{root: tree}} = Workspace.for_task(task, :builder, opts)
      write(tree, "lib/page.ex", page)
      write(tree, "_management/tasks/T-001-x.md", "notes of the original\n")
      git!(tree, ["add", "-A"])
      git!(tree, ["commit", "-m", "T-001: the page"])
      :ok = Worktree.remove(root, task.project.id, "T-001", Workspace.worktree_opts(opts))

      write(root, "_management/tasks/T-001-x.md", "status: cancelled\n")
      write(root, "other.txt", "other\n")
      git!(root, ["add", "-A"])
      git!(root, ["commit", "-m", "main moves"])
    end

    defp substitute(%{task: task}),
      do: %{code: "T-001a", project: task.project, replanned_from: %{code: "T-001"}}

    test "the substitute's builder finds the original's file, on top of the main", ctx do
      %{root: root, opts: opts} = ctx
      cancelled_original(ctx)
      main = git!(root, ["rev-parse", "main"])

      assert {:ok, %{root: tree, inheritance: note}} =
               Workspace.for_task(substitute(ctx), :builder, opts)

      assert read(tree, "lib/page.ex") == "the original page"
      assert read(tree, "other.txt") == "other"
      # The system's files are the main's: the original's markdown does not come along.
      assert read(tree, "_management/tasks/T-001-x.md") == "status: cancelled"
      assert git!(tree, ["rev-parse", "HEAD~1"]) == main
      assert git!(tree, ["log", "-1", "--pretty=%s"]) =~ ~r/^T-001a: /
      assert note =~ "T-001"
      assert note =~ "lib/page.ex"
      assert note =~ "starts from the work"

      # A later builder dispatch (a rework) adopts nothing twice and still says where it came from.
      assert {:ok, %{inheritance: again}} = Workspace.for_task(substitute(ctx), :builder, opts)
      assert git!(tree, ["rev-parse", "HEAD~1"]) == main
      assert again =~ "starts from the work"
      # The original's branch is left as it was.
      assert git!(root, ["log", "-1", "--pretty=%s", "task/T-001"]) == "T-001: the page"
    end

    test "a work that conflicts with the main: the tree starts from the main and the note says so",
         ctx do
      %{root: root, opts: opts} = ctx
      cancelled_original(ctx)
      write(root, "lib/page.ex", "the main's own page\n")
      git!(root, ["add", "-A"])
      git!(root, ["commit", "-m", "main writes the page"])

      assert {:ok, %{root: tree, inheritance: note}} =
               Workspace.for_task(substitute(ctx), :builder, opts)

      assert git!(tree, ["rev-parse", "HEAD"]) == git!(root, ["rev-parse", "main"])
      assert read(tree, "lib/page.ex") == "the main's own page"
      assert git!(tree, ["status", "--porcelain"]) == ""
      assert note =~ "task/T-001"
      assert note =~ "starts from the main"
      assert note =~ "lib/page.ex"
    end

    test "a restart puts the adopted work aside: the note no longer claims the tree has it",
         ctx do
      %{root: root, opts: opts} = ctx
      cancelled_original(ctx)
      assert {:ok, %{root: tree}} = Workspace.for_task(substitute(ctx), :builder, opts)
      assert read(tree, "lib/page.ex") == "the original page"

      write(root, "lib/page.ex", "the main's own page\n")
      git!(root, ["add", "-A"])
      git!(root, ["commit", "-m", "main writes the page"])

      assert {:ok, %{root: ^tree, inheritance: note}} =
               Workspace.for_task(substitute(ctx), :builder, opts)

      assert git!(root, ["log", "-1", "--pretty=%s", "task/T-001a-conflict-1"]) =~ ~r/^T-001a: /
      assert read(tree, "lib/page.ex") == "the main's own page"
      assert note =~ "starts from the main"
    end

    test "no branch left by the original: the tree is the main's and the note says so", ctx do
      %{root: root, opts: opts} = ctx

      assert {:ok, %{root: tree, inheritance: note}} =
               Workspace.for_task(substitute(ctx), :builder, opts)

      assert git!(tree, ["rev-parse", "HEAD"]) == git!(root, ["rev-parse", "main"])
      assert note =~ "starts from the main"
    end

    test "the original's `_management/` files within its areas come along, the rest do not " <>
           "(FAB-407.17)",
         ctx do
      %{task: task, root: root, opts: opts} = ctx
      write(root, "_management/ci.json", "{\"main\": true}\n")
      write(root, "_management/conception/x.md", "the main's conception\n")
      git!(root, ["add", "-A"])
      git!(root, ["commit", "-m", "management on the main"])

      {:ok, %{root: tree}} = Workspace.for_task(task, :builder, opts)
      write(tree, "lib/page.ex", "the original page\n")
      write(tree, "_management/ci.json", "{\"original\": true}\n")
      write(tree, "_management/conception/x.md", "the original's conception\n")
      git!(tree, ["add", "-A"])
      git!(tree, ["commit", "-m", "T-001: the page and the ci"])
      :ok = Worktree.remove(root, task.project.id, "T-001", Workspace.worktree_opts(opts))

      substitute = %{
        code: "T-001a",
        project: task.project,
        replanned_from: %{code: "T-001", areas: [%{path: "lib/"}, %{path: "_management/ci.json"}]}
      }

      assert {:ok, %{root: tree, inheritance: note}} =
               Workspace.for_task(substitute, :builder, opts)

      assert read(tree, "lib/page.ex") == "the original page"
      assert read(tree, "_management/ci.json") == "{\"original\": true}"
      assert read(tree, "_management/conception/x.md") == "the main's conception"
      assert note =~ "_management/ci.json"
      refute note =~ "conception"
      assert git!(tree, ["log", "-1", "--pretty=%s"]) =~ ~r/^T-001a: /
      assert git!(tree, ["rev-list", "--count", "main..HEAD"]) == "1"
    end

    test "only the builder inherits; a task that was not replanned gets no note", ctx do
      %{task: task, opts: opts} = ctx
      cancelled_original(ctx)

      assert {:ok, %{root: tree} = verifier} =
               Workspace.for_task(substitute(ctx), :verifier, opts)

      refute Map.has_key?(verifier, :inheritance)
      refute File.exists?(Path.join(tree, "lib/page.ex"))

      other = %{task | code: "T-002"}
      assert {:ok, plain} = Workspace.for_task(other, :builder, opts)
      refute Map.has_key?(plain, :inheritance)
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

    @tag timeout: 180_000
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

      assert wait_until(fn -> File.exists?(started) end, @setup_start_ms),
             "the setup never started"

      assert :ok = ProjectGate.enter(task.project.id, :exclusive, server: :setup_gate)
      ProjectGate.leave(task.project.id, server: :setup_gate)

      File.write!(release, "go")
      assert {:ok, %{created?: true, mode: :worktree}} = Elixir.Task.await(job, @setup_done_ms)

      assert {:ok, %{created?: false}} = Workspace.for_task(task, :builder, opts)
    end

    # Polls `fun` every 50 ms until it holds or `within_ms` of wall clock went by.
    defp wait_until(fun, within_ms) do
      deadline = System.monotonic_time(:millisecond) + within_ms
      poll_until(fun, deadline)
    end

    defp poll_until(fun, deadline) do
      cond do
        fun.() -> true
        System.monotonic_time(:millisecond) > deadline -> false
        true -> Process.sleep(50) && poll_until(fun, deadline)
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

  # FAB-503.5: the worktree is born with its dependencies and reinstalls only when the lockfile
  # changes. The installer is a double (`:setup_runner`) that records what it was asked to run.
  # The main tree never gets a `node_modules` (nothing installs there): what a worktree shares
  # comes from the store of its lockfile (`test/factory/queue/deps_store_test.exs`).
  describe "the dependencies of the worktree" do
    @npm_ci ["ci", "--prefer-offline", "--no-audit", "--no-fund"]

    defp node_project!(root) do
      write(root, ".gitignore", "node_modules/\ndeps/\n_build/\n")
      write(root, "package.json", ~s({"name": "x"}\n))
      write(root, "package-lock.json", ~s({"lockfileVersion": 3}\n))
      git!(root, ["add", "-A"])
      git!(root, ["commit", "-m", "node project"])
    end

    defp recorder(result \\ {:ok, %{code: 0, stdout: ""}}) do
      {:ok, log} = Agent.start_link(fn -> [] end)

      runner = fn tree, program, args ->
        Agent.update(log, &(&1 ++ [{tree, program, args}]))
        result
      end

      {runner, fn -> Agent.get(log, & &1) end}
    end

    defp with_areas(task, paths), do: Map.put(task, :areas, Enum.map(paths, &%{path: &1}))

    defp link?(path), do: match?({:ok, %File.Stat{type: :symlink}}, File.lstat(path))

    # An installer double that, like `npm ci`, builds `node_modules` where it is called.
    defp npm_double do
      {:ok, log} = Agent.start_link(fn -> [] end)

      runner = fn dir, program, args ->
        Agent.update(log, &(&1 ++ [{dir, program, args}]))
        write(dir, "node_modules/pkg-a/index.js", "module.exports = 1\n")
        write(dir, "node_modules/@scope/pkg-b/index.js", "module.exports = 2\n")
        write(dir, "node_modules/.package-lock.json", "{}\n")
        write(dir, "node_modules/.cache/store.txt", "store\n")
        {:ok, %{code: 0, stdout: ""}}
      end

      {runner, fn -> Agent.get(log, & &1) end}
    end

    test "a package-lock.json and no declared setup: the default npm ci runs", ctx do
      %{task: task, root: root, opts: opts} = ctx
      node_project!(root)
      {runner, runs} = recorder()

      assert {:ok, %{root: tree}} =
               Workspace.for_task(task, :builder, [setup_runner: runner] ++ opts)

      assert runs.() == [{tree, "npm", @npm_ci}]
    end

    test "the same lockfile: the next builder and verifier do not install again", ctx do
      %{task: task, root: root, opts: opts} = ctx
      node_project!(root)
      {runner, runs} = recorder()
      opts = [setup_runner: runner] ++ opts

      for role <- [:builder, :verifier, :builder],
          do: {:ok, _} = Workspace.for_task(task, role, opts)

      assert length(runs.()) == 1
    end

    test "a rebase that brings a new lockfile installs again; the reviewer never does", ctx do
      %{task: task, root: root, opts: opts} = ctx
      node_project!(root)
      {runner, runs} = recorder()
      opts = [setup_runner: runner] ++ opts

      assert {:ok, %{root: tree}} = Workspace.for_task(task, :builder, opts)

      write(root, "package-lock.json", ~s({"lockfileVersion": 3, "packages": {"a": {}}}\n))
      git!(root, ["commit", "-am", "new dependency"])

      assert {:ok, _} = Workspace.for_task(task, :reviewer, opts)
      assert length(runs.()) == 1

      assert {:ok, _} = Workspace.for_task(task, :builder, opts)
      assert read(tree, "package-lock.json") =~ "packages"
      assert length(runs.()) == 2
    end

    test "an install that failed is tried again on the next dispatch", ctx do
      %{task: task, root: root, opts: opts} = ctx
      node_project!(root)
      {runner, runs} = recorder({:ok, %{code: 1, stdout: "network"}})
      opts = [setup_runner: runner] ++ opts

      assert {:ok, _} = Workspace.for_task(task, :builder, opts)
      assert {:ok, _} = Workspace.for_task(task, :verifier, opts)
      assert length(runs.()) == 2
    end

    test "a setup declared in ci.json wins over the default", ctx do
      %{task: task, root: root, opts: opts} = ctx
      node_project!(root)
      declare_setup(root, "npm install --legacy-peer-deps")
      {runner, runs} = recorder()

      task = with_areas(task, ["src/a.js"])

      assert {:ok, %{root: tree}} =
               Workspace.for_task(task, :builder, [setup_runner: runner] ++ opts)

      assert runs.() == [{tree, "npm", ["install", "--legacy-peer-deps"]}]
    end

    test "a task without manifest in its areas links the store's node_modules; removal keeps them",
         ctx do
      %{task: task, root: root, opts: opts, wt: wt} = ctx
      node_project!(root)
      {runner, runs} = npm_double()
      task = with_areas(task, ["src/a.js", "test/a.test.js"])

      assert {:ok, %{root: tree}} =
               Workspace.for_task(task, :builder, [setup_runner: runner] ++ opts)

      # Nothing installs in the main: the store of the tree's lockfile is installed, once.
      refute File.exists?(Path.join(root, "node_modules"))
      store = Path.join([wt, to_string(task.project.id), "_deps", Setup.lock_digest(tree)])
      assert [{dir, "npm", @npm_ci}] = runs.()
      assert Path.expand(dir) == Path.expand(store)

      modules = Path.join(tree, "node_modules")
      assert link?(Path.join(modules, "pkg-a"))
      refute link?(Path.join(modules, "@scope"))
      assert link?(Path.join(modules, "@scope/pkg-b"))
      assert read(modules, "pkg-a/index.js") == "module.exports = 1"
      assert read(modules, "@scope/pkg-b/index.js") == "module.exports = 2"
      assert File.regular?(Path.join(modules, ".package-lock.json"))

      # `.cache` is the tree's own copy: what the battery writes there stays in the worktree.
      assert read(modules, ".cache/store.txt") == "store"
      refute link?(Path.join(modules, ".cache"))
      write(modules, ".cache/tree-only.txt", "tree\n")
      refute File.exists?(Path.join(store, "node_modules/.cache/tree-only.txt"))

      # The same lockfile again: nothing to do.
      assert {:ok, _} = Workspace.for_task(task, :verifier, [setup_runner: runner] ++ opts)
      assert length(runs.()) == 1

      assert {:ok, aside} = Worktree.detach(root, task.project.id, "T-001", base: wt)
      assert :ok = Worktree.discard(aside)
      refute File.exists?(tree)
      assert read(store, "node_modules/pkg-a/index.js") == "module.exports = 1"
      assert read(store, "node_modules/@scope/pkg-b/index.js") == "module.exports = 2"
    end

    test "the task that owns the manifest installs its own", ctx do
      %{task: task, root: root, opts: opts} = ctx
      node_project!(root)

      for areas <- [["package.json"], ["src/", "package-lock.json"], ["."]] do
        {runner, runs} = recorder()
        task = with_areas(%{task | code: "T-#{System.unique_integer([:positive])}"}, areas)

        assert {:ok, %{root: tree}} =
                 Workspace.for_task(task, :builder, [setup_runner: runner] ++ opts)

        assert runs.() == [{tree, "npm", @npm_ci}], inspect(areas)
        refute File.exists?(Path.join(tree, "node_modules"))
      end
    end

    test "sharing turned off: the tree installs its own and no store is made", ctx do
      %{task: task, root: root, opts: opts, wt: wt} = ctx
      node_project!(root)
      task = with_areas(task, ["src/a.js"])

      {runner, runs} = recorder()
      opts_off = [setup_runner: runner, share_deps: false] ++ opts
      assert {:ok, %{root: tree}} = Workspace.for_task(task, :builder, opts_off)
      assert runs.() == [{tree, "npm", @npm_ci}]
      refute File.exists?(Path.join([wt, to_string(task.project.id), "_deps"]))
    end

    test "refresh_main/2: a second closing with the same lockfile does not install again", ctx do
      %{task: task, root: root, opts: opts} = ctx
      node_project!(root)
      {runner, runs} = npm_double()
      opts = [setup_runner: runner] ++ opts

      assert Workspace.refresh_main(task.project, opts) == :installed
      assert [{dir, "npm", @npm_ci}] = runs.()
      assert String.contains?(dir, "/_deps/")
      assert read(root, "node_modules/pkg-a/index.js") == "module.exports = 1"

      assert Workspace.refresh_main(task.project, opts) == :fresh
      assert length(runs.()) == 1
    end

    test "refresh_main/2 in :shared touches nothing", ctx do
      %{task: task, root: root, wt: wt, opts: opts} = ctx
      node_project!(root)
      {runner, runs} = npm_double()
      opts = [setup_runner: runner] ++ Keyword.put(opts, :isolation, :shared)

      assert Workspace.refresh_main(task.project, opts) == :none
      assert runs.() == []
      refute File.exists?(Path.join(root, "node_modules"))
      refute File.exists?(Path.join([wt, to_string(task.project.id), "_deps"]))
    end

    test "Elixir: deps and _build of the main are copied, never shared", ctx do
      %{task: task, root: root, opts: opts} = ctx
      write(root, ".gitignore", "deps/\n_build/\n")
      write(root, "mix.exs", "defmodule X.MixProject do\nend\n")
      write(root, "mix.lock", "%{}\n")
      git!(root, ["add", "-A"])
      git!(root, ["commit", "-m", "elixir project"])
      write(root, "deps/jason/mix.exs", "jason\n")
      write(root, "_build/test/lib/jason/ebin/x.beam", "beam\n")
      {runner, runs} = recorder()
      task = with_areas(task, ["lib/a.ex"])

      assert {:ok, %{root: tree}} =
               Workspace.for_task(task, :builder, [setup_runner: runner] ++ opts)

      assert runs.() == []
      refute link?(Path.join(tree, "deps"))
      assert read(tree, "deps/jason/mix.exs") == "jason"
      assert read(tree, "_build/test/lib/jason/ebin/x.beam") == "beam"

      write(tree, "deps/jason/mix.exs", "changed\n")
      assert read(root, "deps/jason/mix.exs") == "jason"
    end
  end
end
