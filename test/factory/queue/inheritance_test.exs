defmodule Factory.Queue.InheritanceTest do
  @moduledoc """
  `Factory.Queue.Inheritance`: what a substitute takes from the work its replanned original left
  (R-Z29, FAB-407.5). A file of the original that is in the areas of a sibling substitute (and not
  in the substitute's own) stays on `task/<origin>` for the sibling. Real git, no model.
  """

  use Factory.DataCase, async: false

  @moduletag :capture_log

  alias Factory.Projects.Project
  alias Factory.Queue.Inheritance
  alias Factory.Queue.Integration
  alias Factory.Queue.Workspace
  alias Factory.Tasks.Task, as: TaskSchema
  alias Factory.Tools.Command

  # The original changed a file of A's area, one of C's area and one of nobody's.
  @left %{"a/x.ex" => "x\n", "c/y_test.exs" => "y\n", "shared/z.ex" => "z\n"}

  defp unique, do: System.unique_integer([:positive])

  defp git!(dir, args) do
    {:ok, %{code: 0, stdout: out}} = Command.run(dir, "git", args)
    String.trim(out)
  end

  defp write(root, path, content) do
    absolute = Path.join(root, path)
    File.mkdir_p!(Path.dirname(absolute))
    File.write!(absolute, content)
  end

  defp has?(tree, path), do: File.exists?(Path.join(tree, path))

  setup do
    base = Path.join(System.tmp_dir!(), "inh-#{unique()}")
    root = Path.join(base, "repo")
    File.mkdir_p!(root)
    on_exit(fn -> File.rm_rf(base) end)

    git!(root, ["init", "-b", "main"])
    git!(root, ["config", "user.email", "factory@test.local"])
    git!(root, ["config", "user.name", "Factory Test"])
    write(root, "README.md", "hello\n")
    git!(root, ["add", "-A"])
    git!(root, ["commit", "-m", "initial"])
    %{root: root, base: base}
  end

  # `task/T-002` with one commit that writes `files`; then the main moves.
  defp original!(%{root: root, base: base}, files \\ @left) do
    tree = Path.join(base, "tree-T-002")
    git!(root, ["worktree", "add", "-b", "task/T-002", tree, "main"])
    Enum.each(files, fn {path, content} -> write(tree, path, content) end)
    git!(tree, ["add", "-A"])
    git!(tree, ["commit", "-m", "T-002: the work"])
    git!(root, ["worktree", "remove", "--force", tree])

    write(root, "other.txt", "other\n")
    git!(root, ["add", "-A"])
    git!(root, ["commit", "-m", "main moves"])
  end

  defp tree!(%{root: root, base: base}, code) do
    tree = Path.join(base, "tree-" <> code)
    git!(root, ["worktree", "add", "-b", "task/" <> code, tree, "main"])
    tree
  end

  defp origin(own, siblings), do: %{code: "T-002", areas: [], own: own, siblings: siblings}

  test "a. A takes its own file and the one nobody claims, not the sibling's", ctx do
    original!(ctx)
    tree = tree!(ctx, "T-002a")

    assert {:adopted, files} = Inheritance.adopt(ctx.root, tree, "T-002a", origin(["a/"], ["c/"]))
    assert Enum.sort(files) == ["a/x.ex", "shared/z.ex"]
    assert has?(tree, "a/x.ex") and has?(tree, "shared/z.ex")
    refute has?(tree, "c/y_test.exs")
  end

  test "b. C takes its own file and the one nobody claims, not A's", ctx do
    original!(ctx)
    tree = tree!(ctx, "T-002c")

    assert {:adopted, files} = Inheritance.adopt(ctx.root, tree, "T-002c", origin(["c/"], ["a/"]))
    assert Enum.sort(files) == ["c/y_test.exs", "shared/z.ex"]
    refute has?(tree, "a/x.ex")
  end

  test "c. a file covered by the task's own areas and by a sibling's is inherited", ctx do
    original!(ctx)
    tree = tree!(ctx, "T-002a")
    origin = origin(["a/", "c/y_test.exs"], ["c/"])

    assert {:adopted, files} = Inheritance.adopt(ctx.root, tree, "T-002a", origin)
    assert Enum.sort(files) == ["a/x.ex", "c/y_test.exs", "shared/z.ex"]
  end

  test "d. the original left only the sibling's file: nothing, the tree on the main, no ref",
       ctx do
    original!(ctx, %{"c/y_test.exs" => "y\n"})
    tree = tree!(ctx, "T-002a")

    assert Inheritance.adopt(ctx.root, tree, "T-002a", origin(["a/"], ["c/"])) == :nothing
    assert git!(tree, ["rev-parse", "HEAD"]) == git!(ctx.root, ["rev-parse", "main"])
    refute Inheritance.adopted?(ctx.root, "T-002a")
  end

  test "e. a second dispatch (the ref exists) answers with the same filtered list", ctx do
    original!(ctx)
    tree = tree!(ctx, "T-002a")
    origin = origin(["a/"], ["c/"])

    assert {:adopted, first} = Inheritance.adopt(ctx.root, tree, "T-002a", origin)
    assert {:adopted, again} = Inheritance.adopt(ctx.root, tree, "T-002a", origin)
    assert Enum.sort(again) == Enum.sort(first)
    assert Enum.sort(again) == ["a/x.ex", "shared/z.ex"]
  end

  test "f. C rebased onto the main that has A: its inherited commit keeps only its own file, " <>
         "and its undo starts after it",
       ctx do
    %{root: root} = ctx
    original!(ctx)
    tree_a = tree!(ctx, "T-002a")
    tree_c = tree!(ctx, "T-002c")
    assert {:adopted, _} = Inheritance.adopt(root, tree_a, "T-002a", origin(["a/"], ["c/"]))
    assert {:adopted, _} = Inheritance.adopt(root, tree_c, "T-002c", origin(["c/"], ["a/"]))
    write(tree_c, "c/own.ex", "own\n")
    git!(tree_c, ["add", "-A"])
    git!(tree_c, ["commit", "-m", "T-002c: its own work"])

    git!(root, ["merge", "--ff-only", "task/T-002a"])
    git!(tree_c, ["rebase", "main"])

    inherited = git!(tree_c, ["rev-parse", "HEAD~1"])
    assert git!(tree_c, ["log", "-1", "--format=%s", inherited]) =~ ~r/^T-002c: start from/
    assert git!(tree_c, ["show", "--name-only", "--format=", inherited]) == "c/y_test.exs"

    from_main = git!(root, ["rev-parse", "main"])
    git!(root, ["merge", "--ff-only", "task/T-002c"])
    to = git!(root, ["rev-parse", "main"])
    :ok = Integration.record(root, "T-002c", from_main, to)

    assert {:ok, %{range: range}} = Integration.undo(root, tree_c, "T-002c")
    short = fn rev -> git!(root, ["rev-parse", "--short", rev]) end
    assert range == short.(inherited) <> ".." <> short.(to)
  end

  test "g. three substitutes with their areas in the database: the first builder's tree has no " <>
         "file of a sibling's area",
       ctx do
    %{root: root, base: base} = ctx
    original!(ctx)

    project =
      %Project{} |> Project.changeset(%{name: "inh-#{unique()}", path: root}) |> Repo.insert!()

    task = fn code, paths, attrs ->
      areas = Enum.map(paths, &%Factory.Tasks.Area{path: &1})

      Repo.insert!(
        struct(TaskSchema, Map.merge(%{project_id: project.id, code: code, title: code}, attrs))
        |> Map.put(:areas, areas)
      )
    end

    original = task.("T-002", ["a/", "c/", "shared/"], %{status: :cancelled})
    first = task.("T-002a", ["a/"], %{replanned_from_id: original.id})
    _ = task.("T-002b", ["b/"], %{replanned_from_id: original.id})
    _ = task.("T-002c", ["c/"], %{replanned_from_id: original.id})

    heir = Repo.preload(first, [:project, :areas, replanned_from: :areas])
    wt = Path.join(base, "wt")
    File.mkdir_p!(wt)

    opts = [
      isolation: :worktree,
      worktree_base: wt,
      free_mb: fn _ -> {:ok, 100_000} end,
      gate_attempts: 2,
      gate_sleep_ms: 5
    ]

    assert {:ok, %{root: tree, inheritance: note}} = Workspace.for_task(heir, :builder, opts)
    assert has?(tree, "a/x.ex") and has?(tree, "shared/z.ex")
    refute has?(tree, "c/y_test.exs")
    refute note =~ "c/y_test.exs"
  end

  test "h. orphans/4: what no substitute's areas cover, by the same list adopt/4 uses", ctx do
    original!(ctx)

    assert Inheritance.orphans(ctx.root, "T-002", [], ["a/", "c/"]) == ["shared/z.ex"]
    assert Inheritance.orphans(ctx.root, "T-002", [], ["a/", "c/", "shared/"]) == []
    assert Inheritance.orphans(ctx.root, "T-999", [], ["a/"]) == []
  end
end
