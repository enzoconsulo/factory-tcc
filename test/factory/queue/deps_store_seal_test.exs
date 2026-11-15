defmodule Factory.Queue.DepsStoreSealTest do
  @moduledoc """
  The seal of a dependency store (`Factory.Queue.Setup`, FAB-503.5): `.factory-ready` keeps a hash
  of the top entries of `node_modules`, whether each has a `package.json`, and the names in
  `.bin`. A store whose seal no longer matches (something wrote in it through a junction) is
  reported and installed again IN PLACE, under the lock of its digest, when a tree links to it and
  before a dispatch on a tree already linked. The installer is a double; git is real.
  """

  use ExUnit.Case, async: true

  alias Factory.Publishing.Worktree
  alias Factory.Queue.Setup
  alias Factory.Tools.Command

  @moduletag :capture_log
  @moduletag timeout: 240_000

  setup do
    base =
      Path.join(System.tmp_dir!(), "seal-#{System.pid()}-#{System.unique_integer([:positive])}")

    root = Path.join(base, "repo")
    wt = Path.join(base, "wt")
    File.mkdir_p!(root)
    File.mkdir_p!(wt)
    on_exit(fn -> File.rm_rf(base) end)

    git!(root, ["init", "-b", "main"])
    git!(root, ["config", "user.email", "factory@test.local"])
    git!(root, ["config", "user.name", "Factory Test"])
    write(root, ".gitignore", "node_modules/\n")
    write(root, "package.json", ~s({"name": "x"}\n))
    write(root, "package-lock.json", ~s({"lockfileVersion": 3}\n))
    git!(root, ["add", "-A"])
    git!(root, ["commit", "-m", "node project"])

    test = self()
    handler = "seal-#{System.unique_integer([:positive])}"

    :telemetry.attach(
      handler,
      [:factory, :deps_store, :corrupt],
      fn _name, _measurements, meta, _config ->
        send(test, {:corrupt, same(meta.store), meta})
      end,
      nil
    )

    on_exit(fn -> :telemetry.detach(handler) end)

    {:ok, calls} = Agent.start_link(fn -> 0 end)

    runner = fn dir, _program, _args ->
      Agent.update(calls, &(&1 + 1))
      modules = Path.join(dir, "node_modules")
      write(modules, "vitest/package.json", ~s({"name": "vitest"}\n))
      write(modules, "vitest/index.js", "module.exports = 1\n")
      write(modules, "@scope/pkg-b/package.json", ~s({"name": "@scope/pkg-b"}\n))
      write(modules, ".bin/vitest", "#!/bin/sh\n")
      write(modules, ".bin/vitest.cmd", "@echo off\n")
      write(modules, ".package-lock.json", "{}\n")
      {:ok, %{code: 0, stdout: ""}}
    end

    %{
      root: root,
      wt: wt,
      id: System.unique_integer([:positive]),
      runner: runner,
      calls: fn -> Agent.get(calls, & &1) end
    }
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

  defp tree!(ctx, code) do
    {:ok, tree} =
      Worktree.ensure(ctx.root, ctx.id, code, base: ctx.wt, free_mb: fn _ -> {:ok, 100_000} end)

    tree
  end

  defp refresh(ctx, tree, code),
    do: Setup.refresh(ctx.root, tree, code, touched: ["src/a.js"], runner: ctx.runner)

  defp store(ctx, tree),
    do: Path.join([ctx.wt, to_string(ctx.id), "_deps", Setup.lock_digest(tree)])

  # The same path under any spelling (separators, case on Windows).
  defp same(path), do: path |> Path.expand() |> String.replace("\\", "/") |> String.downcase()

  defp linked?(path), do: match?({:ok, %File.Stat{type: :symlink}}, File.lstat(path))

  test "7a. a binary removed from the store: reported, installed again, the next tree linked to it",
       ctx do
    one = tree!(ctx, "T-001")
    assert refresh(ctx, one, "T-001") == :installed
    store = store(ctx, one)
    File.rm!(Path.join(store, "node_modules/.bin/vitest"))

    two = tree!(ctx, "T-002")
    refresh(ctx, two, "T-002")

    seen = same(store)
    assert_received {:corrupt, ^seen, meta}
    assert "node_modules/.bin/vitest" in meta.removed
    assert ctx.calls.() == 2
    assert File.regular?(Path.join(store, "node_modules/.bin/vitest"))
    assert linked?(Path.join(two, "node_modules/vitest"))
    assert File.regular?(Path.join(two, "node_modules/.bin/vitest"))
  end

  test "7b. an untouched store is never installed again: one install for every tree", ctx do
    for code <- ["T-001", "T-002", "T-003"] do
      tree = tree!(ctx, code)
      assert refresh(ctx, tree, code) in [:installed, :shared]
      assert refresh(ctx, tree, code) == :fresh
    end

    assert ctx.calls.() == 1
    refute_received {:corrupt, _, _}
  end

  test "7c. a store with an empty mark (made before the seal) is sealed, not installed again",
       ctx do
    one = tree!(ctx, "T-001")
    assert refresh(ctx, one, "T-001") == :installed
    ready = Path.join(store(ctx, one), ".factory-ready")
    assert File.read!(ready) != ""
    File.write!(ready, "")

    two = tree!(ctx, "T-002")
    assert refresh(ctx, two, "T-002") == :shared
    assert ctx.calls.() == 1
    assert File.read!(ready) != ""
    refute_received {:corrupt, _, _}
  end

  test "7d. a tree already linked and fresh: a changed store is installed again before the dispatch",
       ctx do
    one = tree!(ctx, "T-001")
    assert refresh(ctx, one, "T-001") == :installed
    store = store(ctx, one)
    File.rm_rf!(Path.join(store, "node_modules/vitest"))
    refute File.exists?(Path.join(one, "node_modules/vitest/index.js"))

    assert refresh(ctx, one, "T-001") == :fresh
    seen = same(store)
    assert_received {:corrupt, ^seen, meta}
    assert "node_modules/vitest" in meta.removed
    assert ctx.calls.() == 2
    assert File.regular?(Path.join(one, "node_modules/vitest/index.js"))
  end
end
