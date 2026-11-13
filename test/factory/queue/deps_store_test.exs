defmodule Factory.Queue.DepsStoreTest do
  @moduledoc """
  `Factory.Queue.Setup` (FAB-503.5): a worktree takes its `node_modules` from a store keyed by
  the lockfile (`<worktrees of the project>/_deps/<lock_digest>`), never from the main tree,
  which in a project born in `:worktree` has no `node_modules` at all. The installer is a double
  that counts its calls and builds a fake `node_modules` in the directory it is called in; git is
  real.
  """

  use ExUnit.Case, async: true

  alias Factory.Publishing.Worktree
  alias Factory.Queue.Setup
  alias Factory.Tools.Command

  setup do
    base = Path.join(System.tmp_dir!(), "deps-#{System.unique_integer([:positive])}")
    root = Path.join(base, "repo")
    wt = Path.join(base, "wt")
    File.mkdir_p!(root)
    File.mkdir_p!(wt)
    on_exit(fn -> File.rm_rf(base) end)

    git!(root, ["init", "-b", "main"])
    git!(root, ["config", "user.email", "factory@test.local"])
    git!(root, ["config", "user.name", "Factory Test"])
    write(root, ".gitignore", "node_modules/\n")
    write(root, "package.json", ~s({"name": "x", "workspaces": ["packages/*"]}\n))
    write(root, "package-lock.json", ~s({"lockfileVersion": 3}\n))
    write(root, "packages/a/package.json", ~s({"name": "a"}\n))
    write(root, "packages/a/index.js", "module.exports = 'a'\n")
    write(root, "packages/b/package.json", ~s({"name": "@scope/ws-b"}\n))
    git!(root, ["add", "-A"])
    git!(root, ["commit", "-m", "node project"])

    %{root: root, wt: wt, id: System.unique_integer([:positive])}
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

  defp read(root, path), do: root |> Path.join(path) |> File.read!() |> String.trim()

  defp tree!(ctx, code) do
    {:ok, tree} =
      Worktree.ensure(ctx.root, ctx.id, code, base: ctx.wt, free_mb: fn _ -> {:ok, 100_000} end)

    tree
  end

  defp stores(ctx), do: Path.join([ctx.wt, to_string(ctx.id), "_deps"])

  defp store(ctx, tree), do: Path.join(stores(ctx), Setup.lock_digest(tree))

  defp in_store?(dir), do: String.contains?(dir, "/_deps/")

  defp type(path) do
    case File.lstat(path) do
      {:ok, %File.Stat{type: type}} -> type
      {:error, reason} -> reason
    end
  end

  # A directory link the way the platform makes it without privileges (a junction on Windows).
  defp link_dir!(link, target) do
    File.mkdir_p!(Path.dirname(link))

    case :os.type() do
      {:win32, _} ->
        win = &String.replace(Path.expand(&1), "/", "\\")
        {_, 0} = System.cmd("cmd", ["/c", "mklink", "/J", win.(link), win.(target)])

      _ ->
        :ok = File.ln_s(Path.expand(target), link)
    end
  end

  # The fake installer: counts every call and, like `npm ci`, builds `node_modules` in the
  # directory it is called in. `extra.(dir)` adds what a test needs (a workspace link, a nested
  # `node_modules`); `result.(dir)` is what the command returns.
  defp installer(extra \\ fn _dir -> :ok end, result \\ fn _dir -> :ok end) do
    {:ok, calls} = Agent.start_link(fn -> [] end)

    runner = fn dir, program, args ->
      Agent.update(calls, &(&1 ++ [{dir, program, args}]))

      case result.(dir) do
        :ok ->
          modules = Path.join(dir, "node_modules")
          write(modules, "pkg-a/index.js", "module.exports = 1\n")
          write(modules, "@scope/pkg-b/index.js", "module.exports = 2\n")
          write(modules, ".package-lock.json", "{}\n")
          write(modules, ".prisma/client/index.js", "generated\n")
          write(modules, ".cache/warm.txt", "warm\n")
          write(modules, "lib/index.js", "lib\n")
          write(modules, "lib/android/build.gradle", "gradle\n")
          extra.(dir)
          {:ok, %{code: 0, stdout: ""}}

        other ->
          other
      end
    end

    {runner, fn -> Agent.get(calls, & &1) end}
  end

  defp refresh(ctx, tree, code, runner),
    do: Setup.refresh(ctx.root, tree, code, touched: ["src/a.js"], runner: runner)

  test "1. a main without node_modules: two tasks with the same lockfile install once", ctx do
    refute File.exists?(Path.join(ctx.root, "node_modules"))
    {runner, calls} = installer()
    one = tree!(ctx, "T-001")
    two = tree!(ctx, "T-002")

    assert refresh(ctx, one, "T-001", runner) == :installed
    assert refresh(ctx, two, "T-002", runner) == :shared

    assert [{dir, "npm", _args}] = calls.()
    assert in_store?(dir)

    for tree <- [one, two] do
      assert type(Path.join(tree, "node_modules/pkg-a")) == :symlink
      assert read(tree, "node_modules/pkg-a/index.js") == "module.exports = 1"
      assert read(tree, "node_modules/@scope/pkg-b/index.js") == "module.exports = 2"
    end

    assert File.dir?(store(ctx, one))
    refute File.exists?(Path.join(ctx.root, "node_modules"))
  end

  test "2. two trees asking for the same lockfile at once: one install, no half store", ctx do
    {runner, calls} = installer(fn _dir -> Process.sleep(300) end)
    trees = for code <- ["T-001", "T-002"], do: {code, tree!(ctx, code)}

    results =
      trees
      |> Enum.map(fn {code, tree} -> Task.async(fn -> refresh(ctx, tree, code, runner) end) end)
      |> Task.await_many(30_000)

    assert Enum.sort(results) == [:installed, :shared]
    assert length(calls.()) == 1
    assert {:ok, [digest]} = File.ls(stores(ctx))

    for {_code, tree} <- trees do
      assert Setup.lock_digest(tree) == digest
      assert read(tree, "node_modules/lib/android/build.gradle") == "gradle"
      assert read(tree, "node_modules/pkg-a/index.js") == "module.exports = 1"
    end
  end

  test "3. a write in node_modules/.prisma of one tree reaches neither the neighbour nor the store",
       ctx do
    {runner, _calls} = installer()
    one = tree!(ctx, "T-001")
    two = tree!(ctx, "T-002")
    refresh(ctx, one, "T-001", runner)
    assert refresh(ctx, two, "T-002", runner) == :shared

    # Copied from the store, not empty: what `prisma generate` left is there.
    assert type(Path.join(one, "node_modules/.prisma")) == :directory
    assert read(one, "node_modules/.prisma/client/index.js") == "generated"
    assert read(two, "node_modules/.cache/warm.txt") == "warm"

    write(one, "node_modules/.prisma/x", "one\n")

    refute File.exists?(Path.join(two, "node_modules/.prisma/x"))
    refute File.exists?(Path.join(store(ctx, one), "node_modules/.prisma/x"))
  end

  test "4. a private_deps of ci.json is a real directory with the store's content", ctx do
    write(ctx.root, "_management/ci.json", ~s({"private_deps": ["node_modules/lib/android"]}))
    {runner, _calls} = installer()
    one = tree!(ctx, "T-001")
    two = tree!(ctx, "T-002")
    refresh(ctx, one, "T-001", runner)
    assert refresh(ctx, two, "T-002", runner) == :shared

    for tree <- [one, two] do
      assert type(Path.join(tree, "node_modules/lib")) == :directory
      assert type(Path.join(tree, "node_modules/lib/android")) == :directory
      assert read(tree, "node_modules/lib/android/build.gradle") == "gradle"
      assert read(tree, "node_modules/lib/index.js") == "lib"
    end

    write(two, "node_modules/lib/android/build/out.apk", "apk\n")
    refute File.exists?(Path.join(store(ctx, two), "node_modules/lib/android/build"))
    refute File.exists?(Path.join(one, "node_modules/lib/android/build"))
  end

  test "5. a workspace link of the store points at the package of the tree itself", ctx do
    workspace = fn dir ->
      link_dir!(Path.join(dir, "node_modules/a"), Path.join(dir, "packages/a"))
      link_dir!(Path.join(dir, "node_modules/@scope/ws-b"), Path.join(dir, "packages/b"))
    end

    {runner, _calls} = installer(workspace)
    one = tree!(ctx, "T-001")
    two = tree!(ctx, "T-002")
    refresh(ctx, one, "T-001", runner)
    assert refresh(ctx, two, "T-002", runner) == :shared

    for tree <- [one, two] do
      assert type(Path.join(tree, "node_modules/a")) == :symlink
      write(tree, "packages/a/mine.txt", tree)
      write(tree, "packages/b/mine.txt", tree)
      assert read(tree, "node_modules/a/mine.txt") == tree
      assert read(tree, "node_modules/@scope/ws-b/mine.txt") == tree
      assert read(tree, "node_modules/@scope/pkg-b/index.js") == "module.exports = 2"
    end

    refute File.exists?(Path.join(store(ctx, one), "packages/a/mine.txt"))
  end

  test "6. a nested node_modules in the store: the tree installs its own and the result says why",
       ctx do
    nested = fn dir -> write(dir, "packages/a/node_modules/dep/index.js", "nested\n") end
    {runner, calls} = installer(nested)
    one = tree!(ctx, "T-001")

    assert {:installed, {:nested_node_modules, ["packages/a/node_modules"]}} =
             refresh(ctx, one, "T-001", runner)

    assert [{store_dir, _, _}, {^one, "npm", _}] = calls.()
    assert in_store?(store_dir)
    assert type(Path.join(one, "node_modules/pkg-a")) == :directory
  end

  test "7. an install that fails in the store leaves no store; the tree installs its own", ctx do
    fails_in_store = fn dir ->
      if in_store?(dir), do: {:ok, %{code: 1, stdout: "network"}}, else: :ok
    end

    {runner, calls} = installer(fn _dir -> :ok end, fails_in_store)
    one = tree!(ctx, "T-001")

    assert refresh(ctx, one, "T-001", runner) == :installed
    assert [{store_dir, _, _}, {^one, _, _}] = calls.()
    assert in_store?(store_dir)
    assert File.ls(stores(ctx)) in [{:ok, []}, {:error, :enoent}]
    assert type(Path.join(one, "node_modules/pkg-a")) == :directory
  end
end
