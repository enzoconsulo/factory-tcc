defmodule Factory.Criteria.Allowlist do
  @moduledoc """
  May this command run unsupervised? **An allowlist, never a denylist.**

  A denylist fails open when it is incomplete; an allowlist fails closed. A binary is allowed
  when it **verifies** (runs tests, compiles, checks files) and does not publish, install or
  delete. `git` is allowed only in read-only mode (`status`, `log`, `diff`, ...); `push`,
  `reset` and `clean` are refused by subcommand. `uv` (the Python project runner) is allowed
  only to `run` the project's own commands and to `sync`/`lock` its environment; `uv tool`,
  `uv pip` and the like can install outside the project and are refused. `uv run --script`
  builds an environment outside the project too: it runs only the terminal replay driver the
  factory installs (`_management/simulated_users/terminal.py`, FAB-705.9, and `window.py`,
  FAB-705.10).

  `npx` is deliberately excluded: it downloads and runs code that is not in the project, which
  would turn any allowed binary into a door to any other. A criterion that needs an external
  tool must declare it as a project dependency and call it through a script.

  There is no shell, so nobody removes quotes: the command is split on spaces and a quoted
  argument reaches the program WITH its quotes. `grep -q "useState" src/App.tsx` looks for the
  text with the quotes (or, with the Git for Windows `grep`, hangs reading its input), and
  `node -e "process.exit(3)"` evaluates a string literal and exits 0 whatever it was meant to
  check. A token that starts or ends with a quote is refused (`:quoted_argument`; an apostrophe
  inside a word, `don't`, is fine), and so is an inline script (`:inline_script`) in the
  runners that evaluate one from the command line: `node -e`, `python -c`, `elixir -e`,
  `mix run -e`, `uv run python -c`. Only those binaries: `pytest -c setup.cfg` stays valid.

  The threat model is a badly specified criterion, not a malicious one: criteria are written by
  the planner and the builder cannot change them. That is why `mix` and `cargo` are allowed even
  though they run project code — running the project's code is the point.
  """

  alias Factory.Tools.Command

  @typedoc "Why the command was refused."
  @type reason ::
          :no_command
          | :binary_not_allowed
          | :chaining_forbidden
          | :git_not_read_only
          | :uv_subcommand_not_allowed
          | :quoted_argument
          | :inline_script
          | :not_on_this_machine

  @binaries ~w[
    mix elixir iex
    npm pnpm yarn node
    python python3 pytest ruff mypy uv
    go cargo dotnet mvn gradle
    tsc eslint prettier vitest jest knip
    ls cat grep rg find test
    git
  ]

  # Accepted, but installed by no project and brought by no stack: only some machines have them
  # (the Git Bash PATH does, a PATH with only `Git\cmd` does not, FAB-407.10).
  @machine_only ~w[cat find grep ls rg test]

  @git_read_only ~w[status log show diff ls-files rev-parse describe cat-file]

  # Chaining, redirection and substitution. A criterion needs ONE command, not a script: a
  # script belongs in a versioned project alias that the criterion calls.
  @uv_allowed ~w[run sync lock tree]

  # The scripts `uv run --script` may run: the factory's replay drivers of a terminal program,
  # in a pseudoconsole (FAB-705.9) and in a real window (FAB-705.10).
  @uv_scripts ~w[_management/simulated_users/terminal.py _management/simulated_users/window.py]

  @dangerous ~r/[;&|`$><\n\r]|\$\(/

  # The flags that make a runner evaluate code given on the command line, by binary.
  @inline_flags %{
    "node" => ~w[-e --eval -p --print],
    "python" => ~w[-c],
    "python3" => ~w[-c],
    "elixir" => ~w[-e --eval],
    "iex" => ~w[-e --eval]
  }

  @quotes ["\"", "'"]

  @doc "The allowed binaries, sorted."
  @spec binaries() :: [String.t()]
  def binaries, do: Enum.sort(@binaries)

  @doc "The accepted programs that only the machine would have (no project installs them), sorted."
  @spec machine_only() :: [String.t()]
  def machine_only, do: Enum.sort(@machine_only)

  @doc """
  The programs of `machine_only/0` this machine lacks. `config :factory, absent_programs: [...]`
  pins them (the suite pins `[]`); otherwise they are searched on the inherited PATH by the
  sensor the verifier runs with (`Factory.Tools.Command.executable/1`).
  """
  @spec absent() :: [String.t()]
  def absent do
    case Application.get_env(:factory, :absent_programs) do
      list when is_list(list) -> list
      _search -> absent(&Command.executable/1)
    end
  end

  @doc """
  The programs of `machine_only/0` that `find` (`Factory.Tools.Command.executable/1`'s shape)
  does not find. A `find` in Windows' `System32` is the DOS one, another program: absent.
  """
  @spec absent((String.t() -> {:ok, Path.t()} | {:error, term()})) :: [String.t()]
  def absent(find) do
    Enum.filter(machine_only(), fn program ->
      case find.(program) do
        {:ok, path} -> program == "find" and dos_find?(path)
        {:error, _missing} -> true
      end
    end)
  end

  # The DOS `find` is `%SystemRoot%\System32\find.exe` (`SysWOW64` for a 32-bit process); the dir
  # is read off the path because only the network adapter reads the environment.
  # shortcut: a GNU find kept in a dir named System32 counts as absent, upgrade if one ever shows up.
  defp dos_find?(path) do
    dir =
      path |> String.replace("\\", "/") |> Path.dirname() |> Path.basename() |> String.downcase()

    dir in ["system32", "syswow64"]
  end

  @doc """
  `check/1` for a command that will run on THIS machine: an accepted command whose program is in
  `absent` (`absent/0` by default) is `{:refused, :not_on_this_machine}`. A refusal of `check/1`
  wins. Used where a plan is validated; the verifier keeps `check/1`.
  """
  @spec check_here(String.t() | nil, [String.t()]) :: {:ok, [String.t()]} | {:refused, reason()}
  def check_here(command, absent \\ absent()) do
    with {:ok, [program | _] = argv} <- check(command) do
      if normalize(program) in absent, do: {:refused, :not_on_this_machine}, else: {:ok, argv}
    end
  end

  @doc "The `git` subcommands that only READ."
  @spec git_read_only() :: [String.t()]
  def git_read_only, do: Enum.sort(@git_read_only)

  @doc """
  Checks the command declared in a criterion.

  Returns `{:ok, argv}` already split into program and arguments, ready for
  `Factory.Tools.Command.run/4` (which uses no shell), so what was checked is exactly what runs.

  ## Examples

      iex> Factory.Criteria.Allowlist.check("mix test")
      {:ok, ["mix", "test"]}

      iex> Factory.Criteria.Allowlist.check("curl http://example")
      {:refused, :binary_not_allowed}

      iex> Factory.Criteria.Allowlist.check("mix test && git push")
      {:refused, :chaining_forbidden}

      iex> Factory.Criteria.Allowlist.check(~s(grep -q "useState" src/App.tsx))
      {:refused, :quoted_argument}

      iex> Factory.Criteria.Allowlist.check("node -e process.exit(3)")
      {:refused, :inline_script}
  """
  @spec check(String.t() | nil) :: {:ok, [String.t()]} | {:refused, reason()}
  def check(command) do
    raw = command |> to_string() |> String.trim()

    cond do
      raw == "" -> {:refused, :no_command}
      Regex.match?(@dangerous, raw) -> {:refused, :chaining_forbidden}
      true -> check_tokens(String.split(raw, ~r/\s+/))
    end
  end

  # The inline script is checked first: it is the more precise diagnosis, and it usually
  # carries quotes (`node -e "..."`).
  defp check_tokens(argv) do
    cond do
      inline_script?(argv) -> {:refused, :inline_script}
      Enum.any?(argv, &quoted?/1) -> {:refused, :quoted_argument}
      true -> check_binary(argv)
    end
  end

  defp quoted?(token),
    do: String.starts_with?(token, @quotes) or String.ends_with?(token, @quotes)

  defp inline_script?([program | args]), do: inline_script?(normalize(program), args)

  defp inline_script?("mix", [run | rest]),
    do: String.downcase(run) == "run" and Enum.any?(rest, &(&1 in ~w[-e --eval]))

  defp inline_script?("uv", [run, runner | rest]),
    do: String.downcase(run) == "run" and inline_script?([runner | rest])

  defp inline_script?(binary, args),
    do: Enum.any?(args, &(&1 in Map.get(@inline_flags, binary, [])))

  defp check_binary([program | args] = argv) do
    binary = normalize(program)

    cond do
      binary not in @binaries -> {:refused, :binary_not_allowed}
      binary == "git" and not git_read_only?(args) -> {:refused, :git_not_read_only}
      binary == "uv" and not uv_allowed?(args) -> {:refused, :uv_subcommand_not_allowed}
      true -> {:ok, argv}
    end
  end

  defp uv_allowed?(["run", "--script", script | _]) when script in @uv_scripts, do: true

  defp uv_allowed?([subcommand | rest]),
    do: String.downcase(subcommand) in @uv_allowed and not script?(rest)

  defp uv_allowed?([]), do: false

  # `--script` anywhere fails closed; `-s` only among uv's own leading options, since after the
  # command it is that command's (`uv run pytest -s`).
  # shortcut: a leading option with a value (`--with pkg -s x.py`) hides a later `-s`; parse
  # uv's options if a criterion ever needs one.
  defp script?(args) do
    Enum.any?(args, &String.starts_with?(&1, "--script")) or
      "-s" in Enum.take_while(args, &String.starts_with?(&1, "-"))
  end

  defp git_read_only?([subcommand | _]), do: String.downcase(subcommand) in @git_read_only
  defp git_read_only?([]), do: false

  # `.exe`, `.cmd` and `.bat` are the same tool under its Windows name.
  defp normalize(program) do
    program |> String.downcase() |> String.replace(~r/\.(exe|cmd|bat)$/, "")
  end
end
