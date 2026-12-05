defmodule Factory.Queue.IntegrationTest do
  @moduledoc """
  The integration bench: a worktree with a detached head where the commits of several tasks are
  chained without their branches being moved. Real git, no model.
  """

  use Factory.DataCase, async: false

  @moduletag :capture_log

  alias Factory.Projects.Project
  alias Factory.Publishing.Worktree
  alias Factory.Queue.Inheritance
  alias Factory.Queue.Integration
  alias Factory.Queue.Workspace
  alias Factory.Tasks.Task, as: TaskSchema
  alias Factory.Tools.Command

  defp unique, do: System.unique_integer([:positive])
  defp git(root, args), do: Command.run(root, "git", args)

  defp git!(root, args) do
    {:ok, %{code: 0, stdout: out}} = git(root, args)
    String.trim(out)
  end

  # The checkout may turn line endings (autocrlf): compare words, not bytes.
  defp lines(path), do: path |> File.read!() |> String.split()

  defp write(root, path, content) do
    absolute = Path.join(root, path)
    File.mkdir_p!(Path.dirname(absolute))
    File.write!(absolute, content)
  end

  setup do
    base = Path.join(System.tmp_dir!(), "int-wt-#{unique()}")
    root = Path.join(System.tmp_dir!(), "int-root-#{unique()}")
    File.mkdir_p!(base)
    File.mkdir_p!(root)

    on_exit(fn ->
      File.rm_rf(base)
      File.rm_rf(root)
    end)

    git!(root, ["init", "-b", "main"])
    git!(root, ["config", "user.email", "factory@test.local"])
    git!(root, ["config", "user.name", "Factory Test"])
    write(root, "shared.txt", "base")
    git!(root, ["add", "-A"])
    git!(root, ["commit", "-m", "initial"])

    project =
      %Project{} |> Project.changeset(%{name: "int-#{unique()}", path: root}) |> Repo.insert!()

    wt_opts = [base: base, free_mb: fn _ -> {:ok, 100_000} end, discard: :sync]
    %{root: root, base: base, project: project, wt_opts: wt_opts}
  end

  # A branch `task/<code>` with one commit that writes `file`.
  defp branch!(root, base, code, file, content) do
    tree = Path.join(base, "tree-#{code}")
    git!(root, ["worktree", "add", "-b", "task/" <> code, tree, "main"])
    write(tree, file, content)
    git!(tree, ["add", "-A"])
    git!(tree, ["commit", "-m", "#{code}: #{file}"])
    git!(root, ["rev-parse", "task/" <> code])
  end

  # A branch `task/<code>` with one commit that writes every `path => content` of `files`.
  defp branch_with!(root, base, code, files) do
    tree = Path.join(base, "tree-#{code}")
    git!(root, ["worktree", "add", "-b", "task/" <> code, tree, "main"])
    Enum.each(files, fn {path, content} -> write(tree, path, content) end)
    git!(tree, ["add", "-A"])
    git!(tree, ["commit", "-m", "#{code}: #{Enum.join(Map.keys(files), ", ")}"])
    git!(root, ["rev-parse", "task/" <> code])
  end

  test "chains the commits of several tasks without moving their branches",
       %{root: root, base: base, project: project, wt_opts: wt_opts} do
    tip_a = branch!(root, base, "T-001", "a.txt", "a")
    tip_b = branch!(root, base, "T-002", "b.txt", "b")

    assert {:ok, bench, head} = Integration.start(root, project.id, wt_opts)
    assert bench == Integration.bench_path(project.id, wt_opts)

    assert {:ok, %{chained: [one, two], conflicts: [], top: top}} =
             Integration.chain(bench, root, head, ["T-001", "T-002"])

    assert [one.count, two.count] == [1, 1]
    assert two.commit == top
    assert git!(bench, ["log", "--pretty=%s", "-3"]) == "T-002: b.txt\nT-001: a.txt\ninitial"
    assert File.read!(Path.join(bench, "b.txt")) == "b"

    # The branches stay where they were.
    assert git!(root, ["rev-parse", "task/T-001"]) == tip_a
    assert git!(root, ["rev-parse", "task/T-002"]) == tip_b
  end

  test "a task that conflicts only with its neighbour is deferred, unjudged, and the chain goes on",
       %{root: root, base: base, project: project, wt_opts: wt_opts} do
    branch!(root, base, "T-001", "shared.txt", "from-1")
    branch!(root, base, "T-002", "shared.txt", "from-2")
    branch!(root, base, "T-003", "c.txt", "c")

    {:ok, bench, head} = Integration.start(root, project.id, wt_opts)

    assert {:ok, %{chained: [first, last], conflicts: [], deferred: [deferred]}} =
             Integration.chain(bench, root, head, ["T-001", "T-002", "T-003"])

    assert [first.code, last.code] == ["T-001", "T-003"]
    assert deferred == %{code: "T-002", files: ["shared.txt"]}
    assert File.read!(Path.join(bench, "shared.txt")) == "from-1"
    assert git!(bench, ["status", "--porcelain"]) == ""
  end

  test "a task that conflicts with the main itself is a conflict, with the files of that attempt",
       %{root: root, base: base, project: project, wt_opts: wt_opts} do
    branch!(root, base, "T-001", "a.txt", "a")
    branch!(root, base, "T-002", "shared.txt", "from-2")
    branch!(root, base, "T-003", "c.txt", "c")
    write(root, "shared.txt", "moved on the main")
    git!(root, ["commit", "-am", "main moves"])

    {:ok, bench, head} = Integration.start(root, project.id, wt_opts)

    assert {:ok, %{chained: [first, last], conflicts: [conflict], deferred: []}} =
             Integration.chain(bench, root, head, ["T-001", "T-002", "T-003"])

    assert [first.code, last.code] == ["T-001", "T-003"]
    assert conflict == %{code: "T-002", files: ["shared.txt"]}
    assert File.read!(Path.join(bench, "shared.txt")) == "moved on the main"
  end

  test "a conflict only in a lockfile keeps the version underneath and the chain goes on",
       %{root: root, base: base, project: project, wt_opts: wt_opts} do
    write(root, "app/package-lock.json", "one\ntwo\nthree\n")
    git!(root, ["add", "-A"])
    git!(root, ["commit", "-m", "lockfile"])

    branch_with!(root, base, "T-001", %{
      "app/package-lock.json" => "one\nfrom-1\nthree\n",
      "a.txt" => "a"
    })

    branch_with!(root, base, "T-002", %{
      "app/package-lock.json" => "one\nfrom-2\nthree\n",
      "b.txt" => "b"
    })

    {:ok, bench, head} = Integration.start(root, project.id, wt_opts)

    assert {:ok, %{chained: [one, two], conflicts: [], deferred: [], top: top}} =
             Integration.chain(bench, root, head, ["T-001", "T-002"])

    assert [one.count, two.count] == [1, 1]
    assert two.commit == top
    assert lines(Path.join(bench, "app/package-lock.json")) == ["one", "from-1", "three"]
    assert File.read!(Path.join(bench, "b.txt")) == "b"
  end

  test "every start puts the bench back on the main and drops what is untracked",
       %{root: root, base: base, project: project, wt_opts: wt_opts} do
    branch!(root, base, "T-001", "a.txt", "a")
    {:ok, bench, head} = Integration.start(root, project.id, wt_opts)
    {:ok, _} = Integration.chain(bench, root, head, ["T-001"])
    write(bench, "junk.txt", "junk")

    assert {:ok, ^bench, ^head} = Integration.start(root, project.id, wt_opts)
    assert git!(bench, ["rev-parse", "HEAD"]) == head
    refute File.exists?(Path.join(bench, "a.txt"))
    refute File.exists?(Path.join(bench, "junk.txt"))
  end

  test "landed? sees a rebased copy and refuses a branch with nothing of its own",
       %{root: root, base: base, project: project, wt_opts: wt_opts} do
    branch!(root, base, "T-001", "a.txt", "a")
    branch!(root, base, "T-002", "b.txt", "b")
    git!(root, ["branch", "task/T-003", "main"])
    refute Integration.landed?(root, "T-001")

    # T-2 lands as a rebased copy (T-1 goes first), T-1 as the very same commits.
    {:ok, bench, head} = Integration.start(root, project.id, wt_opts)
    %{top: top, first: first} = land_two!(root, bench, head)

    # On the main, and the gate has not recorded them yet: not integrated.
    refute Integration.landed?(root, "T-001")
    refute Integration.landed?(root, "T-002")

    :ok = Integration.record(root, "T-001", head, first)
    :ok = Integration.record(root, "T-002", first, top)

    assert Integration.landed?(root, "T-001")
    assert Integration.landed?(root, "T-002")
    refute Integration.landed?(root, "T-003")
  end

  # T-001 and T-002 chained on the bench and the main fast-forwarded to the top, as the lot does.
  defp land_two!(root, bench, head) do
    {:ok, %{top: top, chained: [%{commit: first}, _second]}} =
      Integration.chain(bench, root, head, ["T-001", "T-002"])

    git!(root, ["merge", "--ff-only", top])
    %{top: top, first: first}
  end

  # R-W10: in `:shared` the builder commits straight to the main, with no branch and no record of
  # the gate. The branch the first `:worktree` verifier creates there is level with the main.
  test "landed? refuses work built in the shared tree: on the main, and the gate never recorded it",
       %{root: root} do
    write(root, "a.txt", "a")
    git!(root, ["add", "-A"])
    git!(root, ["commit", "-m", "T-020: a.txt"])
    git!(root, ["branch", "task/T-020", "main"])

    refute Integration.landed?(root, "T-020")
  end

  test "landed? refuses a task with a commit on the main after its record, or a record off the main",
       %{root: root, base: base, project: project, wt_opts: wt_opts} do
    branch!(root, base, "T-001", "a.txt", "a")
    branch!(root, base, "T-002", "b.txt", "b")
    {:ok, bench, head} = Integration.start(root, project.id, wt_opts)
    %{top: top, first: first} = land_two!(root, bench, head)
    :ok = Integration.record(root, "T-001", head, first)
    :ok = Integration.record(root, "T-002", first, top)

    # A fix committed in the shared tree, after the gate recorded the task.
    write(root, "a.txt", "a, fixed late")
    git!(root, ["commit", "-am", "T-001: late fix"])

    refute Integration.landed?(root, "T-001")
    assert Integration.landed?(root, "T-002")

    aside = git!(root, ["commit-tree", "main^{tree}", "-p", top, "-m", "aside"])
    :ok = Integration.record(root, "T-002", first, aside)

    refute Integration.landed?(root, "T-002")
  end

  # Two substitutes of one replanned task each start from their own copy of the work the original
  # left (`Factory.Queue.Inheritance`): the same patch, twice. The plain rebase drops the copy the
  # main already holds; the chain has to do the same.
  describe "a copy of work the main already holds" do
    @inherited %{"lib/a.ex" => "a1\na2\na3\n", "lib/b.ex" => "b1\nb2\nb3\n"}

    defp amend!(base, code, file, content) do
      tree = Path.join(base, "tree-#{code}")
      write(tree, file, content)
      git!(tree, ["commit", "-am", "#{code}: fix #{file}"])
    end

    # A substitute of `T-010` as the worker makes it: a tree on the main that adopts the work the
    # original left (`Inheritance.adopt/4` writes the commit, with its real subject).
    defp substitute!(root, base, code) do
      if git!(root, ["branch", "--list", "task/T-010"]) == "",
        do: branch_with!(root, base, "T-010", @inherited)

      tree = Path.join(base, "tree-#{code}")
      git!(root, ["worktree", "add", "-b", "task/" <> code, tree, "main"])
      assert {:adopted, _files} = Inheritance.adopt(root, tree, code, "T-010")
      tree
    end

    test "is not the landing of the substitute that carries it: only its sibling's code is on the main",
         %{root: root, base: base} do
      substitute!(root, base, "T-010a")
      substitute!(root, base, "T-010b")
      amend!(base, "T-010a", "lib/a.ex", "a1
a2 fixed by T-010a
a3
")
      from = git!(root, ["rev-parse", "main"])
      git!(root, ["merge", "--ff-only", "task/T-010a"])
      :ok = Integration.record(root, "T-010a", from, git!(root, ["rev-parse", "main"]))

      # The copy of T-010b is a patch the main holds, under the code of T-010a.
      assert git!(root, ["cherry", "main", "task/T-010b"]) =~ ~r/^- \S+$/
      refute Integration.landed?(root, "T-010b")
      assert Integration.landed?(root, "T-010a")
    end

    # T-010a and T-010b adopt the same work; T-010a fixes a file of it, the main receives it at
    # the verifier's gate (`record/4`), and then the reviewer refuses it (`undo/3`).
    defp refused_first!(root, base) do
      tree_a = substitute!(root, base, "T-010a")
      substitute!(root, base, "T-010b")
      amend!(base, "T-010a", "lib/a.ex", "a1\na2 fixed by T-010a\na3\n")
      from = git!(root, ["rev-parse", "main"])
      git!(root, ["merge", "--ff-only", "task/T-010a"])
      to = git!(root, ["rev-parse", "main"])
      :ok = Integration.record(root, "T-010a", from, to)

      assert {:ok, undone} = Integration.undo(root, tree_a, "T-010a")
      Map.put(undone, :to, to)
    end

    defp at(root, commit, path),
      do: root |> git!(["show", commit <> ":" <> path]) |> String.split()

    test "stays on the main when the substitute that took it there is refused: only its own work goes",
         %{root: root, base: base} do
      %{revert: revert, base: reapplied, range: range, to: to} = refused_first!(root, base)

      assert at(root, revert, "lib/a.ex") == ~w(a1 a2 a3)
      assert at(root, revert, "lib/b.ex") == ~w(b1 b2 b3)
      assert at(root, reapplied, "lib/a.ex") == ~w(a1 a2 fixed by T-010a a3)

      # The range undone starts after the commit of the inheritance.
      inheritance = git!(root, ["rev-parse", "--short", to <> "~1"])
      assert range == inheritance <> ".." <> git!(root, ["rev-parse", "--short", to])
    end

    test "is still under the sibling in flight after the refusal: its own commit chains with no conflict",
         %{root: root, base: base, project: project, wt_opts: wt_opts} do
      %{revert: revert} = refused_first!(root, base)
      git!(root, ["merge", "--ff-only", revert])
      amend!(base, "T-010b", "lib/a.ex", "a1\na2\na3 fixed by T-010b\n")

      {:ok, bench, head} = Integration.start(root, project.id, wt_opts)

      assert {:ok, %{chained: [second], conflicts: [], deferred: []}} =
               Integration.chain(bench, root, head, ["T-010b"])

      assert second.count == 1
      assert lines(Path.join(bench, "lib/a.ex")) == ~w(a1 a2 a3 fixed by T-010b)
      assert lines(Path.join(bench, "lib/b.ex")) == ~w(b1 b2 b3)
    end

    test "is all a refused substitute brought: there is nothing of it to undo and the main stays",
         %{root: root, base: base} do
      tree_a = substitute!(root, base, "T-010a")
      from = git!(root, ["rev-parse", "main"])
      git!(root, ["merge", "--ff-only", "task/T-010a"])
      to = git!(root, ["rev-parse", "main"])
      :ok = Integration.record(root, "T-010a", from, to)

      assert Integration.undo(root, tree_a, "T-010a") == :none

      assert git!(root, ["rev-parse", "main"]) == to
      assert git!(tree_a, ["rev-parse", "HEAD"]) == to
      assert at(root, "main", "lib/a.ex") == ~w(a1 a2 a3)
      assert at(root, "main", "lib/b.ex") == ~w(b1 b2 b3)
    end

    test "drops out of the chain when the first substitute landed and changed a file of it",
         %{root: root, base: base, project: project, wt_opts: wt_opts} do
      branch_with!(root, base, "T-010a", @inherited)
      branch_with!(root, base, "T-010b", @inherited)
      amend!(base, "T-010a", "lib/a.ex", "a1\na2 fixed by T-010a\na3\n")
      amend!(base, "T-010b", "lib/b.ex", "b1\nb2 fixed by T-010b\nb3\n")
      git!(root, ["merge", "--ff-only", "task/T-010a"])

      {:ok, bench, head} = Integration.start(root, project.id, wt_opts)

      assert {:ok, %{chained: [second], conflicts: [], deferred: []}} =
               Integration.chain(bench, root, head, ["T-010b"])

      assert second.count == 1
      assert lines(Path.join(bench, "lib/a.ex")) == ~w(a1 a2 fixed by T-010a a3)
      assert lines(Path.join(bench, "lib/b.ex")) == ~w(b1 b2 fixed by T-010b b3)
    end

    test "drops out of the chain behind the other substitute of the same lot, with no deferral",
         %{root: root, base: base, project: project, wt_opts: wt_opts} do
      branch_with!(root, base, "T-010a", @inherited)
      branch_with!(root, base, "T-010b", @inherited)
      amend!(base, "T-010a", "lib/a.ex", "a1\na2 fixed by T-010a\na3\n")
      amend!(base, "T-010b", "lib/b.ex", "b1\nb2 fixed by T-010b\nb3\n")

      {:ok, bench, head} = Integration.start(root, project.id, wt_opts)

      assert {:ok, %{chained: [first, second], conflicts: [], deferred: [], top: top}} =
               Integration.chain(bench, root, head, ["T-010a", "T-010b"])

      assert [first.count, second.count] == [2, 1]
      assert second.commit == top
      assert lines(Path.join(bench, "lib/a.ex")) == ~w(a1 a2 fixed by T-010a a3)
      assert lines(Path.join(bench, "lib/b.ex")) == ~w(b1 b2 fixed by T-010b b3)
    end
  end

  test "undo takes back the whole range of a task that inherited nothing, its first commit included",
       %{root: root, base: base} do
    branch!(root, base, "T-001", "a.txt", "a")
    tree = Path.join(base, "tree-T-001")
    write(tree, "b.txt", "b")
    git!(tree, ["add", "-A"])
    git!(tree, ["commit", "-m", "T-001: b.txt"])
    from = git!(root, ["rev-parse", "main"])
    git!(root, ["merge", "--ff-only", "task/T-001"])
    to = git!(root, ["rev-parse", "main"])
    :ok = Integration.record(root, "T-001", from, to)

    assert {:ok, %{revert: revert, base: reapplied, range: range}} =
             Integration.undo(root, tree, "T-001")

    assert git!(root, ["ls-tree", "-r", "--name-only", revert]) == "shared.txt"
    assert git!(root, ["ls-tree", "-r", "--name-only", reapplied]) == "a.txt\nb.txt\nshared.txt"

    assert range ==
             git!(root, ["rev-parse", "--short", from]) <>
               ".." <> git!(root, ["rev-parse", "--short", to])
  end

  describe "the bench and the sweep" do
    test "it is not a task worktree and goes away with the last non-terminal task",
         %{root: root, project: project, wt_opts: wt_opts} do
      task =
        %TaskSchema{}
        |> TaskSchema.changeset(%{
          project_id: project.id,
          code: "T-001",
          title: "t",
          status: :in_testing
        })
        |> Repo.insert!()

      {:ok, bench, _head} = Integration.start(root, project.id, wt_opts)
      assert File.dir?(bench)
      assert Workspace.live(project) == []

      sweep_opts = [isolation: :worktree, worktree_base: wt_opts[:base], discard: :sync]
      Workspace.sweep(project, sweep_opts)
      assert File.dir?(bench)

      Repo.update_all(from(t in TaskSchema, where: t.id == ^task.id), set: [status: :done])
      Workspace.sweep(project, sweep_opts)

      refute File.exists?(bench)
      assert {:ok, [_main]} = Worktree.list(root)
    end
  end
end
