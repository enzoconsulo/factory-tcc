defmodule Factory.Queue.ManagedInstallNpmTest do
  @moduledoc """
  `Factory.Queue.ManagedInstall` with the real `npm` (FAB-503.5), no network: two local packages
  with a `bin`, packed with `npm pack` inside the test, installed for real in the store of the
  lockfile; then, in trees linked to that store and through the agent's `run` tool, an
  `npm install` with a manifest that has one package LESS than the store, and an
  `npm install <new tarball with a bin>`. Before the managed install the first emptied the
  store's `.bin` through the junction and the second wrote new binaries in it.

  The lockfile resolves the tarballs as `file:../pkgs/...`, relative to where `npm` runs: the
  test puts a copy of them beside the repository, beside the trees and beside the store.

  Not async: it points `npm`'s cache at a directory of the test (an environment variable).
  """

  use ExUnit.Case, async: false

  @moduletag :npm
  @moduletag timeout: 300_000

  if is_nil(System.find_executable("npm")) do
    @moduletag skip: "npm is not in the PATH: the real installer cannot run"
  end

  alias Factory.Agents.Tools
  alias Factory.Publishing.Worktree
  alias Factory.Queue.Setup
  alias Factory.Tools.Command
  alias Factory.Tools.ReportResult

  @quiet ["--offline", "--no-audit", "--no-fund"]

  setup do
    base =
      Path.join(
        System.tmp_dir!(),
        "minst-npm-#{System.pid()}-#{System.unique_integer([:positive])}"
      )

    id = System.unique_integer([:positive])
    project_wt = Path.join([base, "wt", to_string(id)])

    env = %{
      "npm_config_cache" => Path.join(base, "cache"),
      "npm_config_update_notifier" => "false",
      "npm_config_offline" => "true"
    }

    previous = Map.new(env, fn {name, _} -> {name, System.get_env(name)} end)
    System.put_env(env)

    on_exit(fn ->
      Enum.each(previous, fn
        {name, nil} -> System.delete_env(name)
        {name, value} -> System.put_env(name, value)
      end)

      File.rm_rf(base)
    end)

    pkgs = Path.join(base, "pkgs")
    for name <- ["pkg-a", "pkg-b", "pkg-c"], do: pack!(base, name, pkgs)

    for dir <- [project_wt, Path.join(project_wt, "_deps")] do
      File.mkdir_p!(dir)
      {:ok, _} = File.cp_r(pkgs, Path.join(dir, "pkgs"))
    end

    root = Path.join(base, "repo")
    File.mkdir_p!(root)
    git!(root, ["init", "-b", "main"])
    git!(root, ["config", "user.email", "factory@test.local"])
    git!(root, ["config", "user.name", "Factory Test"])
    write(root, ".gitignore", "node_modules/\n")
    write(root, "package.json", manifest(["pkg-a", "pkg-b"]))
    npm!(root, ["install" | @quiet])
    File.rm_rf!(Path.join(root, "node_modules"))
    git!(root, ["add", "-A"])
    git!(root, ["commit", "-m", "node project"])

    %{base: base, root: root, id: id, stores: Path.join(project_wt, "_deps"), pkgs: pkgs}
  end

  defp pack!(base, name, destination) do
    src = Path.join([base, "src", name])

    write(
      src,
      "package.json",
      ~s({"name": "#{name}", "version": "1.0.0", "bin": {"#{name}": "cli.js"}})
    )

    write(src, "cli.js", "#!/usr/bin/env node\nconsole.log('#{name}')\n")
    File.mkdir_p!(destination)
    npm!(src, ["pack", "--pack-destination", destination])
  end

  defp manifest(names) do
    deps = Enum.map_join(names, ", ", &~s("#{&1}": "file:../pkgs/#{&1}-1.0.0.tgz"))
    ~s({"name": "x", "version": "1.0.0", "dependencies": {#{deps}}}\n)
  end

  defp npm!(dir, args) do
    {:ok, %{code: 0}} = Command.run(dir, "npm", args, timeout: 120_000)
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
      Worktree.ensure(ctx.root, ctx.id, code,
        base: Path.join(ctx.base, "wt"),
        free_mb: fn _ -> {:ok, 100_000} end
      )

    tree
  end

  # The files under `dir` (links not followed) and the names in `node_modules/.bin`.
  defp census(store) do
    modules = Path.join(store, "node_modules")
    {:ok, bin} = File.ls(Path.join(modules, ".bin"))
    %{files: count(modules), bin: Enum.sort(bin)}
  end

  defp count(dir) do
    {:ok, names} = File.ls(dir)

    Enum.reduce(names, 0, fn name, acc ->
      path = Path.join(dir, name)

      case File.lstat(path) do
        {:ok, %File.Stat{type: :directory}} -> acc + count(path)
        {:ok, %File.Stat{type: :regular}} -> acc + 1
        _ -> acc
      end
    end)
  end

  defp run_tool(tree, args) do
    {:ok, collector} = ReportResult.start_collector()
    {:ok, tools} = Tools.build("builder", tree, [], collector)
    tools["run"].(%{"program" => "npm", "args" => args}, tree)
  end

  test "3. a real npm install in a linked tree changes neither the store's .bin nor its files",
       ctx do
    refresh = &Setup.refresh(ctx.root, &1, &2, touched: ["src/a.js"], stores: ctx.stores)
    one = tree!(ctx, "T-001")
    two = tree!(ctx, "T-002")
    assert refresh.(one, "T-001") == :installed
    assert refresh.(two, "T-002") == :shared

    store = Path.join(ctx.stores, Setup.lock_digest(two))
    before = census(store)
    assert "pkg-b" in before.bin

    # (a) a manifest with one package less than the store.
    write(two, "package.json", manifest(["pkg-a"]))
    assert {:ok, %{code: 0}} = run_tool(two, ["install" | @quiet])
    after_a = census(store)
    refute File.exists?(Path.join(two, "node_modules/pkg-b"))

    # (b) a new tarball with a bin.
    tarball = Path.join(ctx.pkgs, "pkg-c-1.0.0.tgz")
    assert {:ok, %{code: 0}} = run_tool(one, ["install", tarball | @quiet])
    after_b = census(store)
    assert File.exists?(Path.join(one, "node_modules/.bin/pkg-c"))

    IO.puts("""

    store #{store}
      before:             #{before.files} files, .bin #{length(before.bin)}
      after (a) one less: #{after_a.files} files, .bin #{length(after_a.bin)}
      after (b) new bin:  #{after_b.files} files, .bin #{length(after_b.bin)}
    """)

    assert after_a == before
    assert after_b == before
  end
end
