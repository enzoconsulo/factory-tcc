defmodule Factory.Queue.ProvisionTest do
  @moduledoc """
  `Factory.Queue.Setup.provision/4` (FAB-503.5): what the installed dependencies still ask from
  the machine (a test runner's browsers) is provided before any agent, once per lockfile, in the
  place the dependencies live (the store of the lockfile, or the tree that installs its own). The
  runner is a double that records every call and, for the installer, builds `node_modules` in the
  directory it is called in; git is real. Nothing here downloads a browser.
  """

  use ExUnit.Case, async: true

  import ExUnit.CaptureLog

  alias Factory.Publishing.Worktree
  alias Factory.Queue.Setup
  alias Factory.Tools.Command

  setup do
    base = Path.join(System.tmp_dir!(), "prov-#{System.unique_integer([:positive])}")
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
    # A lockfile of its own per test: the memory of failures is per key and per place.
    write(
      root,
      "package-lock.json",
      ~s({"lockfileVersion": 3, "n": #{System.unique_integer([:positive])}}\n)
    )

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

  defp tree!(ctx, code) do
    {:ok, tree} =
      Worktree.ensure(ctx.root, ctx.id, code, base: ctx.wt, free_mb: fn _ -> {:ok, 100_000} end)

    tree
  end

  defp in_store?(dir), do: String.contains?(dir, "/_deps/")

  defp git_side(tree, name), do: Path.expand(git!(tree, ["rev-parse", "--git-path", name]), tree)

  # `npm …` builds `node_modules` (with Playwright when `playwright?`); any other program is a
  # provision command: recorded, and answered by `answer.(program, args)`.
  defp runner(opts \\ []) do
    playwright? = Keyword.get(opts, :playwright, true)
    npm = Keyword.get(opts, :npm, fn _dir -> :ok end)
    answer = Keyword.get(opts, :answer, fn _program, _args -> {:ok, %{code: 0, stdout: ""}} end)
    {:ok, calls} = Agent.start_link(fn -> [] end)

    run = fn dir, program, args ->
      Agent.update(calls, &(&1 ++ [{dir, program, args}]))

      if program == "npm",
        do: install(dir, npm, playwright?),
        else: answer.(program, args)
    end

    {run, fn -> Agent.get(calls, & &1) end}
  end

  defp install(dir, npm, playwright?) do
    npm.(dir)
    write(dir, "node_modules/pkg-a/index.js", "module.exports = 1\n")

    if playwright?,
      do: write(dir, "node_modules/@playwright/test/package.json", ~s({"name": "pw"}\n))

    {:ok, %{code: 0, stdout: ""}}
  end

  defp provisions(calls), do: for({dir, p, args} <- calls.(), p != "npm", do: {dir, p, args})

  defp refresh(ctx, tree, code, run, touched \\ ["src/a.js"]),
    do: Setup.refresh(ctx.root, tree, code, touched: touched, runner: run)

  test "1. the catalog, once per lockfile, in the store", ctx do
    {run, calls} = runner()
    one = tree!(ctx, "T-001")
    two = tree!(ctx, "T-002")

    assert refresh(ctx, one, "T-001", run) == :installed
    assert [{npm_dir, "npm", _}, {dir, "npx", ["playwright", "install"]}] = calls.()
    assert in_store?(npm_dir)
    assert dir == npm_dir

    assert refresh(ctx, two, "T-002", run) == :shared
    assert length(calls.()) == 2

    assert Setup.provision(ctx.root, one, "T-001", runner: run) == :fresh
    assert File.regular?(Path.join(dir, ".factory-provisioned"))
  end

  test "2. without the dependency, nothing", ctx do
    {run, calls} = runner(playwright: false)
    one = tree!(ctx, "T-001")

    assert refresh(ctx, one, "T-001", run) == :installed
    assert provisions(calls) == []
    assert Setup.provision(ctx.root, one, "T-001", runner: run) == :none
    assert [{_store, "npm", _}] = calls.()
  end

  test "3. the declaration wins and is generic; an empty one provides nothing", ctx do
    {run, calls} = runner()
    one = tree!(ctx, "T-001")
    write(one, "_management/ci.json", ~s({"provision": ["npx cypress install"]}))

    assert refresh(ctx, one, "T-001", run) == :installed
    assert [{_dir, "npx", ["cypress", "install"]}] = provisions(calls)

    two = tree!(ctx, "T-002")
    write(two, "_management/ci.json", ~s({"provision": []}))
    assert refresh(ctx, two, "T-002", run) == :shared
    assert Setup.provision(ctx.root, two, "T-002", runner: run) == :none
    assert length(provisions(calls)) == 1
  end

  test "3b. a declaration of the wrong shape counts as absent: the catalog", ctx do
    {run, calls} = runner()
    one = tree!(ctx, "T-001")
    write(one, "_management/ci.json", ~s({"provision": "x"}))

    assert refresh(ctx, one, "T-001", run) == :installed
    assert [{_dir, "npx", ["playwright", "install"]}] = provisions(calls)
  end

  test "3c. a tree without ci.json reads the one of the root", ctx do
    write(ctx.root, "_management/ci.json", ~s({"provision": ["npx cypress install"]}))
    git!(ctx.root, ["add", "-A"])
    git!(ctx.root, ["commit", "-m", "ci"])
    {run, calls} = runner()
    one = tree!(ctx, "T-001")
    File.rm!(Path.join(one, "_management/ci.json"))

    assert refresh(ctx, one, "T-001", run) == :installed
    assert [{_dir, "npx", ["cypress", "install"]}] = provisions(calls)
  end

  test "4. a tree that owns the manifest provides in itself, once", ctx do
    {run, calls} = runner()
    one = tree!(ctx, "T-001")

    assert refresh(ctx, one, "T-001", run, ["package.json"]) == :installed
    assert [{^one, "npm", _}, {^one, "npx", ["playwright", "install"]}] = calls.()
    assert File.regular?(git_side(one, "factory-provision"))

    assert refresh(ctx, one, "T-001", run, ["package.json"]) == :fresh
    assert length(calls.()) == 2
  end

  test "5. a new declaration with the same lockfile provides again, once", ctx do
    {run, calls} = runner(playwright: false)
    one = tree!(ctx, "T-001")
    assert refresh(ctx, one, "T-001", run) == :installed
    assert provisions(calls) == []

    write(one, "_management/ci.json", ~s({"provision": ["npx cypress install"]}))
    assert refresh(ctx, one, "T-001", run) == :fresh
    assert [{_dir, "npx", ["cypress", "install"]}] = provisions(calls)

    assert refresh(ctx, one, "T-001", run) == :fresh
    assert length(provisions(calls)) == 1
  end

  test "6. a failed provision only warns, keeps no mark, and stops after two", ctx do
    fail = fn _program, _args -> {:ok, %{code: 1, stdout: "Executable doesn't exist"}} end
    {run, calls} = runner(answer: fail)
    one = tree!(ctx, "T-001")

    log = capture_log(fn -> assert refresh(ctx, one, "T-001", run) == :installed end)
    assert log =~ "npx playwright install"
    assert log =~ "Executable doesn't exist"
    [{store, "npm", _} | _] = calls.()
    refute File.exists?(Path.join(store, ".factory-provisioned"))
    refute File.exists?(git_side(one, "factory-provision"))

    capture_log(fn -> assert refresh(ctx, one, "T-001", run) == :fresh end)
    assert length(provisions(calls)) == 2

    capture_log(fn -> assert refresh(ctx, one, "T-001", run) == :fresh end)
    assert length(provisions(calls)) == 2
    assert Setup.provision(ctx.root, one, "T-001", runner: run) == :failed
    assert length(provisions(calls)) == 2
  end

  test "6b. dependencies that failed: no provision command", ctx do
    npm_fails = fn dir, program, args ->
      send(self(), {:called, dir, program, args})
      {:ok, %{code: 1, stdout: "network"}}
    end

    one = tree!(ctx, "T-001")
    write(one, "_management/ci.json", ~s({"provision": ["npx playwright install"]}))

    capture_log(fn -> assert refresh(ctx, one, "T-001", npm_fails) == :failed end)
    calls = for {:called, _dir, program, _args} <- flush(), do: program
    assert calls != []
    assert Enum.all?(calls, &(&1 == "npm"))
  end

  test "7. two trees at once: one provision command", ctx do
    {run, calls} = runner(npm: fn _dir -> Process.sleep(300) end)
    trees = for code <- ["T-001", "T-002"], do: {code, tree!(ctx, code)}

    results =
      trees
      |> Enum.map(fn {code, tree} -> Task.async(fn -> refresh(ctx, tree, code, run) end) end)
      |> Task.await_many(30_000)

    assert Enum.sort(results) == [:installed, :shared]
    assert [{dir, "npx", ["playwright", "install"]}] = provisions(calls)
    assert in_store?(dir)
  end

  test "8. the real path, no double: a declared command runs and is marked", ctx do
    one = tree!(ctx, "T-001")
    write(one, "_management/ci.json", ~s({"provision": ["git --version"]}))

    assert Setup.provision(ctx.root, one, "T-001") == :provisioned
    assert File.regular?(git_side(one, "factory-provision"))
    assert Setup.provision(ctx.root, one, "T-001") == :fresh
  end

  test "the planner doctrine names the provision list and the replanning answer" do
    text = File.read!(Path.join([:code.priv_dir(:factory), "doctrine", "planner.md"]))

    assert text =~ ~s(`"provision"`)
    assert text =~ "npx playwright install chromium"
    assert text =~ "names the command that installs it"
    assert text =~ "adds the command to"
  end

  defp flush do
    receive do
      message -> [message | flush()]
    after
      0 -> []
    end
  end
end
