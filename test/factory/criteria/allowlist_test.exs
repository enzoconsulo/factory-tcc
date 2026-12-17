defmodule Factory.Criteria.AllowlistTest do
  @moduledoc """
  The criterion runner has no shell: the command is split on spaces and the quotes are never
  removed, so a quoted argument reaches the program as characters, and an inline script
  (`node -e "..."`) evaluates a string literal and exits 0 whatever it checks. Both are refused
  by the same `check/1` the planner, the roadmap and the battery use (FAB-404.8).
  """

  use ExUnit.Case, async: true

  alias Factory.Criteria.Allowlist

  @quoted [
    ~s(grep -q "useState" src/App.tsx),
    ~s(npm test -- -t "adds two")
  ]

  @inline [
    ~s(node -e "process.exit\(0\)"),
    "node --eval x",
    "node -p x",
    "node --print x",
    ~s(python -c 'print\(1\)'),
    "python3 -c x",
    ~s(mix run -e "IO.puts 1"),
    "mix run --eval x",
    "elixir -e x",
    "iex --eval x",
    "uv run python -c x",
    "uv run python3 -c x",
    "uv run node -e x",
    "node.exe -e x"
  ]

  @allowed [
    "mix test",
    "pytest -c setup.cfg tests",
    "pytest -p no:cacheprovider",
    "node --test test/x.test.js",
    "grep -q don't README.md",
    "git log --format=%H",
    "uv run pytest -c setup.cfg"
  ]

  test "a token that starts or ends with a quote is refused" do
    for command <- @quoted do
      assert {:refused, :quoted_argument} = Allowlist.check(command),
             "#{command} should be refused as quoted"
    end
  end

  # The inline script is the more precise diagnosis, so it wins over the quotes it usually
  # carries: `node -e "..."` is reported as `:inline_script`.
  test "an inline script is refused, quoted or not" do
    for command <- @inline do
      assert {:refused, :inline_script} = Allowlist.check(command),
             "#{command} should be refused as an inline script"
    end
  end

  test "-c / -p / -e outside the script runners, and an apostrophe inside a word, still pass" do
    for command <- @allowed do
      assert {:ok, _argv} = Allowlist.check(command), "#{command} should be allowed"
    end
  end

  describe "knip (FAB-707.31)" do
    test "enters like eslint: the project's own binary, never through npx" do
      assert {:ok, ["knip", "--include", "files,dependencies"]} =
               Allowlist.check("knip --include files,dependencies")

      assert {:ok, ["eslint", "."]} = Allowlist.check("eslint .")
      assert "knip" in Allowlist.binaries()

      for command <- ["npx knip --include files,dependencies", "npx eslint ."] do
        assert {:refused, :binary_not_allowed} = Allowlist.check(command)
      end
    end

    test "a chained knip is refused as before" do
      for command <- ["npx knip && rm -rf x", "knip && rm -rf x"] do
        assert {:refused, :chaining_forbidden} = Allowlist.check(command)
      end
    end

    test "the planner's TypeScript foundation runs knip on files and dependencies beside eslint" do
      doctrine = File.read!(Application.app_dir(:factory, "priv/doctrine/planner.md"))

      rule =
        doctrine
        |> String.split(~r/\n\s*\n/)
        |> Enum.find("", &String.contains?(&1, "knip"))

      assert rule =~ "TypeScript"
      assert rule =~ "eslint"
      assert rule =~ "knip --include files,dependencies"
    end
  end

  describe "uv run --script (FAB-705.9)" do
    test "runs the terminal driver the factory installs, and nothing else" do
      driver = Factory.SimulatedUsers.replay_command("P1-U1", :terminal)
      assert {:ok, ["uv", "run", "--script", _path, "replay", "P1-U1"]} = Allowlist.check(driver)

      # FAB-705.10: the real window's driver, beside it.
      window = Factory.SimulatedUsers.replay_command(["P1-U1", "P1-U2"], :window)

      assert {:ok, ["uv", "run", "--script", "_management/simulated_users/window.py" | _]} =
               Allowlist.check(window)

      for command <- [
            "uv run --script outro.py replay P1-U1",
            "uv run --script=outro.py",
            "uv run --script ../_management/simulated_users/terminal.py replay P1-U1",
            "uv run -s outro.py",
            "uv run --with pkg --script outro.py"
          ] do
        assert {:refused, :uv_subcommand_not_allowed} = Allowlist.check(command),
               "#{command} should be refused"
      end
    end

    test "the project's own uv commands still pass" do
      for command <- ["uv run pytest -s tests", "uv run pytest", "uv sync"] do
        assert {:ok, _argv} = Allowlist.check(command), "#{command} should be allowed"
      end
    end
  end

  describe "a program only some machines have (FAB-407.10)" do
    @machine_only ~w[cat find grep ls rg test]

    test "a: machine_only/0 is sorted and a subset of the allowlist" do
      assert Allowlist.machine_only() == @machine_only
      assert @machine_only -- Allowlist.binaries() == []
    end

    test "a: absent/1 is what the search does not find" do
      assert Allowlist.absent(fn p -> {:error, {:executable_missing, p}} end) == @machine_only
      assert Allowlist.absent(&{:ok, "C:/Git/usr/bin/#{&1}.exe"}) == []
    end

    @tag skip: not match?({:win32, _}, :os.type())
    test "a: the find under %SystemRoot% is the DOS one, and counts as absent" do
      dos = Path.join(System.fetch_env!("SystemRoot"), "System32/find.exe")
      find = fn p -> {:ok, if(p == "find", do: dos, else: "C:/Git/usr/bin/#{p}.exe")} end
      assert Allowlist.absent(find) == ["find"]
    end

    test "a: the find in a System32 or SysWOW64 dir is the DOS one, whatever the slashes and case" do
      for dos <- ["C:/WINDOWS/system32/find.exe", "C:\\Windows\\SysWOW64\\find.exe"] do
        find = fn p -> {:ok, if(p == "find", do: dos, else: "C:/Git/usr/bin/#{p}.exe")} end
        assert Allowlist.absent(find) == ["find"], dos
      end
    end

    test "b: an accepted command whose program is absent is refused; check/1 is unchanged" do
      assert {:refused, :not_on_this_machine} = Allowlist.check_here("grep -c x f", ["grep"])
      assert {:refused, :not_on_this_machine} = Allowlist.check_here("grep.exe -c x f", ["grep"])
      assert {:ok, ["mix", "test"]} = Allowlist.check_here("mix test", ["grep"])
      assert {:refused, :binary_not_allowed} = Allowlist.check_here("curl x", ["grep"])
      assert {:ok, _} = Allowlist.check("grep -c x f")
    end
  end
end
