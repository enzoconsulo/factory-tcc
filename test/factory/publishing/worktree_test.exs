defmodule Factory.Publishing.WorktreeTest do
  @moduledoc """
  The git worktree layer: one tree per task, rebased onto the main and fast-forwarded into it.
  """

  use ExUnit.Case, async: true

  import ExUnit.CaptureLog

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
    identity!(root)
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

  # A second repository next to `root` (another factory instance with the same project id).
  defp other_repo(root) do
    other = Path.join(Path.dirname(root), "other")
    File.mkdir_p!(other)
    {:ok, _} = git(other, ["init", "-b", "main"])
    identity!(other)
    write(other, "b.txt", "b\n")
    commit(other, "init")
    other
  end

  # Every git call here costs a process spawn (~150 ms on Windows, several times that with the
  # suite running beside it), and these tests are mostly spawns: the identity goes straight into
  # the repository's config file (two `git config` fewer per test) and only the commits whose
  # hash a test compares pay the `rev-parse`.
  defp identity!(repo) do
    File.write!(
      Path.join([repo, ".git", "config"]),
      "[user]\n\temail = factory@test.local\n\tname = Test Factory\n",
      [:append]
    )
  end

  defp commit(root, message) do
    git!(root, ["add", "-A"])
    git!(root, ["commit", "-m", message])
    :ok
  end

  defp commit_hash(root, message) do
    commit(root, message)
    git!(root, ["rev-parse", "HEAD"])
  end

  describe "git hygiene (FAB-503.5)" do
    test "creating a worktree turns the repository's automatic gc off", %{root: root, opts: opts} do
      assert {:ok, _} = Worktree.ensure(root, 7, "T-001", opts)
      assert git!(root, ["config", "--get", "gc.auto"]) == "0"
    end

    test "a transient lock is retried: the second attempt passes", %{root: root, opts: opts} do
      lock = Path.join(root, ".git/config.lock")
      File.write!(lock, "")

      releaser =
        Task.async(fn ->
          # Longer than the git calls before the first `git config` (so the first try meets the
          # lock), shorter than the retries (200 + 400 + 800 ms).
          Process.sleep(1_000)
          File.rm!(lock)
        end)

      assert {:ok, path} = Worktree.ensure(root, 7, "T-001", opts)
      Task.await(releaser)
      assert File.dir?(path)
    end

    test "a lock that does not go away is still an error", %{root: root, opts: opts} do
      File.write!(Path.join(root, ".git/config.lock"), "")
      assert {:error, {:git_failed, %{stdout: out}}} = Worktree.ensure(root, 7, "T-001", opts)
      assert out =~ "lock"
    end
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
    hash = commit_hash(path, "T-001: new")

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
    hash = commit_hash(path, "task lock")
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
    hash = commit_hash(path, "task lock")
    write(root, "package-lock.json", "by-product\n")
    write(root, "_management/plan.md", "v2 loose\n")

    assert {:ok, ^hash} = Worktree.fast_forward(root, "T-001")
    assert slurp(root, "_management/plan.md") == "v2 loose\n"
    refute git!(root, ["stash", "show", "-p", "stash@{0}"]) =~ "_management"
  end

  describe "an unregistered leftover at the worktree path (FAB-503.1)" do
    test "ensure/4 sets it aside, creates the worktree and the leftover is discarded later",
         %{root: root, opts: opts} do
      target = Worktree.path(7, "T-001", opts)
      write(target, "stale.txt", "left by a dead tree\n")

      assert {:ok, ^target} = Worktree.ensure(root, 7, "T-001", opts)
      assert {:ok, entries} = Worktree.list(root)
      assert Enum.any?(entries, &(Path.expand(&1.path) == Path.expand(target)))
      refute File.exists?(Path.join(target, "stale.txt"))
      assert File.exists?(Path.join(target, "a.txt"))

      dir = Path.dirname(target)
      assert Enum.any?(File.ls!(dir), &String.contains?(&1, ".removing-"))

      assert :ok = Worktree.discard_leftovers(7, opts)
      refute Enum.any?(File.ls!(dir), &String.contains?(&1, ".removing-"))
    end

    test "a worktree of ANOTHER repository at the path is a wall, never set aside",
         %{root: root, opts: opts} do
      other = other_repo(root)
      assert {:ok, theirs} = Worktree.ensure(other, 7, "T-005", opts)
      write(theirs, "loose.txt", "their work\n")

      log =
        capture_log(fn ->
          assert {:error, {:path_busy, ^theirs}} = Worktree.ensure(root, 7, "T-005", opts)
        end)

      assert log =~ "another repository"
      assert log =~ "worktree_root"
      assert File.read!(Path.join(theirs, "loose.txt")) == "their work\n"
      refute Enum.any?(File.ls!(Path.dirname(theirs)), &String.contains?(&1, ".removing-"))
    end

    test "orphans/4 lists only leftovers of this repository", %{root: root, opts: opts} do
      other = other_repo(root)
      {:ok, _theirs} = Worktree.ensure(other, 7, "T-005", opts)
      {:ok, _ours} = Worktree.ensure(root, 7, "T-006", opts)
      write(Worktree.path(7, "T-007", opts), "stale.txt", "no .git\n")
      clone = Worktree.path(7, "T-008", opts)
      write(clone, ".git/HEAD", "ref: refs/heads/main\n")
      write(Path.dirname(clone), "T-009.removing-12/x.txt", "old suffix\n")
      write(Path.dirname(clone), "T-010.removing-34-56/x.txt", "pid suffix\n")
      {:ok, entries} = Worktree.list(root)

      {orphans, log} = with_log(fn -> Worktree.orphans(root, 7, entries, opts) end)

      assert Enum.map(orphans, & &1.code) == ["T-007"]
      assert log =~ "another repository"
    end

    test "set_aside/1 names carry the OS pid and do not collide with an older VM's", %{
      opts: opts
    } do
      target = Worktree.path(7, "T-011", opts)
      write(target, "stale.txt", "x\n")

      # Older leftovers (bare integer suffix): three are enough, each is a system process to discard;
      # the regex with the OS pid is what proves the new name does not repeat an older VM's.
      for n <- 1..3, do: write(target <> ".removing-#{n}", "keep.txt", "travado\n")

      assert {:ok, aside} = Worktree.set_aside(target)
      assert Path.basename(aside) =~ ~r/^T-011\.removing-#{System.pid()}-\d+$/
      assert File.read!(Path.join(aside, "stale.txt")) == "x\n"

      assert :ok = Worktree.discard_leftovers(7, opts)
      assert File.ls!(Path.dirname(target)) == []
    end

    test "ensure/4 with report: true says whether it created or reused", %{root: root, opts: opts} do
      target = Worktree.path(7, "T-001", opts)
      write(target, "stale.txt", "x")
      opts = Keyword.put(opts, :report, true)

      assert {:ok, ^target, :created} = Worktree.ensure(root, 7, "T-001", opts)
      assert {:ok, ^target, :reused} = Worktree.ensure(root, 7, "T-001", opts)
    end
  end

  describe "a stale index.lock (FAB-503.1)" do
    test "rebase/4 removes an old lock of the task's tree and goes on", %{root: root, opts: opts} do
      {:ok, tree} = Worktree.ensure(root, 1, "T-001", opts)
      write(root, "other.txt", "o")
      commit(root, "other")
      lock = git!(tree, ["rev-parse", "--path-format=absolute", "--git-path", "index.lock"])
      File.write!(lock, "")
      File.touch!(lock, System.os_time(:second) - 15 * 60)

      assert {:ok, %{moved?: true}} = Worktree.rebase(root, 1, "T-001", opts)
      refute File.exists?(lock)
    end

    test "clear_stale_lock/2 keeps a recent lock", %{root: root} do
      lock = git!(root, ["rev-parse", "--path-format=absolute", "--git-path", "index.lock"])
      File.write!(lock, "")

      assert :ok = Worktree.clear_stale_lock(root, [])
      assert File.exists?(lock)
    end
  end

  describe "rebase/4 without the shared stash stack (FAB-503.1)" do
    defp stash_create(tree) do
      git!(tree, ["status", "--short"])

      tree
      |> git!(["stash", "create", "factory: T-001 by-products"])
      |> String.split("\n")
      |> List.last()
      |> String.trim()
    end

    defp two_trees(root, opts) do
      write(root, "a.txt", "a\n")
      write(root, "b.txt", "b\n")
      commit(root, "a and b")
      {:ok, a} = Worktree.ensure(root, 1, "T-001", opts)
      {:ok, b} = Worktree.ensure(root, 1, "T-002", opts)
      write(a, "a.txt", "A edit\n")
      write(b, "b.txt", "B edit\n")
      {a, b}
    end

    test "an interleaved stash of another worktree never lands in this one",
         %{root: root, opts: opts} do
      {a, b} = two_trees(root, opts)

      hook = Path.join([root, ".git", "hooks", "pre-rebase"])

      File.write!(hook, """
      #!/bin/sh
      unset GIT_DIR GIT_WORK_TREE GIT_INDEX_FILE
      git -C "#{b}" stash push -q || true
      exit 0
      """)

      File.chmod!(hook, 0o755)
      write(root, "other.txt", "o")
      commit(root, "other")

      assert {:ok, %{moved?: true}} = Worktree.rebase(root, 1, "T-001", opts)
      assert slurp(a, "a.txt") == "A edit\n"
      assert slurp(a, "b.txt") == "b\n"
      assert git!(root, ["stash", "list"]) =~ "stash@{0}"
      assert git!(root, ["for-each-ref", "refs/factory/kept"]) == ""
    end

    test "a change kept by an interrupted rebase comes back on the next call",
         %{root: root, opts: opts} do
      {a, _b} = two_trees(root, opts)
      hash = stash_create(a)
      git!(a, ["update-ref", "refs/factory/kept/T-001", hash])
      git!(a, ["reset", "--hard"])
      assert slurp(a, "a.txt") == "a\n"

      assert {:ok, %{moved?: false}} = Worktree.rebase(root, 1, "T-001", opts)
      assert slurp(a, "a.txt") == "A edit\n"
      assert git!(root, ["for-each-ref", "refs/factory/kept"]) == ""
    end

    test "a kept change that does not apply is renamed to lost, never an error",
         %{root: root, opts: opts} do
      {a, _b} = two_trees(root, opts)
      hash = stash_create(a)
      git!(a, ["update-ref", "refs/factory/kept/T-001", hash])
      # The tree already holds a different edit of the same file: the apply refuses.
      write(a, "a.txt", "something else\n")

      assert {:ok, %{moved?: false}} = Worktree.rebase(root, 1, "T-001", opts)
      assert git!(root, ["for-each-ref", "refs/factory/kept"]) == ""

      assert git!(root, ["for-each-ref", "--format=%(refname)", "refs/factory/lost"]) ==
               "refs/factory/lost/T-001-1"
    end

    test "a lockfile modified in the tree and changed by the main gives way to the main's",
         %{root: root, opts: opts} do
      write(root, "package-lock.json", "base\n")
      commit(root, "lock")
      {:ok, path} = Worktree.ensure(root, 1, "T-001", opts)
      write(path, "package-lock.json", "rewritten by the test run\n")
      write(root, "package-lock.json", "main version\n")
      commit(root, "main lock")

      assert {:ok, %{moved?: true}} = Worktree.rebase(root, 1, "T-001", opts)
      assert slurp(path, "package-lock.json") == "main version\n"
      assert git!(path, ["status", "--porcelain"]) == ""
      assert git!(root, ["for-each-ref", "refs/factory/kept"]) == ""
    end

    test "an untracked file the main starts to track gives way and is stashed by name",
         %{root: root, opts: opts} do
      {:ok, path} = Worktree.ensure(root, 1, "T-001", opts)
      write(path, "package-lock.json", "local untracked\n")
      write(root, "package-lock.json", "from the main\n")
      commit(root, "main tracks the lock")

      assert {:ok, %{moved?: true}} = Worktree.rebase(root, 1, "T-001", opts)
      assert slurp(path, "package-lock.json") == "from the main\n"
      assert git!(root, ["stash", "list"]) =~ "factory: T-001 untracked replaced by the main"
      assert git!(root, ["show", "stash@{0}^3:package-lock.json"]) =~ "local untracked"
    end

    test "fast_forward/2 sets aside an untracked file of the main tree the branch adds",
         %{root: root, opts: opts} do
      {:ok, path} = Worktree.ensure(root, 1, "T-001", opts)
      write(path, "package-lock.json", "task\n")
      hash = commit_hash(path, "task lock")
      write(root, "package-lock.json", "untracked in the main tree\n")

      assert {:ok, ^hash} = Worktree.fast_forward(root, "T-001")
      assert slurp(root, "package-lock.json") == "task\n"
      assert git!(root, ["stash", "list"]) =~ "untracked"
    end

    test "a git failure that is not a conflict is reported as such", %{root: root, opts: opts} do
      {:ok, path} = Worktree.ensure(root, 1, "T-001", opts)
      write(path, "mine.txt", "m")
      commit(path, "mine")
      write(root, "other.txt", "o")
      commit(root, "other")
      git_dir = Path.expand(git!(path, ["rev-parse", "--git-dir"]), path)
      File.write!(Path.join(git_dir, "index.lock"), "")

      assert {:error, {:git_failed, _}} = Worktree.rebase(root, 1, "T-001", opts)
    end
  end

  test "a conflict in a regular file aborts the rebase and leaves the branch as it was",
       %{root: root, opts: opts} do
    {:ok, path} = Worktree.ensure(root, 1, "T-001", opts)
    write(path, "a.txt", "mine\n")
    before = commit_hash(path, "mine")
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
    main_head = commit_hash(root, "other")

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
    assert Worktree.path(3, "T-012", base: "/x") == Path.join(["/x", "3", "T-012"])
    assert is_binary(Worktree.base())
  end

  test "free_mb/1 measures the disk of an existing path" do
    assert {:ok, mb} = Worktree.free_mb(File.cwd!())
    assert is_integer(mb) and mb >= 0
  end
end
