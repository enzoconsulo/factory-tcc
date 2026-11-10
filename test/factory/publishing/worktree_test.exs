defmodule Factory.Publishing.WorktreeTest do
  @moduledoc """
  The git worktree layer: one tree per task, rebased onto the main and fast-forwarded into it.
  """

  use ExUnit.Case, async: true

  alias Factory.Publishing.Worktree
  alias Factory.Tools.Command

  @moduletag :capture_log

  setup do
    dir =
      Path.join([
        File.cwd!(),
        "_build",
        "test",
        "tmp",
        "wt-#{System.unique_integer([:positive])}"
      ])

    root = Path.join(dir, "repo")
    base = Path.join(dir, "wt")
    File.mkdir_p!(root)
    {:ok, _} = git(root, ["init", "-b", "main"])
    {:ok, _} = git(root, ["config", "user.email", "factory@test.local"])
    {:ok, _} = git(root, ["config", "user.name", "Test Factory"])
    write(root, "a.txt", "a\n")
    commit(root, "init")

    on_exit(fn -> File.rm_rf(dir) end)
    {:ok, root: root, opts: [base: base, free_mb: fn _ -> :unknown end]}
  end

  defp git(root, args), do: Command.run(root, "git", args)

  defp git!(root, args) do
    {:ok, %{code: 0, stdout: out}} = git(root, args)
    String.trim(out)
  end

  defp slurp(root, path) do
    root |> Path.join(path) |> File.read!() |> String.replace("\r\n", "\n")
  end

  defp write(root, path, content) do
    absolute = Path.join(root, path)
    File.mkdir_p!(Path.dirname(absolute))
    File.write!(absolute, content)
  end

  defp commit(root, message) do
    git!(root, ["add", "-A"])
    git!(root, ["commit", "-m", message])
    git!(root, ["rev-parse", "HEAD"])
  end

  test "ensure/4 creates the worktree on task/T-001 and is idempotent", %{root: root, opts: opts} do
    assert {:ok, path} = Worktree.ensure(root, 7, "T-001", opts)
    assert path == Worktree.path(7, "T-001", opts)
    assert slurp(path, "a.txt") == "a\n"
    assert git!(path, ["rev-parse", "--abbrev-ref", "HEAD"]) == "task/T-001"
    assert git!(root, ["config", "core.longpaths"]) == "true"

    write(path, "mine.txt", "x")
    assert {:ok, ^path} = Worktree.ensure(root, 7, "T-001", opts)
    assert File.exists?(Path.join(path, "mine.txt"))
  end

  test "ensure/4 sees a file committed on the main", %{root: root, opts: opts} do
    write(root, "b.txt", "b\n")
    commit(root, "b")
    {:ok, path} = Worktree.ensure(root, 7, "T-001", opts)
    assert slurp(path, "b.txt") == "b\n"
  end

  test "commit in the worktree reaches the main only by fast_forward/2", %{root: root, opts: opts} do
    {:ok, path} = Worktree.ensure(root, 1, "T-001", opts)
    write(path, "new.txt", "n")
    hash = commit(path, "T-001: new")

    refute File.exists?(Path.join(root, "new.txt"))
    assert {:ok, ^hash} = Worktree.fast_forward(root, "T-001")
    assert File.exists?(Path.join(root, "new.txt"))
    assert git!(root, ["rev-parse", "HEAD"]) == hash
  end

  test "rebase/4 reports moved? and carries both changes", %{root: root, opts: opts} do
    {:ok, path} = Worktree.ensure(root, 1, "T-001", opts)
    write(path, "mine.txt", "m")
    commit(path, "mine")

    assert {:ok, %{moved?: false}} = Worktree.rebase(root, 1, "T-001", opts)

    write(root, "other.txt", "o")
    commit(root, "other")

    assert {:ok, %{head: head, moved?: true}} = Worktree.rebase(root, 1, "T-001", opts)
    assert head == git!(path, ["rev-parse", "HEAD"])
    assert File.exists?(Path.join(path, "mine.txt"))
    assert File.exists?(Path.join(path, "other.txt"))
  end

  # A test run leaves an untracked cache and rewrites a tracked lockfile.
  defp with_lockfile(root, opts) do
    write(root, "package-lock.json", "base\n")
    commit(root, "lock")
    {:ok, path} = Worktree.ensure(root, 1, "T-001", opts)
    write(path, "mine.txt", "m")
    commit(path, "mine")
    write(path, "package-lock.json", "rewritten by the test run\n")
    write(path, ".cache/x.bin", "cache")
    path
  end

  test "rebase/4 with the main stopped ignores by-products of a test run",
       %{root: root, opts: opts} do
    path = with_lockfile(root, opts)

    assert {:ok, %{moved?: false}} = Worktree.rebase(root, 1, "T-001", opts)
    assert slurp(path, "package-lock.json") == "rewritten by the test run\n"
  end

  test "rebase/4 with the main ahead rebases and keeps the by-products",
       %{root: root, opts: opts} do
    path = with_lockfile(root, opts)
    write(root, "other.txt", "o")
    commit(root, "other")

    assert {:ok, %{moved?: true}} = Worktree.rebase(root, 1, "T-001", opts)
    assert File.exists?(Path.join(path, "other.txt"))
    assert slurp(path, "package-lock.json") == "rewritten by the test run\n"
    assert File.exists?(Path.join(path, ".cache/x.bin"))
    assert git!(root, ["stash", "list"]) == ""
    assert git!(path, ["stash", "list"]) == ""
  end

  test "rebase/4 whose stash cannot be reapplied reports the conflict and restores the tree",
       %{root: root, opts: opts} do
    path = with_lockfile(root, opts)
    write(path, "a.txt", "dirty edit\n")
    write(root, "a.txt", "main edit\n")
    commit(root, "main edits a")
    before = git!(path, ["rev-parse", "HEAD"])

    assert {:error, {:conflict, ["a.txt"]}} = Worktree.rebase(root, 1, "T-001", opts)
    assert git!(path, ["rev-parse", "HEAD"]) == before
    assert slurp(path, "a.txt") == "dirty edit\n"
    assert slurp(path, "package-lock.json") == "rewritten by the test run\n"
    assert git!(path, ["stash", "list"]) == ""
    git_dir = Path.expand(git!(path, ["rev-parse", "--git-dir"]), path)
    refute File.exists?(Path.join(git_dir, "rebase-merge"))
  end

  test "fast_forward/2 sets aside a by-product the main tree shares with the task",
       %{root: root, opts: opts} do
    write(root, "package-lock.json", "base\n")
    commit(root, "lock")
    {:ok, path} = Worktree.ensure(root, 1, "T-001", opts)
    write(path, "package-lock.json", "task\n")
    hash = commit(path, "task lock")
    write(root, "package-lock.json", "by-product of the phase marker\n")

    assert {:ok, ^hash} = Worktree.fast_forward(root, "T-001")
    assert slurp(root, "package-lock.json") == "task\n"
    assert git!(root, ["stash", "list"]) =~ "factory: main-tree by-products"
    assert git!(root, ["stash", "show", "-p", "stash@{0}"]) =~ "by-product of the phase marker"
  end

  test "fast_forward/2 does not stash _management", %{root: root, opts: opts} do
    write(root, "_management/plan.md", "v1\n")
    write(root, "package-lock.json", "base\n")
    commit(root, "lock")
    {:ok, path} = Worktree.ensure(root, 1, "T-001", opts)
    write(path, "package-lock.json", "task\n")
    hash = commit(path, "task lock")
    write(root, "package-lock.json", "by-product\n")
    write(root, "_management/plan.md", "v2 loose\n")

    assert {:ok, ^hash} = Worktree.fast_forward(root, "T-001")
    assert slurp(root, "_management/plan.md") == "v2 loose\n"
    refute git!(root, ["stash", "show", "-p", "stash@{0}"]) =~ "_management"
  end

  test "a conflict in a regular file aborts the rebase and leaves the branch as it was",
       %{root: root, opts: opts} do
    {:ok, path} = Worktree.ensure(root, 1, "T-001", opts)
    write(path, "a.txt", "mine\n")
    before = commit(path, "mine")
    write(root, "a.txt", "theirs\n")
    commit(root, "theirs")

    assert {:error, {:conflict, ["a.txt"]}} = Worktree.rebase(root, 1, "T-001", opts)
    assert git!(path, ["rev-parse", "HEAD"]) == before
    assert git!(path, ["status", "--porcelain"]) == ""
    git_dir = Path.expand(git!(path, ["rev-parse", "--git-dir"]), path)
    refute File.exists?(Path.join(git_dir, "rebase-merge"))
    refute File.exists?(Path.join(git_dir, "rebase-apply"))
  end

  test "a conflict only in a lockfile keeps the main's version", %{root: root, opts: opts} do
    write(root, "package-lock.json", "base\n")
    commit(root, "lock")
    {:ok, path} = Worktree.ensure(root, 1, "T-001", opts)
    write(path, "package-lock.json", "mine\n")
    write(path, "mine.txt", "m")
    commit(path, "mine")
    write(root, "package-lock.json", "theirs\n")
    commit(root, "theirs")

    assert {:ok, %{moved?: true}} = Worktree.rebase(root, 1, "T-001", opts)
    assert slurp(path, "package-lock.json") == "theirs\n"
    assert File.exists?(Path.join(path, "mine.txt"))
    assert git!(path, ["status", "--porcelain"]) == ""
  end

  test "fast_forward/2 refuses when the main moved after the rebase", %{root: root, opts: opts} do
    {:ok, path} = Worktree.ensure(root, 1, "T-001", opts)
    write(path, "mine.txt", "m")
    commit(path, "mine")
    write(root, "other.txt", "o")
    main_head = commit(root, "other")

    assert {:error, :not_fast_forward} = Worktree.fast_forward(root, "T-001")
    assert git!(root, ["rev-parse", "HEAD"]) == main_head
  end

  test "remove/4 deletes the worktree, optionally the branch, and is idempotent",
       %{root: root, opts: opts} do
    {:ok, path} = Worktree.ensure(root, 1, "T-001", opts)
    write(path, "loose.txt", "x")

    assert :ok = Worktree.remove(root, 1, "T-001", opts)
    refute File.exists?(path)
    assert git!(root, ["branch", "--list", "task/T-001"]) =~ "task/T-001"

    assert :ok = Worktree.remove(root, 1, "T-001", opts)

    {:ok, _} = Worktree.ensure(root, 1, "T-001", opts)
    assert :ok = Worktree.remove(root, 1, "T-001", [delete_branch: true] ++ opts)
    assert git!(root, ["branch", "--list", "task/T-001"]) == ""
    assert :ok = Worktree.remove(root, 1, "T-001", [delete_branch: true] ++ opts)
  end

  test "ensure/4 refuses with low disk and creates nothing; :unknown proceeds",
       %{root: root, opts: opts} do
    low = [free_mb: fn _ -> {:ok, 10} end, min_free_mb: 1024] ++ opts
    assert {:error, {:low_disk, 10}} = Worktree.ensure(root, 1, "T-001", low)
    refute File.exists?(Worktree.path(1, "T-001", opts))
    assert git!(root, ["branch", "--list", "task/T-001"]) == ""

    unknown = [free_mb: fn _ -> :unknown end, min_free_mb: 1024] ++ opts
    assert {:ok, _} = Worktree.ensure(root, 1, "T-001", unknown)
  end

  test "list/1 and prune/1: a directory deleted from outside leaves the list after prune",
       %{root: root, opts: opts} do
    {:ok, path} = Worktree.ensure(root, 1, "T-001", opts)
    {:ok, listed} = Worktree.list(root)
    assert Enum.any?(listed, &(&1.branch == "task/T-001" and &1.head =~ ~r/^[0-9a-f]{40}$/))
    assert length(listed) == 2

    File.rm_rf!(path)
    assert :ok = Worktree.prune(root)
    {:ok, after_prune} = Worktree.list(root)
    assert length(after_prune) == 1
  end

  test "ahead_paths/2 lists only what the main changed after the branch left",
       %{root: root, opts: opts} do
    {:ok, path} = Worktree.ensure(root, 1, "T-001", opts)
    write(path, "mine.txt", "m")
    commit(path, "mine")
    write(root, "other.txt", "o")
    write(root, "_management/x.md", "x")
    commit(root, "other")

    assert {:ok, ["_management/x.md", "other.txt"]} = Worktree.ahead_paths(root, "T-001")
  end

  test "ensure/4 reuses a task branch that already existed without a worktree",
       %{root: root, opts: opts} do
    git!(root, ["checkout", "-b", "task/T-001"])
    write(root, "kept.txt", "k")
    commit(root, "kept")
    git!(root, ["checkout", "main"])

    assert {:ok, path} = Worktree.ensure(root, 1, "T-001", opts)
    assert slurp(path, "kept.txt") == "k"
  end

  test "main_branch/1 and the config accessors", %{root: root} do
    assert {:ok, "main"} = Worktree.main_branch(root)
    assert Worktree.branch("T-012") == "task/T-012"
    assert Worktree.isolation() == :shared
    assert Worktree.path(3, "T-012", base: "/x") == Path.join(["/x", "3", "T-012"])
    assert is_binary(Worktree.base())
  end

  test "free_mb/1 measures the disk of an existing path" do
    assert {:ok, mb} = Worktree.free_mb(File.cwd!())
    assert is_integer(mb) and mb >= 0
  end
end
