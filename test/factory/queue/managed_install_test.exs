defmodule Factory.Queue.ManagedInstallTest do
  @moduledoc """
  `Factory.Queue.ManagedInstall` (FAB-503.5): the one way a dependency command asked by an agent
  runs. The tree is unlinked from the dependency store before the installer, a dead install is
  cleaned at the entry of the next one, and one install per tree runs at a time. The installers
  are doubles; git is real.

  The installer through the machine's gate of heavy commands (FAB-503.7) is in
  `Factory.Queue.ManagedInstallGateTest`, a synchronous module: it sets a global key.
  """

  use ExUnit.Case, async: true

  alias Factory.Agents.Tools
  alias Factory.Publishing.Worktree
  alias Factory.Queue.ManagedInstall
  alias Factory.Queue.Setup
  alias Factory.Tools.Command
  alias Factory.Tools.Refusal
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
    assert opts[:timeout] <= 600_000 and opts[:timeout] > 540_000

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
    limit = Factory.Ecosystems.installer_timeout()
    assert killed.limit_ms <= limit and killed.limit_ms > limit - 60_000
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
    test = self()

    # Each runner tells the test it is inside and waits for a "go": proved by order, not by time.
    runner = fn dir, _program, _args, _opts ->
      send(test, {:inside, dir, self()})

      receive do
        :go -> ok()
      after
        10_000 -> flunk("the runner of #{dir} never got its go")
      end
    end

    start = fn tree ->
      Task.async(fn -> ManagedInstall.run(tree, "npm", ["install"], runner: runner) end)
    end

    one = Path.join(ctx.base, "one")
    two = Path.join(ctx.base, "two")
    File.mkdir_p!(one)
    File.mkdir_p!(two)

    tasks = [start.(one), start.(two)]
    assert_receive {:inside, ^one, a}, 10_000, "different trees: the first never got inside"

    assert_receive {:inside, ^two, b},
                   10_000,
                   "different trees: the installs waited for each other"

    for pid <- [a, b], do: send(pid, :go)
    Task.await_many(tasks, 30_000)

    tasks = [start.(one), start.(one)]
    assert_receive {:inside, ^one, first}, 10_000, "the same tree: neither install got inside"
    refute_receive {:inside, _, _}, 500, "the same tree: the two installs overlapped"
    send(first, :go)
    assert_receive {:inside, ^one, second}, 10_000, "the same tree: the second never got inside"
    send(second, :go)
    Task.await_many(tasks, 30_000)
  end

  test "5b. a caller holding the tree's lock enters again without waiting and keeps it", ctx do
    test = self()
    now = System.monotonic_time(:millisecond)

    assert :inner =
             ManagedInstall.exclusive(ctx.base, now, fn ->
               :inner = ManagedInstall.exclusive(ctx.base, now, fn -> :inner end)

               other =
                 Task.async(fn ->
                   ManagedInstall.exclusive(ctx.base, now + 200, fn -> send(test, :other) end)
                 end)

               assert Task.await(other) == {:error, :install_busy},
                      "the inner call let the lock go"

               :inner
             end)

    refute_received :other
  end

  describe "a refused command, a dead install, one limit per request (R-U14)" do
    # The trees of the project (`<wt>/<id>`): where a dead install's directory is set aside.
    defp asides(ctx),
      do:
        for(
          name <- File.ls!(Path.join(ctx.wt, to_string(ctx.id))),
          name =~ ".removing-",
          do: Path.join([ctx.wt, to_string(ctx.id), name])
        )

    test "a. a command refused before it started leaves no mark and nothing to clean", ctx do
      tree = tree!(ctx, "T-001")
      write(tree, "node_modules/own/a.js", "a")
      refused = fn _dir, _program, _args, _opts -> {:error, {:shell_metacharacters, "x@^1"}} end

      assert {:error, {:shell_metacharacters, "x@^1"}} =
               ManagedInstall.run(tree, "npm", ["install", "x@^1"], runner: refused)

      refute File.exists?(marker(tree)), "a refused command left the mark of a dead install"
      test = self()

      runner = fn dir, _program, _args, _opts ->
        send(test, {:own, File.exists?(Path.join(dir, "node_modules/own/a.js"))})
        ok()
      end

      assert {:ok, %{code: 0}} = ManagedInstall.run(tree, "npm", ["install"], runner: runner)
      assert_received {:own, true}, "the next request cleaned a tree nothing had touched"
      assert asides(ctx) == []
    end

    test "b. a dead install's node_modules is set aside by a rename, whole", ctx do
      tree = tree!(ctx, "T-001")
      for name <- ~w(a.js b.js), do: write(tree, "node_modules/own/" <> name, name)
      File.write!(marker(tree), "")
      test = self()

      runner = fn dir, _program, _args, _opts ->
        send(test, {:modules, File.exists?(Path.join(dir, "node_modules"))})
        ok()
      end

      assert {:ok, %{code: 0}} = ManagedInstall.run(tree, "npm", ["install"], runner: runner)
      assert_received {:modules, false}
      assert [aside] = asides(ctx)
      assert Path.basename(aside) =~ ~r/^T-001-node_modules\.removing-\d+-\d+$/
      assert File.ls!(Path.join(aside, "own")) |> Enum.sort() == ~w(a.js b.js)
    end

    # Two requests for the same tree at once, with a limit of `limit` ms; the first runner to be
    # called sleeps `first_ms`. Returns the results and the `timeout:` each called runner got, in
    # call order. Seconds, not the card's 600 ms: on Windows the git calls before the runner take
    # ~250 ms per request.
    defp two_requests(ctx, limit, first_ms) do
      tree = tree!(ctx, "T-001")
      {:ok, calls} = Agent.start_link(fn -> [] end)

      runner = fn _dir, _program, _args, opts ->
        first? = Agent.get_and_update(calls, &{&1 == [], &1 ++ [opts[:timeout]]})
        if first?, do: Process.sleep(first_ms)
        ok()
      end

      opts = [runner: runner, limit_ms: limit, floor_ms: 100]

      results =
        [1, 2]
        |> Enum.map(fn _ ->
          Task.async(fn -> ManagedInstall.run(tree, "npm", ["ci"], opts) end)
        end)
        |> Task.await_many(30_000)

      {tree, results, Agent.get(calls, & &1)}
    end

    test "c. the wait for the tree's lock counts against the second request's limit", ctx do
      {_tree, results, [first, second]} = two_requests(ctx, 5_000, 1_000)
      assert Enum.all?(results, &match?({:ok, %{code: 0}}, &1)), inspect(results)
      assert first <= 5_000
      assert second <= 4_050, "the second runner got #{second} ms after waiting ~1000"
    end

    test "d. with less than the floor left the runner is not called and no mark stays", ctx do
      {tree, results, calls} = two_requests(ctx, 2_000, 1_990)
      assert length(calls) == 1, "the second runner was called with #{inspect(calls)}"
      assert {:error, :install_busy} in results, inspect(results)
      refute File.exists?(marker(tree))
    end

    test "e. a request that cannot get the tree within its limit answers busy, never running",
         ctx do
      tree = tree!(ctx, "T-001")
      test = self()

      holder = fn _dir, _program, _args, _opts ->
        send(test, :holding)
        Process.sleep(3_000)
        ok()
      end

      first =
        Task.async(fn ->
          ManagedInstall.run(tree, "npm", ["ci"], runner: holder, limit_ms: 10_000, floor_ms: 100)
        end)

      assert_receive :holding, 10_000, "the first request never got the tree"

      second = fn _dir, _program, _args, _opts ->
        send(test, :second_ran)
        ok()
      end

      started = System.monotonic_time(:millisecond)

      assert {:error, :install_busy} =
               ManagedInstall.run(tree, "npm", ["ci"],
                 runner: second,
                 limit_ms: 1_000,
                 floor_ms: 100
               )

      took = System.monotonic_time(:millisecond) - started
      assert took < 2_000, "busy after #{took} ms: the second one waited for the holder"
      refute_received :second_ran
      assert {:ok, %{code: 0}} = Task.await(first, 10_000)
    end
  end

  describe "the tree the agent installed in is set up again (R-Z18)" do
    defp own_install(dir, _program, _args, _opts) do
      write(Path.join(dir, "node_modules"), "own/index.js", "own
")
      ok()
    end

    defp failed(dir, program, args, opts) do
      _ = own_install(dir, program, args, opts)
      {:ok, %{code: 1, stdout: "", stderr: "ERR", duration_ms: 1, reason: :normal}}
    end

    defp cut(_dir, _program, _args, opts),
      do:
        {:ok,
         %{
           code: nil,
           stdout: "",
           stderr: "",
           duration_ms: 9,
           limit_ms: opts[:timeout],
           reason: :timeout
         }}

    defp linked!(ctx, code) do
      tree = tree!(ctx, code)

      refresh = fn ->
        Setup.refresh(ctx.root, tree, code, touched: ["src/a.js"], runner: &store_installer/3)
      end

      assert refresh.() in [:installed, :shared]
      assert refresh.() == :fresh
      {tree, refresh}
    end

    test "6. an install that keeps the lockfile: the next refresh links the tree to the store again",
         ctx do
      {tree, refresh} = linked!(ctx, "T-001")
      modules = Path.join(tree, "node_modules")

      assert {:ok, %{code: 0}} = ManagedInstall.run(tree, "npm", ["ci"], runner: &own_install/4)
      refute links?(modules)

      assert refresh.() == :shared
      assert links?(modules)
      assert File.exists?(Path.join(modules, ".factory-shared"))
      refute File.exists?(Path.join(modules, "own")), "the agent's own directory stayed"
      assert refresh.() == :fresh
    end

    test "7. an install that fails or is cut: the next refresh sets the tree up again", ctx do
      for {runner, code} <- [{&failed/4, "T-001"}, {&cut/4, "T-002"}] do
        {tree, refresh} = linked!(ctx, code)
        assert {:ok, _} = ManagedInstall.run(tree, "npm", ["ci"], runner: runner)
        assert refresh.() == :shared, "#{code}: the half install stayed in place"
        assert links?(Path.join(tree, "node_modules"))
      end
    end

    test "8. no agent install: the second refresh is fresh", ctx do
      {_tree, refresh} = linked!(ctx, "T-001")
      assert refresh.() == :fresh
    end

    test "9. a declared setup runs again once after an agent's install", ctx do
      stages = [
        %{name: "setup", command: "npm run boot"},
        %{name: "tests", command: "git status"}
      ]

      write(ctx.root, "_management/ci.json", Jason.encode!(%{stages: stages}))
      git!(ctx.root, ["add", "-A"])
      git!(ctx.root, ["commit", "-m", "declare ci"])
      tree = tree!(ctx, "T-001")
      {:ok, log} = Agent.start_link(fn -> 0 end)

      runner = fn _dir, "npm", ["run", "boot"] ->
        Agent.update(log, &(&1 + 1))
        {:ok, %{code: 0, stdout: ""}}
      end

      refresh = fn ->
        Setup.refresh(ctx.root, tree, "T-001", touched: ["src/a.js"], runner: runner)
      end

      assert refresh.() == :installed
      assert refresh.() == :fresh
      assert {:ok, %{code: 0}} = ManagedInstall.run(tree, "npm", ["ci"], runner: &own_install/4)
      assert refresh.() == :installed
      assert refresh.() == :fresh
      assert Agent.get(log, & &1) == 2
    end
  end

  describe "a Python installer runs in the tree's own environment (R-U16)" do
    # Every call as `{program, args, activate}`; `uv venv` answers `venv_code`, the rest succeed.
    defp recorded(tree, program, args, venv_code \\ 0) do
      {:ok, log} = Agent.start_link(fn -> [] end)

      runner = fn _dir, p, a, opts ->
        Agent.update(log, &(&1 ++ [{p, a, opts[:activate]}]))
        {:ok, result} = ok()
        if [p | a] == ~w(uv venv --seed), do: {:ok, %{result | code: venv_code}}, else: ok()
      end

      {ManagedInstall.run(tree, program, args, runner: runner), Agent.get(log, & &1)}
    end

    test "a. no .venv: the environment is created first, both calls activated", ctx do
      tree = tree!(ctx, "T-001")
      pip = ~w(-m pip install -r r.txt)

      assert {{:ok, %{code: 0}}, calls} = recorded(tree, "python", pip)
      assert calls == [{"uv", ["venv", "--seed"], true}, {"python", pip, true}]
    end

    test "b. with a .venv: only the command", ctx do
      tree = tree!(ctx, "T-001")
      write(tree, ".venv/pyvenv.cfg", "home = x\n")

      assert {{:ok, %{code: 0}}, [{"python", _, true}]} =
               recorded(tree, "python", ~w(-m pip install -r r.txt))
    end

    test "c. the environment cannot be created: the command does not run, the failure returns",
         ctx do
      tree = tree!(ctx, "T-001")

      assert {{:ok, %{code: 1}}, [{"uv", ["venv", "--seed"], true}]} =
               recorded(tree, "python", ~w(-m pip install x), 1)
    end

    test "d. a flag that installs outside the tree is refused: no call, no mark", ctx do
      tree = tree!(ctx, "T-001")

      assert {{:error, {:outside_env, "--system"} = reason}, []} =
               recorded(tree, "uv", ~w(pip install --system x))

      refute File.exists?(marker(tree)), "a refused command left the mark of a dead install"

      assert Refusal.message(reason) ==
               "this installs outside the tree's environment (--system); " <>
                 "install into the tree: drop the flag"
    end

    test "e. npm install runs as before, now activated", ctx do
      tree = tree!(ctx, "T-001")

      assert {{:ok, %{code: 0}}, [{"npm", ["install"], true}]} =
               recorded(tree, "npm", ["install"])
    end
  end
end
