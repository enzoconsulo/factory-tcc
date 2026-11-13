defmodule Factory.Queue.SweepTest do
  @moduledoc """
  `Factory.Queue.Workspace.sweep/2`: every task worktree has an owner and none outlives it.
  A task that stopped (`done`, `cancelled`, `blocked`, or gone) loses its directory; its loose
  work is committed on ITS OWN branch first; the branch goes away only when the task is `done`.
  """

  use Factory.DataCase, async: false

  import ExUnit.CaptureLog

  alias Factory.Projects.Project
  alias Factory.Publishing.Worktree
  alias Factory.Queue.ProjectGate
  alias Factory.Queue.Setup
  alias Factory.Queue.Workspace
  alias Factory.Tasks.Area
  alias Factory.Tasks.Task, as: TaskSchema
  alias Factory.Tools.Command

  # "The sweep does not wait for the discard" is proven by the order (the sweep is back while the
  # discard still waits for the `:go` the test sends afterwards), not by the sweep's own time: under
  # load the sweep's dozen git commands took 2.7-10.8 s (26 runs of the three R-CI11 tests, 12
  # repeats each, with `mix test test/factory/queue` and then also `test/factory/autopilot
  # test/factory/publishing` running beside them in the same partition on Windows), past the old
  # 3 s bound. The background discard showed up 1-93 ms after the sweep returned and was over
  # 23-174 ms after the `:go`: 3x the worst is 0.52 s, the old 1 s bound is kept above it.
  @background_ms 1_000
  # How long the held discard waits for `:go`: far above `@background_ms`, and what a sweep that
  # ran the discard itself would take to come back (with the discard over).
  @hold_ms 10_000

  setup do
    base = Path.join(System.tmp_dir!(), "sweep-#{System.unique_integer([:positive])}")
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

    project =
      %Project{}
      |> Project.changeset(%{name: "sweep-#{System.unique_integer([:positive])}", path: root})
      |> Repo.insert!()

    opts = [
      isolation: :worktree,
      worktree_base: wt,
      free_mb: fn _ -> {:ok, 100_000} end,
      gate_attempts: 2,
      gate_sleep_ms: 5
    ]

    %{root: root, wt: wt, project: project, opts: opts}
  end

  defp git!(dir, args) do
    {:ok, %{code: 0, stdout: out}} = Command.run(dir, "git", args)
    String.trim(out)
  end

  defp write(root, path, content) do
    absolute = Path.join(root, path)
    File.mkdir_p!(Path.dirname(absolute))
    File.write!(absolute, content)
  end

  defp task!(project, code, status, area \\ "lib/loose.ex") do
    task =
      Repo.insert!(%TaskSchema{project_id: project.id, code: code, title: "t", status: status})

    %Area{} |> Area.changeset(%{task_id: task.id, path: area}) |> Repo.insert!()
    task
  end

  defp tree_of(project, task, opts) do
    {:ok, %{root: tree}} =
      Workspace.for_task(%{code: task.code, project: project}, :builder, opts)

    tree
  end

  defp leftovers(dir),
    do: dir |> File.ls!() |> Enum.filter(&String.contains?(&1, ".removing-"))

  # Waits for a condition the background deletion makes true, with a deadline.
  defp eventually(condition, deadline_ms \\ 5_000) do
    cond do
      condition.() ->
        true

      deadline_ms <= 0 ->
        false

      true ->
        Process.sleep(20)
        eventually(condition, deadline_ms - 20)
    end
  end

  defp branches(root), do: git!(root, ["branch", "--list", "task/*"])
  defp only_main?(root), do: match?({:ok, [_]}, Worktree.list(root))

  test "done: the directory and the branch go away", ctx do
    %{root: root, project: project, opts: opts} = ctx
    task = task!(project, "T-1", :in_progress)
    tree = tree_of(project, task, opts)
    refute only_main?(root)

    Repo.update!(Ecto.Changeset.change(task, status: :done))
    Workspace.sweep(project, opts)

    refute File.dir?(tree)
    assert branches(root) == ""
    assert only_main?(root)
  end

  test "an unregistered leftover of a done task is cleared; one of a live task stays", ctx do
    %{project: project, wt: wt, opts: opts} = ctx
    task!(project, "T-8", :done)
    task!(project, "T-9", :in_progress)
    done_dir = Worktree.path(project.id, "T-8", base: wt)
    live_dir = Worktree.path(project.id, "T-9", base: wt)
    write(done_dir, "stale.txt", "x")
    write(live_dir, "stale.txt", "x")

    Workspace.sweep(project, opts)

    refute File.exists?(done_dir)
    assert File.exists?(Path.join(live_dir, "stale.txt"))
    assert eventually(fn -> leftovers(Path.dirname(done_dir)) == [] end)
  end

  test "cancelled with loose work: committed on its branch, directory gone, branch kept", ctx do
    %{root: root, project: project, opts: opts} = ctx
    task = task!(project, "T-2", :in_progress)
    tree = tree_of(project, task, opts)
    write(tree, "lib/loose.ex", "loose\n")

    Repo.update!(Ecto.Changeset.change(task, status: :cancelled))
    Workspace.sweep(project, opts)

    refute File.dir?(tree)
    assert branches(root) =~ "task/T-2"
    assert git!(root, ["show", "task/T-2:lib/loose.ex"]) == "loose"
    assert git!(root, ["log", "-1", "--pretty=%s", "task/T-2"]) =~ "T-2"
  end

  test "blocked: the same as cancelled", ctx do
    %{root: root, project: project, opts: opts} = ctx
    task = task!(project, "T-3", :in_progress, "lib/half.ex")
    tree = tree_of(project, task, opts)
    write(tree, "lib/half.ex", "half\n")

    Repo.update!(Ecto.Changeset.change(task, status: :blocked))
    Workspace.sweep(project, opts)

    refute File.dir?(tree)
    assert git!(root, ["show", "task/T-3:lib/half.ex"]) == "half"
  end

  test "a live task keeps its worktree untouched", ctx do
    %{root: root, project: project, opts: opts} = ctx
    task = task!(project, "T-4", :in_progress)
    tree = tree_of(project, task, opts)
    write(tree, "lib/wip.ex", "wip\n")

    Workspace.sweep(project, opts)

    assert File.read!(Path.join(tree, "lib/wip.ex")) == "wip\n"
    assert branches(root) =~ "task/T-4"
    refute only_main?(root)
  end

  test "a live worktree of another repository at the same base and id is left alone", ctx do
    %{root: root, project: project, wt: wt, opts: opts} = ctx
    other = Path.join(Path.dirname(root), "other")
    File.mkdir_p!(other)
    git!(other, ["init", "-b", "main"])
    git!(other, ["config", "user.email", "factory@test.local"])
    git!(other, ["config", "user.name", "Factory Test"])
    write(other, "b.txt", "b\n")
    git!(other, ["add", "-A"])
    git!(other, ["commit", "-m", "initial"])

    {:ok, theirs} =
      Worktree.ensure(other, project.id, "T-005", base: wt, free_mb: fn _ -> :unknown end)

    write(theirs, "loose.txt", "work in flight\n")

    log = capture_log(fn -> Workspace.sweep(project, [{:discard, :sync} | opts]) end)

    assert File.read!(Path.join(theirs, "loose.txt")) == "work in flight\n"
    assert leftovers(Path.dirname(theirs)) == []
    assert log =~ "another repository"
  end

  test "a task that no longer exists: the directory goes, the branch stays", ctx do
    %{root: root, project: project, opts: opts} = ctx
    tree = tree_of(project, %{code: "T-9"}, opts)

    Workspace.sweep(project, opts)

    refute File.dir?(tree)
    assert branches(root) =~ "task/T-9"
  end

  test "a directory deleted from outside is pruned", ctx do
    %{root: root, project: project, opts: opts} = ctx
    task = task!(project, "T-5", :in_progress)
    tree = tree_of(project, task, opts)
    File.rm_rf!(tree)

    Repo.update!(Ecto.Changeset.change(task, status: :done))
    Workspace.sweep(project, opts)

    assert only_main?(root)
    assert branches(root) == ""
  end

  test "running twice changes nothing more", ctx do
    %{project: project, opts: opts} = ctx
    task = task!(project, "T-6", :in_progress)
    tree_of(project, task, opts)
    Repo.update!(Ecto.Changeset.change(task, status: :cancelled))

    assert [_] = Workspace.sweep(project, opts)
    assert [] = Workspace.sweep(project, opts)
  end

  describe "the portão exclusivo é de segundos" do
    test "a removed directory leaves no *.removing-* behind, and orphans are swept", ctx do
      %{root: root, project: project, opts: opts, wt: wt} = ctx
      task = task!(project, "T-20", :in_progress)
      tree = tree_of(project, task, opts)
      write(tree, "node_modules/a/b/c.js", "x
")

      orphan = Path.join([wt, to_string(project.id), "T-7.removing-9"])
      write(orphan, "node_modules/z.js", "z
")

      Repo.update!(Ecto.Changeset.change(task, status: :done))
      assert [_] = Workspace.sweep(project, opts)

      refute File.exists?(tree)
      assert only_main?(root)
      assert eventually(fn -> not File.exists?(orphan) end)
      assert eventually(fn -> leftovers(Path.join(wt, to_string(project.id))) == [] end)
    end

    test "the directory is deleted in the background, by another process", ctx do
      %{project: project, opts: opts, wt: wt} = ctx
      task = task!(project, "T-22", :in_progress)
      tree = tree_of(project, task, opts)
      write(tree, "node_modules/a.js", "x")
      Repo.update!(Ecto.Changeset.change(task, status: :done))
      test = self()

      # The discard waits for `:go`, which the test sends only once the sweep is back: a sweep
      # that waited for it would come back after the hold, with the discard over.
      slow = fn path ->
        send(test, {:discarding, self(), path})

        receive do
          :go -> send(test, {:discarded, Worktree.discard(path)})
        after
          @hold_ms -> send(test, {:discarded, :timeout})
        end
      end

      assert [_] = Workspace.sweep(project, [{:discard_fun, slow} | opts])

      assert_receive {:discarding, pid, path}, @background_ms
      refute_received {:discarded, _}
      assert pid != self()
      assert Process.alive?(pid)
      assert path =~ ".removing-"
      assert File.dir?(path)

      send(pid, :go)
      assert_receive {:discarded, :ok}, @background_ms
      assert leftovers(Path.join(wt, to_string(project.id))) == []
    end

    test "one background discard per project: later sweeps ask for ONE more round", ctx do
      %{project: project, opts: opts, wt: wt} = ctx
      dir = Path.join(wt, to_string(project.id))
      first = Path.join(dir, "T-30.removing-1")
      write(first, "node_modules/a.js", "a")
      test = self()

      held = fn path ->
        send(test, {:discarding, self(), path})

        receive do
          :go -> Worktree.discard(path)
        after
          # longer than three sweeps on Windows (a dozen git commands each)
          60_000 -> :timeout
        end
      end

      sweep = fn -> Workspace.sweep(project, [{:discard_fun, held} | opts]) end
      sweep.()
      assert_receive {:discarding, pid, path}, 2_000
      assert Path.basename(path) == Path.basename(first)
      sweep.()
      sweep.()
      refute_receive {:discarding, _, _}, 300

      second = Path.join(dir, "T-31.removing-2")
      write(second, "b.txt", "b")
      send(pid, :go)

      assert_receive {:discarding, ^pid, path}, 2_000
      assert Path.basename(path) == Path.basename(second)
      send(pid, :go)
      refute_receive {:discarding, _, _}, 300
      assert eventually(fn -> leftovers(dir) == [] end)
    end

    test "a request that reaches the running discard after its last read is not lost", ctx do
      %{project: project, opts: opts, wt: wt} = ctx
      dir = Path.join(wt, to_string(project.id))
      leftover = Path.join(dir, "T-32.removing-3")
      write(leftover, "c.txt", "c")
      test = self()

      name = Workspace.discard_name(project.id, Workspace.worktree_opts(opts))

      # A discard in progress that already read its mailbox for the last time: it holds the name,
      # lets the request land, then releases the name and ends WITHOUT another round.
      holder =
        spawn(fn ->
          receive do
            _request -> send(test, :request_landed)
          end

          :global.unregister_name(name)
        end)

      assert :yes = :global.register_name(name, holder)

      Workspace.sweep(project, opts)
      assert_receive :request_landed, 5_000
      assert eventually(fn -> not Process.alive?(holder) end)

      # The request that landed too late is redone by its requester, which became the holder.
      assert eventually(fn -> leftovers(dir) == [] end)
      assert eventually(fn -> :global.whereis_name(name) == :undefined end)
    end

    test "a sweep does not wait for a busy gate", ctx do
      %{root: root, project: project, opts: opts} = ctx
      start_supervised!({ProjectGate, name: :sweep_gate})
      task = task!(project, "T-21", :in_progress)
      tree = tree_of(project, task, opts)
      Repo.update!(Ecto.Changeset.change(task, status: :done))

      test = self()

      holder =
        spawn_link(fn ->
          :ok = ProjectGate.enter(project.id, :exclusive, server: :sweep_gate)
          send(test, :held)

          receive do
            :release -> :ok
          end
        end)

      assert_receive :held

      busy =
        opts
        |> Keyword.drop([:gate_attempts, :gate_sleep_ms])
        |> Keyword.put(:gate_opts, server: :sweep_gate)

      {micros, result} = :timer.tc(fn -> Workspace.sweep(project, busy) end)

      assert result == []
      assert micros < 1_000_000
      assert File.dir?(tree)
      refute only_main?(root)
      send(holder, :release)
    end

    test "busy: :defer redoes a sweep that found the gate busy once the gate is free", ctx do
      %{root: root, project: project, opts: opts} = ctx
      start_supervised!({ProjectGate, name: :sweep_gate})
      task = task!(project, "T-23", :in_progress)
      tree = tree_of(project, task, opts)
      test = self()

      # The sweep holding the gate read the task while it was still running.
      holder =
        spawn_link(fn ->
          :ok = ProjectGate.enter(project.id, :exclusive, server: :sweep_gate)
          send(test, :held)

          receive do
            :release -> ProjectGate.leave(project.id, server: :sweep_gate)
          end
        end)

      assert_receive :held
      Repo.update!(Ecto.Changeset.change(task, status: :done))

      deferred =
        opts
        |> Keyword.drop([:gate_attempts, :gate_sleep_ms])
        |> Keyword.merge(gate_opts: [server: :sweep_gate], busy: :defer)

      {micros, result} = :timer.tc(fn -> Workspace.sweep(project, deferred) end)

      assert result == []
      assert micros < 1_000_000
      assert File.dir?(tree)

      send(holder, :release)
      assert eventually(fn -> only_main?(root) end, 15_000)
      assert eventually(fn -> not File.exists?(tree) end)
      # the deferred sweep left the gate and ended before the gate server stops with the test
      name = Workspace.sweep_name(project.id, Workspace.worktree_opts(opts))
      assert eventually(fn -> :global.whereis_name(name) == :undefined end)
    end

    test "a done task whose branch is not in the main keeps the branch", ctx do
      %{root: root, project: project, opts: opts} = ctx
      task = task!(project, "T-22", :in_progress)
      tree = tree_of(project, task, opts)
      write(tree, "lib/unmerged.ex", "unmerged
")
      git!(tree, ["add", "-A"])
      git!(tree, ["commit", "-m", "work not integrated"])
      head = git!(tree, ["rev-parse", "HEAD"])

      Repo.update!(Ecto.Changeset.change(task, status: :done))
      assert [%{code: "T-22", branch: :kept}] = Workspace.sweep(project, opts)

      refute File.dir?(tree)
      assert branches(root) =~ "task/T-22"
      assert git!(root, ["rev-parse", "task/T-22"]) == head
    end

    test "a task gone from the database: loose work is committed on its branch", ctx do
      %{root: root, project: project, opts: opts} = ctx
      tree = tree_of(project, %{code: "T-23"}, opts)
      write(tree, "anything.txt", "loose
")

      Workspace.sweep(project, opts)

      refute File.dir?(tree)
      assert git!(root, ["show", "task/T-23:anything.txt"]) == "loose"
    end
  end

  test "shared: a no-op that does not even call git", %{project: project} do
    broken = %{
      project
      | path: Path.join(System.tmp_dir!(), "does-not-exist-#{:rand.uniform(99)}")
    }

    assert [] = Workspace.sweep(broken, isolation: :shared)
  end

  # FAB-503.5: a dependency store (`_deps/<lock_digest>`, `Factory.Queue.Setup`) lives as long as a
  # worktree uses it, and the one of the main's lockfile stays for the next dispatch.
  test "8. a store no live worktree uses goes away; the one of the main's lockfile stays", ctx do
    %{root: root, project: project, wt: wt, opts: opts} = ctx
    write(root, ".gitignore", "node_modules/
")
    write(root, "package.json", ~s({"name": "x"}
))
    write(root, "package-lock.json", ~s({"lockfileVersion": 3}
))
    git!(root, ["add", "-A"])
    git!(root, ["commit", "-m", "node project"])

    opts = [setup_runner: fn _, _, _ -> {:ok, %{code: 0, stdout: ""}} end] ++ opts
    tree = tree_of(project, task!(project, "T-1", :in_progress), opts)
    write(tree, "package-lock.json", ~s({"lockfileVersion": 3, "packages": {"a": {}}}
))
    git!(tree, ["commit", "-am", "T-1: a new dependency"])

    main_digest = Setup.lock_digest(root)
    live_digest = Setup.lock_digest(tree)
    assert main_digest != live_digest

    trees_dir = Path.join(wt, to_string(project.id))
    stores = Path.join(trees_dir, "_deps")

    for digest <- [main_digest, live_digest, "0ld"],
        do: write(Path.join(stores, digest), "node_modules/pkg/index.js", "x
")

    Workspace.sweep(project, [discard: :sync] ++ opts)

    assert Enum.sort(File.ls!(stores)) == Enum.sort([main_digest, live_digest])
    assert leftovers(trees_dir) == []
    assert File.dir?(tree)
  end
end
