defmodule Factory.Queue.SetupTest do
  @moduledoc """
  `Factory.Queue.Setup.refresh/4` on the project's main tree itself (FAB-503.5): the tree IS the
  root, so an Elixir tree must not "copy" `deps` and `_build` from itself (the copy removes the
  target first, which is the source). Git is real; the installer is a double.
  """

  use ExUnit.Case, async: true

  import ExUnit.CaptureLog

  alias Factory.Publishing.Worktree
  alias Factory.Queue.Setup
  alias Factory.Tools.Command

  setup do
    root = Path.join(System.tmp_dir!(), "setup-#{System.unique_integer([:positive])}")
    File.mkdir_p!(root)
    on_exit(fn -> File.rm_rf(root) end)

    git!(root, ["init", "-b", "main"])
    git!(root, ["config", "user.email", "factory@test.local"])
    git!(root, ["config", "user.name", "Factory Test"])
    write(root, ".gitignore", "deps/\n_build/\n")
    write(root, "mix.exs", "defmodule X.MixProject do\nend\n")
    write(root, "mix.lock", "%{}\n")
    git!(root, ["add", "-A"])
    git!(root, ["commit", "-m", "elixir project"])

    %{root: root}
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

  test "4. the root does not copy its deps from itself: they stay and the installer runs",
       %{root: root} do
    write(root, "deps/jason/mix.exs", "jason\n")
    write(root, "_build/test/lib/jason/ebin/x.beam", "beam\n")
    {:ok, log} = Agent.start_link(fn -> [] end)

    runner = fn dir, program, args ->
      Agent.update(log, &(&1 ++ [{dir, program, args}]))
      {:ok, %{code: 0, stdout: ""}}
    end

    # The same directory spelt another way (a trailing slash) is still the root.
    assert Setup.refresh(root, root <> "/", "main", touched: [], runner: runner) == :installed

    assert [{_dir, "mix", ["deps.get"]}] = Agent.get(log, & &1)
    assert File.read!(Path.join(root, "deps/jason/mix.exs")) == "jason\n"
    assert File.read!(Path.join(root, "_build/test/lib/jason/ebin/x.beam")) == "beam\n"
  end

  describe "forget/1 (FAB-503.5)" do
    test "a. a fingerprint that cannot be removed is said, with the tree, and is still :ok",
         %{root: root} do
      state = Path.expand(git!(root, ["rev-parse", "--git-path", "factory-setup"]), root)
      File.mkdir_p!(Path.join(state, "inside"))

      log = capture_log(fn -> assert Setup.forget(root) == :ok end)
      assert log =~ "setup: could not forget the fingerprint of #{root}"
    end

    test "b. no fingerprint at all is :ok and says nothing", %{root: root} do
      # Not `== ""`: an async neighbour's log may land in the capture (ExUnit.CaptureLog docs).
      refute capture_log(fn -> assert Setup.forget(root) == :ok end) =~ "could not forget"
    end
  end

  describe "an agent's own node_modules (FAB-503.5)" do
    setup do
      base = Path.join(System.tmp_dir!(), "setup-nm-#{System.unique_integer([:positive])}")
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

      id = System.unique_integer([:positive])
      opts = [base: wt, free_mb: fn _ -> {:ok, 100_000} end]
      {:ok, tree} = Worktree.ensure(root, id, "T-001", opts)
      %{root: root, tree: tree, id: id, wt_opts: opts, trees: Path.join(wt, to_string(id))}
    end

    defp store_installer(dir, _program, _args) do
      write(dir, "node_modules/vitest/package.json", ~s({"name": "vitest"}\n))
      write(dir, "node_modules/.package-lock.json", "{}\n")
      {:ok, %{code: 0, stdout: ""}}
    end

    defp refresh(ctx),
      do:
        Setup.refresh(ctx.root, ctx.tree, "T-001",
          touched: ["src/a.js"],
          runner: &store_installer/3
        )

    defp asides(trees),
      do: for(name <- File.ls!(trees), name =~ ".removing-", do: Path.join(trees, name))

    defp own!(ctx) do
      :ok = Setup.forget(ctx.tree)
      :ok = Setup.detach(ctx.tree)
      for name <- ~w(a.js b.js c.js), do: write(ctx.tree, "node_modules/own/" <> name, name)
    end

    test "1. the tree's own node_modules is set aside among the trees, whole, and the tree is linked",
         ctx do
      assert refresh(ctx) == :installed
      own!(ctx)

      assert refresh(ctx) == :shared
      modules = Path.join(ctx.tree, "node_modules")
      assert File.exists?(Path.join(modules, ".factory-shared"))
      refute File.exists?(Path.join(modules, "own"))

      assert [aside] = asides(ctx.trees)
      assert Path.basename(aside) =~ ~r/^T-001-node_modules\.removing-\d+-\d+$/
      assert File.ls!(Path.join(aside, "own")) |> Enum.sort() == ~w(a.js b.js c.js)
    end

    test "2. the sweep of the leftovers deletes the set-aside directory", ctx do
      assert refresh(ctx) == :installed
      own!(ctx)
      assert refresh(ctx) == :shared
      assert [_aside] = asides(ctx.trees)

      assert Worktree.discard_leftovers(ctx.id, ctx.wt_opts) == :ok
      assert asides(ctx.trees) == []
    end

    test "3. a shared node_modules (links only) is linked again with no leftover", ctx do
      assert refresh(ctx) == :installed
      :ok = Setup.forget(ctx.tree)

      assert refresh(ctx) == :shared
      assert asides(ctx.trees) == []
    end

    @tag skip: not match?({:win32, _}, :os.type())
    test "5. the junction target keeps the drive in the case the commands receive; the store reads through it",
         ctx do
      assert refresh(ctx) == :installed
      :ok = Setup.forget(ctx.tree)
      assert refresh(ctx) == :shared

      {:ok, %{code: 0, stdout: listing}} =
        Command.run(ctx.tree, "cmd", ["/c", "dir", "/AL", "node_modules"])

      assert [_ | _] = targets = Regex.scan(~r/\[([A-Za-z]):\\/, listing)
      assert Enum.all?(targets, fn [_, drive] -> drive =~ ~r/[A-Z]/ end)

      {:ok, %{code: 0, stdout: out}} =
        Command.run(ctx.tree, "cmd", ["/c", "type", "node_modules\\vitest\\package.json"])

      assert out =~ "vitest"
    end

    test "4. discard/1 deletes a set-aside directory with a junction in it, not what it points to",
         ctx do
      target = Path.join(ctx.trees, "kept")
      write(target, "pkg/index.js", "kept")
      aside = Path.join(ctx.trees, "T-001-node_modules.removing-1-2")
      write(aside, "own/a.js", "a")
      link = Path.join(aside, "pkg")

      if match?({:win32, _}, :os.type()) do
        win = &String.replace(&1, "/", "\\")
        args = ["/c", "mklink", "/J", win.(link), win.(target)]
        {:ok, %{code: 0}} = Command.run(ctx.trees, "cmd", args)
      else
        :ok = File.ln_s(target, link)
      end

      assert File.read!(Path.join(link, "pkg/index.js")) == "kept"
      assert Worktree.discard(aside) == :ok
      refute File.exists?(aside)
      assert File.read!(Path.join(target, "pkg/index.js")) == "kept"
    end
  end

  describe "the declared setup of a tree (FAB-503.5)" do
    setup %{root: root} do
      wt = root <> "-wt"
      File.mkdir_p!(wt)
      on_exit(fn -> File.rm_rf(wt) end)

      opts = [base: wt, free_mb: fn _ -> {:ok, 100_000} end]
      {:ok, tree} = Worktree.ensure(root, System.unique_integer([:positive]), "T-001", opts)
      {:ok, log} = Agent.start_link(fn -> [] end)
      %{tree: tree, log: log}
    end

    defp declare(dir, command),
      do:
        write(
          dir,
          "_management/ci.json",
          Jason.encode!(%{stages: [%{name: "setup", command: command}]})
        )

    # What ran, in the tree, as `{program, args}`; every run succeeds.
    defp ran(%{root: root, tree: tree, log: log}) do
      runner = fn dir, program, args ->
        Agent.update(log, &(&1 ++ [{Path.expand(dir), program, args}]))
        {:ok, %{code: 0, stdout: ""}}
      end

      Setup.refresh(root, tree, "T-001", touched: [], runner: runner)

      for {dir, program, args} <- Agent.get(log, & &1),
          dir == Path.expand(tree),
          do: {program, args}
    end

    test "a. the root has no ci.json: the tree's own setup runs in the tree", ctx do
      declare(ctx.tree, "python -m pip install -r requirements-dev.txt")

      assert ran(ctx) == [
               {"uv", ~w(venv --seed)},
               {"python", ~w(-m pip install -r requirements-dev.txt)}
             ]
    end

    test "b. the root and the tree declare different setups: the tree's runs", ctx do
      declare(ctx.root, "npm run root-boot")
      declare(ctx.tree, "npm run tree-boot")
      assert ran(ctx) == [{"npm", ["run", "tree-boot"]}]
    end

    test "c. the tree has no ci.json: the root's setup runs", ctx do
      declare(ctx.root, "npm run root-boot")
      assert ran(ctx) == [{"npm", ["run", "root-boot"]}]
    end

    test "d. an invalid ci.json in the tree is no stage, not the root's: the defaults run", ctx do
      declare(ctx.root, "npm run root-boot")
      write(ctx.tree, "_management/ci.json", ~s({"stages": "x"}))
      capture_log(fn -> assert ran(ctx) == [{"mix", ["deps.get"]}] end)
    end

    test "f. a declared pip setup in a tree with no .venv: the environment first, all activated",
         ctx do
      declare(ctx.tree, "python -m pip install -r requirements-dev.txt")

      runner = fn dir, program, args, opts ->
        Agent.update(ctx.log, &(&1 ++ [{Path.expand(dir), program, args, opts[:activate]}]))
        {:ok, %{code: 0, stdout: ""}}
      end

      assert Setup.refresh(ctx.root, ctx.tree, "T-001", touched: [], runner: runner) == :installed

      assert [
               {_, "uv", ["venv", "--seed"], true},
               {_, "python", ~w(-m pip install -r requirements-dev.txt), true}
             ] = Agent.get(ctx.log, & &1)
    end

    test "g. a declared setup that installs outside the tree fails with the sentence", ctx do
      declare(ctx.tree, "uv pip install --system -r requirements-dev.txt")

      log =
        capture_log(fn ->
          assert Setup.refresh(ctx.root, ctx.tree, "T-001", touched: [], runner: &unexpected/3) ==
                   :failed
        end)

      assert log =~ "this installs outside the tree's environment (--system)"
    end

    defp unexpected(_dir, program, args), do: flunk("ran #{program} #{inspect(args)}")
  end

  describe "a declared setup with no lockfile (R-U17)" do
    setup %{root: root} do
      wt = root <> "-wt"
      File.mkdir_p!(wt)
      on_exit(fn -> File.rm_rf(wt) end)

      opts = [base: wt, free_mb: fn _ -> {:ok, 100_000} end]
      {:ok, tree} = Worktree.ensure(root, System.unique_integer([:positive]), "T-001", opts)
      %{tree: tree}
    end

    # `{outcome, the programs that ran}`; every run succeeds.
    defp again(%{root: root, tree: tree}) do
      {:ok, log} = Agent.start_link(fn -> [] end)

      runner = fn _dir, program, _args ->
        Agent.update(log, &(&1 ++ [program]))
        {:ok, %{code: 0, stdout: ""}}
      end

      {Setup.refresh(root, tree, "T-001", touched: [], runner: runner), Agent.get(log, & &1)}
    end

    test "a. the requirements file the command names: changed, installed again", ctx do
      declare(ctx.tree, "python -m pip install -r requirements-dev.txt")
      write(ctx.tree, "requirements-dev.txt", "pytest\n")

      assert {:installed, [_ | _]} = again(ctx)
      assert again(ctx) == {:fresh, []}
      write(ctx.tree, "requirements-dev.txt", "pytest\nhttpx\n")
      assert {:installed, [_ | _]} = again(ctx)
    end

    test "b. `pip install -e .` with no uv.lock: the pyproject.toml it reads", ctx do
      declare(ctx.tree, "python -m pip install -e .")
      write(ctx.tree, "pyproject.toml", "[project]\nname = \"x\"\n")

      assert {:installed, [_ | _]} = again(ctx)
      assert again(ctx) == {:fresh, []}
      write(ctx.tree, "pyproject.toml", "[project]\nname = \"x\"\ndependencies = [\"httpx\"]\n")
      assert {:installed, [_ | _]} = again(ctx)
    end

    test "c. `npm ci` with its lockfile: package.json alone changes nothing", ctx do
      declare(ctx.tree, "npm ci")
      write(ctx.tree, "package-lock.json", "{}\n")
      write(ctx.tree, "package.json", "{}\n")

      assert {:installed, ["npm"]} = again(ctx)
      write(ctx.tree, "package.json", ~s({"name": "x"}\n))
      assert again(ctx) == {:fresh, []}
    end

    test "d. the default `uv sync`: pyproject.toml alone changes nothing", ctx do
      write(ctx.tree, "uv.lock", "version = 1\n")
      write(ctx.tree, "pyproject.toml", "[project]\nname = \"x\"\n")

      assert {:installed, [_ | _]} = again(ctx)
      write(ctx.tree, "pyproject.toml", "[project]\nname = \"y\"\n")
      assert again(ctx) == {:fresh, []}
    end

    test "e. a fingerprint kept by the formula before R-U17 still holds for `c`", ctx do
      declare(ctx.tree, "npm ci")
      write(ctx.tree, "package-lock.json", "{}\n")
      write(ctx.tree, "package.json", "{}\n")

      before =
        :sha256
        |> :crypto.hash(["npm ci", 0, Setup.lock_digest(ctx.tree)])
        |> Base.encode16(case: :lower)

      state = Path.expand(git!(ctx.tree, ["rev-parse", "--git-path", "factory-setup"]), ctx.tree)
      File.mkdir_p!(Path.dirname(state))
      File.write!(state, before)

      assert again(ctx) == {:fresh, []}
    end
  end
end
