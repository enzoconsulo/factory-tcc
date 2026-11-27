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
end
