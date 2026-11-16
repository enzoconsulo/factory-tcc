defmodule Factory.Queue.ManagedInstallTest do
  @moduledoc """
  `Factory.Queue.ManagedInstall` (FAB-503.5): the one way a dependency command asked by an agent
  runs. The tree is unlinked from the dependency store before the installer, a dead install is
  cleaned at the entry of the next one, and one install per tree runs at a time. The installers
  are doubles; git is real.
  """

  use ExUnit.Case, async: true

  alias Factory.Agents.Tools
  alias Factory.Publishing.Worktree
  alias Factory.Queue.ManagedInstall
  alias Factory.Queue.Setup
  alias Factory.Tools.Command
  alias Factory.Tools.ReportResult

  setup do
    base =
      Path.join(System.tmp_dir!(), "minst-#{System.pid()}-#{System.unique_integer([:positive])}")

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

    %{base: base, root: root, wt: wt, id: System.unique_integer([:positive])}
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

  defp store(ctx, tree),
    do: Path.join([ctx.wt, to_string(ctx.id), "_deps", Setup.lock_digest(tree)])

  # The store installer of `Setup` (three arguments): a fake `node_modules` with a `.bin`.
  defp store_installer(dir, _program, _args) do
    modules = Path.join(dir, "node_modules")
    write(modules, "vitest/package.json", ~s({"name": "vitest"}\n))
    write(modules, "vitest/index.js", "module.exports = 1\n")
    write(modules, "@scope/pkg-b/package.json", ~s({"name": "@scope/pkg-b"}\n))
    write(modules, ".bin/vitest", "#!/bin/sh\n")
    write(modules, ".bin/vitest.cmd", "@echo off\n")
    write(modules, ".package-lock.json", "{}\n")
    {:ok, %{code: 0, stdout: ""}}
  end

  # Every path under `dir` with its content (a directory is `:dir`), links not followed.
  defp listing(dir) do
    dir
    |> walk("")
    |> Enum.sort()
  end

  defp walk(dir, rel) do
    {:ok, names} = File.ls(dir)

    Enum.flat_map(names, fn name ->
      path = Path.join(dir, name)
      child = Path.join(rel, name)

      case File.lstat(path) do
        {:ok, %File.Stat{type: :directory}} -> [{child, :dir} | walk(path, child)]
        {:ok, %File.Stat{type: :symlink}} -> [{child, :link}]
        {:ok, _} -> [{child, File.read!(path)}]
      end
    end)
  end

  defp links?(dir) do
    case File.ls(dir) do
      {:ok, names} ->
        Enum.any?(
          names,
          &match?({:ok, %File.Stat{type: :symlink}}, File.lstat(Path.join(dir, &1)))
        )

      {:error, _} ->
        false
    end
  end

  defp marker(tree),
    do: Path.expand(git!(tree, ["rev-parse", "--git-path", "factory-installing"]), tree)

  defp ok, do: {:ok, %{code: 0, stdout: "", stderr: "", duration_ms: 1, reason: :normal}}

  test "2. an agent's `npm install` in a linked tree runs unlinked and leaves the store as it was",
       ctx do
    one = tree!(ctx, "T-001")
    two = tree!(ctx, "T-002")
    installer = &store_installer/3
    refresh = &Setup.refresh(ctx.root, &1, &2, touched: ["src/a.js"], runner: installer)
    assert refresh.(one, "T-001") == :installed
    assert refresh.(two, "T-002") == :shared
    assert links?(Path.join(two, "node_modules"))

    store = store(ctx, two)
    before = listing(store)
    test = self()

    runner = fn dir, program, argv, opts ->
      modules = Path.join(dir, "node_modules")

      send(
        test,
        {:ran, dir, program, argv, opts,
         %{links?: links?(modules), shared?: File.exists?(Path.join(modules, ".factory-shared"))}}
      )

      write(modules, ".bin/tsc", "#!/bin/sh\n")
      ok()
    end

    {:ok, collector} = ReportResult.start_collector()
    {:ok, tools} = Tools.build("builder", two, [], collector, runner: runner)

    assert {:ok, %{code: 0}} = tools["run"].(%{"program" => "npm", "args" => ["install"]}, two)
    assert_received {:ran, ^two, "npm", ["install"], opts, seen}
    assert seen == %{links?: false, shared?: false}
    assert opts[:timeout] == 600_000

    assert listing(store) == before
    refute File.exists?(Path.join(store, "node_modules/.bin/tsc"))
    assert File.regular?(Path.join(two, "node_modules/.bin/tsc"))
  end

  test "4. a dead install's mark: the next one starts from no node_modules; a success removes it",
       ctx do
    tree = tree!(ctx, "T-001")
    write(tree, "node_modules/half/index.js", "half\n")
    mark = marker(tree)
    File.write!(mark, "")
    test = self()

    runner = fn dir, _program, _args, _opts ->
      send(test, {:found, File.exists?(Path.join(dir, "node_modules")), File.exists?(mark)})
      ok()
    end

    assert {:ok, %{code: 0} = done} =
             ManagedInstall.run(tree, "npm", ["install"], runner: runner)

    refute Map.has_key?(done, :installer), "a command that ended normally does not change"
    assert_received {:found, false, true}
    refute File.exists?(mark)

    timeout = fn _dir, _program, _args, opts ->
      {:ok,
       %{
         code: nil,
         stdout: "",
         stderr: "",
         duration_ms: 9,
         limit_ms: opts[:timeout],
         reason: :timeout
       }}
    end

    assert {:ok, %{reason: :timeout} = killed} =
             ManagedInstall.run(tree, "npm", ["ci"], runner: timeout)

    assert killed.installer == true, "the result says it was a dependency command"
    assert killed.limit_ms == Factory.Ecosystems.installer_timeout()
    assert File.exists?(mark)
  end

  test "4b. a dead Python install: the next one starts without the half `.venv` (install_dirs, not share)",
       ctx do
    tree = tree!(ctx, "T-001")
    write(tree, ".venv/lib/half.py", "half
")
    File.write!(marker(tree), "")
    test = self()

    runner = fn dir, _program, _args, _opts ->
      send(test, {:venv, File.exists?(Path.join(dir, ".venv"))})
      ok()
    end

    assert {:ok, %{code: 0}} = ManagedInstall.run(tree, "uv", ["sync"], runner: runner)
    assert_received {:venv, false}, "the half .venv of the dead install was still there"
  end

  test "5. one install per tree at a time; different trees run side by side", ctx do
    {:ok, spans} = Agent.start_link(fn -> [] end)

    runner = fn dir, _program, _args, _opts ->
      started = System.monotonic_time(:millisecond)
      Process.sleep(300)
      Agent.update(spans, &[{dir, started, System.monotonic_time(:millisecond)} | &1])
      ok()
    end

    run_two = fn trees ->
      Agent.update(spans, fn _ -> [] end)

      trees
      |> Enum.map(
        &Task.async(fn -> ManagedInstall.run(&1, "npm", ["install"], runner: runner) end)
      )
      |> Task.await_many(30_000)

      [{_, a0, a1}, {_, b0, b1}] = Agent.get(spans, & &1)
      a0 < b1 and b0 < a1
    end

    one = Path.join(ctx.base, "one")
    two = Path.join(ctx.base, "two")
    File.mkdir_p!(one)
    File.mkdir_p!(two)

    refute run_two.([one, one]), "the same tree: the two installs overlapped"
    assert run_two.([one, two]), "different trees: the installs waited for each other"
  end

  describe "an installer goes through the machine's gate of heavy commands (FAB-503.7)" do
    setup do
      previous = Application.get_env(:factory, :machine_free_memory)
      Application.put_env(:factory, :machine_free_memory, fn -> 500 end)
      on_exit(fn -> Application.put_env(:factory, :machine_free_memory, previous) end)
      :ok
    end

    test "with the memory tight it waits for the slot held by another heavy command", ctx do
      tree = tree!(ctx, "T-002")
      test = self()

      holder =
        Task.async(fn ->
          Factory.Capacity.heavy(fn ->
            send(test, :held)

            receive do
              :release -> :ok
            end
          end)
        end)

      assert_receive :held, 2_000

      runner = fn _tree, _program, _args, _opts ->
        send(test, :installing)
        {:ok, %{code: 0, stdout: "", stderr: "", duration_ms: 1, reason: :normal}}
      end

      install = Task.async(fn -> ManagedInstall.run(tree, "npm", ["install"], runner: runner) end)
      refute_receive :installing, 700

      send(holder.pid, :release)
      assert_receive :installing, 3_000
      assert {:ok, %{code: 0}} = Task.await(install, 5_000)
      Task.await(holder)
    end
  end
end
