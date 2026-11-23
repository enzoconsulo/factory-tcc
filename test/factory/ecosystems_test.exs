defmodule Factory.EcosystemsTest do
  @moduledoc """
  `Factory.Ecosystems`: the lockfiles of each ecosystem and the installer that a worktree gets
  when `_management/ci.json` declares no `setup` stage (FAB-503.5).
  """

  use ExUnit.Case, async: true

  alias Factory.Ecosystems

  setup do
    dir = Path.join(System.tmp_dir!(), "eco-#{System.unique_integer([:positive])}")
    File.mkdir_p!(dir)
    on_exit(fn -> File.rm_rf(dir) end)
    %{dir: dir}
  end

  defp touch(dir, names), do: Enum.each(names, &File.write!(Path.join(dir, &1), "x"))
  defp commands(dir), do: dir |> Ecosystems.setup() |> Enum.map(& &1.command)

  test "every entry declares its lockfiles and its setup" do
    for ecosystem <- Ecosystems.catalog() do
      assert is_list(ecosystem.lockfiles)
      assert is_list(ecosystem.setup)

      assert Enum.all?(ecosystem.setup, fn {lockfile, _command} ->
               lockfile in ecosystem.lockfiles
             end)
    end
  end

  test "the default installer follows the lockfile at the root", %{dir: dir} do
    cases = [
      {"package-lock.json", "npm ci --prefer-offline --no-audit --no-fund"},
      {"pnpm-lock.yaml", "pnpm install --frozen-lockfile"},
      {"uv.lock", "uv sync"},
      {"mix.lock", "mix deps.get"}
    ]

    for {lockfile, command} <- cases do
      sub = Path.join(dir, lockfile)
      File.mkdir_p!(sub)
      touch(sub, [lockfile])
      assert commands(sub) == [command], lockfile
    end
  end

  test "no lockfile, no installer; a lockfile without an installer neither", %{dir: dir} do
    assert Ecosystems.setup(dir) == []
    touch(dir, ["Cargo.lock"])
    assert Ecosystems.setup(dir) == []
  end

  test "one installer per ecosystem: an Elixir project with npm assets gets both", %{dir: dir} do
    touch(dir, ["mix.lock", "package-lock.json", "pnpm-lock.yaml"])

    assert commands(dir) == [
             "mix deps.get",
             "npm ci --prefer-offline --no-audit --no-fund"
           ]
  end

  test "what may be shared instead of installed" do
    assert Ecosystems.by_id(:node).share == {:link, ["node_modules"]}
    assert Ecosystems.by_id(:elixir).share == {:copy, ["deps", "_build"]}
    assert Ecosystems.by_id(:python).share == :none
  end

  test "what the installer writes in the tree (install_dirs): never empty when :managed, and holds share" do
    assert Ecosystems.by_id(:elixir).install_dirs == ["deps", "_build"]
    assert Ecosystems.by_id(:node).install_dirs == ["node_modules"]
    assert Ecosystems.by_id(:python).install_dirs == [".venv"]

    for ecosystem <- Ecosystems.catalog() do
      case ecosystem.deps do
        :managed -> assert ecosystem.install_dirs != [], "#{ecosystem.id} installs nowhere"
        :toolchain -> assert ecosystem.install_dirs == [], "#{ecosystem.id} has no installer"
      end

      case ecosystem.share do
        {_how, dirs} ->
          assert dirs -- ecosystem.install_dirs == [],
                 "#{ecosystem.id} shares what its installer does not write"

        :none ->
          :ok
      end
    end
  end

  test "lockfiles/0 and manifests/0 cover every entry" do
    assert "package-lock.json" in Ecosystems.lockfiles()
    assert "uv.lock" in Ecosystems.lockfiles()
    assert "mix.lock" in Ecosystems.lockfiles()
    assert "package.json" in Ecosystems.manifests()
    assert "mix.exs" in Ecosystems.manifests()
    refute ".csproj" in Ecosystems.manifests()
  end

  describe "what the installed dependencies ask from the machine (provision/1)" do
    test "the Playwright test runner asks for its browsers", %{dir: dir} do
      File.mkdir_p!(Path.join(dir, "node_modules/@playwright/test"))
      assert Ecosystems.provision(dir) == ["npx playwright install"]
    end

    test "both Playwright packages: one command", %{dir: dir} do
      File.mkdir_p!(Path.join(dir, "node_modules/@playwright/test"))
      File.mkdir_p!(Path.join(dir, "node_modules/playwright"))
      assert Ecosystems.provision(dir) == ["npx playwright install"]
    end

    test "without them, nothing; an Elixir project neither", %{dir: dir} do
      assert Ecosystems.provision(dir) == []

      File.mkdir_p!(Path.join(dir, "node_modules/vitest"))
      assert Ecosystems.provision(dir) == []

      elixir = Path.join(dir, "elixir")
      File.mkdir_p!(Path.join(elixir, "deps/phoenix"))
      touch(elixir, ["mix.exs", "mix.lock"])
      assert Ecosystems.provision(elixir) == []
    end

    test "every entry declares its provision pairs; only Node has one today" do
      for ecosystem <- Ecosystems.catalog() do
        assert is_list(ecosystem.provision)

        assert Enum.all?(
                 ecosystem.provision,
                 &match?({path, cmd} when is_binary(path) and is_binary(cmd), &1)
               )
      end

      assert Ecosystems.by_id(:python).provision == []
    end
  end

  describe "installers an agent may run by hand (FAB-305.4)" do
    test "installers/1 answers by the atom or by the string a ci.json declares" do
      assert Ecosystems.installers(:elixir) == ["mix deps.get"]

      assert Ecosystems.installers("node") ==
               ["npm install", "npm ci", "npx playwright install"]

      assert Ecosystems.installers(:rust) == []
      assert Ecosystems.installers("cobol") == []
    end

    test "of_program/1: the ecosystem whose installer or test command starts with the program" do
      assert Ecosystems.of_program("uv") == :python
      assert Ecosystems.of_program("pytest") == :python
      assert Ecosystems.of_program("mix") == :elixir
      assert Ecosystems.of_program("npx") == :node
      assert Ecosystems.of_program("cargo") == :rust
      assert Ecosystems.of_program("nope") == nil
      assert Ecosystems.of_program(nil) == nil
    end

    test "installer?/1 matches token by token and the limit is ten minutes" do
      assert Ecosystems.installer?(["npx", "playwright", "install", "chromium"])
      assert Ecosystems.installer?(["mix", "deps.get"])
      refute Ecosystems.installer?(["npx", "playwright", "test"])
      refute Ecosystems.installer?(["npmx", "ci"])
      refute Ecosystems.installer?([])
      assert Ecosystems.installer_timeout() == 600_000
    end
  end

  describe "the official scaffolds of each stack (R-U15)" do
    test "scaffold?/1 matches token by token, never a command that runs the project" do
      assert Ecosystems.scaffold?(~w(npx create-expo-app . --template blank))
      assert Ecosystems.scaffold?(~w(npm create vite@latest app))
      refute Ecosystems.scaffold?(~w(npx expo start))
      refute Ecosystems.scaffold?(~w(npm install))
      refute Ecosystems.scaffold?([])
    end

    test "scaffolds/1 answers by id and scaffolds/0 lists them all" do
      assert "npx create-expo-app" in Ecosystems.scaffolds(:node)
      assert Ecosystems.scaffolds("elixir") == ["mix new", "mix phx.new"]
      assert Ecosystems.scaffolds("cobol") == []
      assert "uv init" in Ecosystems.scaffolds()
      assert "dotnet new" in Ecosystems.scaffolds()
    end
  end

  describe "dependency commands: the route of an agent's installer (FAB-503.5)" do
    test "dependency_command?/1 is what changes the installed dependencies, token by token" do
      for line <- ["npm install", "npm ci", "npm i foo", "pnpm add x", "mix deps.get", "uv sync"] do
        assert Ecosystems.dependency_command?(String.split(line)), line
      end

      for line <- ["npm test", "npm run build", "npx playwright install", "npmx ci", "mix test"] do
        refute Ecosystems.dependency_command?(String.split(line)), line
      end

      refute Ecosystems.dependency_command?([])
    end

    test "a bare yarn (with flags only) installs; a yarn subcommand that is not one does not" do
      for line <- ["yarn", "yarn --frozen-lockfile", "yarn --immutable", "yarn add x"] do
        assert Ecosystems.dependency_command?(String.split(line)), line
      end

      for line <- ["yarn test", "yarn run build", "yarn vitest --run", "yarnx"] do
        refute Ecosystems.dependency_command?(String.split(line)), line
      end
    end
  end

  describe "Python installs only in the tree's environment (R-U16)" do
    test "pip, in its two spellings, and uv pip are approved installers that change the deps" do
      for line <- [
            "python -m pip install -r r.txt",
            "uv pip install x",
            "pip install x",
            "uv venv"
          ] do
        assert Ecosystems.installer?(String.split(line)), line
        assert Ecosystems.dependency_command?(String.split(line)), line
      end

      assert Ecosystems.by_id(:python).env == {".venv", "uv venv --seed"}
      assert Ecosystems.by_id(:node).env == nil
    end

    test "escapes_env?/1: a flag that installs outside the tree's environment" do
      for line <- ["uv pip install --system x", "pip install --user x", "pip install -t d x"] do
        assert Ecosystems.escapes_env?(String.split(line)), line
      end

      for line <- ["uv venv --python 3.12", "npm install --prefix x", "uv pip install x"] do
        refute Ecosystems.escapes_env?(String.split(line)), line
      end
    end
  end

  describe "missing_lock/2 — a manifest that declares dependencies needs its lockfile (FAB-407.16)" do
    setup do
      tree = Path.join(System.tmp_dir!(), "missing-lock-#{System.unique_integer([:positive])}")
      File.mkdir_p!(tree)
      on_exit(fn -> File.rm_rf(tree) end)
      %{tree: tree}
    end

    @deps ~s({"devDependencies": {"vitest": "^2.0.0"}})

    test "a changed package.json with dependencies and no lockfile names the installer",
         %{tree: tree} do
      File.write!(Path.join(tree, "package.json"), @deps)
      assert Ecosystems.missing_lock(tree, ["package.json"]) == {"package.json", "npm install"}
    end

    test "any lockfile of the ecosystem, no dependencies, an unchanged manifest: nil",
         %{tree: tree} do
      File.write!(Path.join(tree, "package.json"), @deps)
      assert Ecosystems.missing_lock(tree, ["src/a.js"]) == nil
      assert Ecosystems.missing_lock(tree, []) == nil

      File.write!(Path.join(tree, "yarn.lock"), "")
      assert Ecosystems.missing_lock(tree, ["package.json"]) == nil
      File.rm!(Path.join(tree, "yarn.lock"))

      for text <- [~s({"dependencies": {}, "devDependencies": {}}), ~s({"name": "x"}), "{ broken"] do
        File.write!(Path.join(tree, "package.json"), text)
        assert Ecosystems.missing_lock(tree, ["package.json"]) == nil, text
      end
    end

    test "an ecosystem the catalog cannot read is never refused", %{tree: tree} do
      File.write!(Path.join(tree, "mix.exs"), "defp deps, do: [{:jason, \"~> 1.4\"}]")
      assert Ecosystems.missing_lock(tree, ["mix.exs"]) == nil
      assert Ecosystems.by_id(:node).lock_check == {"package.json", "npm install"}
      assert Ecosystems.by_id(:elixir).lock_check == nil
    end

    test "every entry declares how its dependencies live; a managed one has the three lists" do
      for ecosystem <- Ecosystems.catalog() do
        assert ecosystem.deps in [:managed, :toolchain], inspect(ecosystem.id)
        assert is_list(ecosystem.mutators)

        if ecosystem.deps == :managed do
          assert ecosystem.installers != [], inspect(ecosystem.id)
          assert ecosystem.setup != [], inspect(ecosystem.id)
          assert ecosystem.mutators != [], inspect(ecosystem.id)
        end
      end

      assert "python -m pip install" in Ecosystems.installers(:python)
      assert Ecosystems.by_id(:rust).deps == :toolchain
    end
  end

  describe "unapproved_mutators/0 (FAB-305.9)" do
    test "the mutators no builder may run are the ones no installer of their ecosystem prefixes" do
      unapproved = Ecosystems.unapproved_mutators()

      assert {:python, "poetry add"} in unapproved

      for ecosystem <- Ecosystems.catalog(), installer <- ecosystem.installers do
        refute {ecosystem.id, installer} in unapproved, installer
      end

      for {id, phrase} <- unapproved do
        assert phrase in Ecosystems.by_id(id).mutators, phrase
        refute Ecosystems.installer?(String.split(phrase)), phrase
      end
    end
  end
end
