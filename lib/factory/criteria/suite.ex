defmodule Factory.Criteria.Suite do
  @moduledoc """
  The project's test suite runs on EVERY verification, without being written in any task.

  Writing "the suite still passes" as a criterion only creates a second chance to get the
  command wrong — and a wrong criterion command is the one thing the builder cannot fix, since
  it may not change criteria.

  The command is resolved in this order (declaration beats guessing):

  1. `_management/ci.json`, stage `tests` — a declaration by someone who knows the project;
  2. marker-file detection (`Factory.Ecosystems`) — a guess, useful when nothing is declared;
  3. nothing — the project runs without an implicit criterion, which is not an error.

  Step 2 is skippable (`detect: false`): the verifier gate uses only the declaration, because a
  guessed command that fails would reject a delivery for a reason nobody wrote down.

  The criterion is appended with `implicit: true` so reports distinguish "the factory ran this"
  from "someone asked for this". If the task already declares the same command, the command key
  in `Factory.Criteria` turns the second into a mirror, so it never costs an extra run.

  ## `includes_suite`: when the declared command ALREADY contains the suite

  Deduplication by IDENTICAL command does not cover a task that declares the whole BATTERY
  (`mix factory.ci`), which runs `mix test` inside it: the two commands differ, no mirror
  happens, and the suite runs twice. `ci.json` lists the commands with that property in
  `includes_suite`, and `append/2` skips the implicit criterion when any criterion matches one
  of them by the same `Factory.Criteria.command_key/1`. A missing field, broken JSON or a field
  of the wrong shape becomes an empty list (the previous behaviour) and never raises.

  ## The suite's own timeout

  A whole suite is not a quick criterion: compile plus every test takes longer than the 120 s a
  task criterion gets. The implicit criterion runs with 600 000 ms (10 min) by default, and a
  `ci.json` stage may declare `"timeout_ms"` (a positive integer) to set its own. The value also
  applies to a task criterion whose command is EXACTLY a stage's command that declares one (or
  the suite's own command), so a task that spells the suite out does not get the shorter limit.
  Any other task criterion keeps the default of `Factory.Tools.Command`.
  """

  alias Factory.Criteria
  alias Factory.Ecosystems

  @suite_timeout_ms 600_000

  @doc "The default timeout of the implicit suite criterion, in milliseconds (ten minutes)."
  @spec default_timeout() :: pos_integer()
  def default_timeout, do: @suite_timeout_ms

  @typedoc "Where the suite command came from."
  @type origin :: :declared | {:detected, atom()}

  @ci_file "_management/ci.json"
  @tests_stage "tests"

  @doc """
  This project's suite command and where it came from.

  ## Examples

      iex> Factory.Criteria.Suite.command("path/that/does/not/exist")
      {:error, :no_ecosystem}
  """
  @spec command(Path.t(), keyword()) :: {:ok, String.t(), origin()} | {:error, :no_ecosystem}
  def command(root, opts \\ []) do
    case declared(root) do
      nil -> if Keyword.get(opts, :detect, true), do: detected(root), else: none()
      command -> {:ok, command, :declared}
    end
  end

  defp none, do: {:error, :no_ecosystem}

  @doc """
  The files that define the DECLARED suite of the tree at `root`: `_management/ci.json` (which
  names the command) and every manifest of `Factory.Ecosystems.manifests/0` present at the root
  (which may hold the script the command calls). Empty when no suite is declared — the verifier
  gate runs only the declared one (`detect: false`). The task whose areas cover one of them is
  the one that answers for a suite that proves nothing (FAB-405.5).
  """
  @spec defining_files(Path.t()) :: [String.t()]
  def defining_files(root) do
    case declared(root) do
      nil ->
        []

      _command ->
        present = Enum.filter(Ecosystems.manifests(), &File.regular?(Path.join(root, &1)))
        Enum.uniq([@ci_file | present])
    end
  end

  defp detected(root) do
    case Ecosystems.detect(root) do
      nil -> {:error, :no_ecosystem}
      ecosystem -> {:ok, ecosystem.test_command, {:detected, ecosystem.id}}
    end
  end

  # Tolerant end to end: a missing file, broken JSON or a stage without a command returns `nil`
  # and falls back to detection. A malformed ci.json must not stop the suite from running.
  defp declared(root) do
    with {:ok, text} <- File.read(Path.join(root, @ci_file)),
         {:ok, %{"stages" => stages}} when is_list(stages) <- Jason.decode(text),
         %{"command" => command} when is_binary(command) <- tests_stage(stages) do
      empty_to_nil(String.trim(command))
    else
      _not_declared -> nil
    end
  end

  defp tests_stage(stages) do
    Enum.find(stages, fn
      %{"name" => name} -> name == @tests_stage
      _other -> false
    end)
  end

  defp empty_to_nil(""), do: nil
  defp empty_to_nil(command), do: command

  @doc """
  The implicit suite criterion, or `nil` when the project has no recognised ecosystem. Its text
  says where the command came from (declared file or guess).
  """
  @spec criterion(Path.t(), keyword()) :: map() | nil
  def criterion(root, opts \\ []) do
    case command(root, opts) do
      {:error, :no_ecosystem} ->
        nil

      {:ok, command, origin} ->
        %{
          text: "The project suite passes (#{explain_origin(origin)}).",
          command: command,
          checked: false,
          implicit: true,
          timeout: suite_timeout(root)
        }
    end
  end

  # The `tests` stage's `timeout_ms`, or the ten-minute default.
  defp suite_timeout(root) do
    with stage when is_map(stage) <- stage(root, @tests_stage),
         ms when is_integer(ms) and ms > 0 <- Map.get(stage, "timeout_ms") do
      ms
    else
      _not_declared -> @suite_timeout_ms
    end
  end

  # Tolerant, like `declared/1`: every stage with a usable `timeout_ms`, keyed by command.
  defp stage_timeouts(root) do
    with {:ok, text} <- File.read(Path.join(root, @ci_file)),
         {:ok, %{"stages" => stages}} when is_list(stages) <- Jason.decode(text) do
      for %{"command" => command, "timeout_ms" => ms} <- stages,
          is_binary(command) and is_integer(ms) and ms > 0,
          key = key(command),
          into: %{},
          do: {key, ms}
    else
      _not_declared -> %{}
    end
  end

  @doc """
  The stage called `name` in `_management/ci.json`, as the decoded map, or `nil`. Tolerant like
  the rest of this module: a missing file or broken JSON is `nil`, never an exception. Whoever
  reads a stage validates its own fields (`Factory.Milestone.Server` reads `serve`).

  ## Examples

      iex> Factory.Criteria.Suite.stage("path/that/does/not/exist", "serve")
      nil
  """
  @spec stage(Path.t(), String.t()) :: map() | nil
  def stage(root, name) do
    with {:ok, text} <- File.read(Path.join(root, @ci_file)),
         {:ok, %{"stages" => stages}} when is_list(stages) <- Jason.decode(text) do
      Enum.find(stages, &match?(%{"name" => ^name}, &1))
    else
      _not_declared -> nil
    end
  end

  @doc """
  A criterion that IS a stage's command with a declared timeout, or the suite's command, takes
  that timeout (`:timeout`, ms). Everything else is left exactly as it was.
  """
  @spec with_stage_timeouts([map()], Path.t()) :: [map()]
  def with_stage_timeouts(criteria, root) do
    timeouts =
      case command(root, detect: false) do
        {:ok, command, _origin} ->
          Map.put_new(stage_timeouts(root), key(command), suite_timeout(root))

        _none ->
          stage_timeouts(root)
      end

    Enum.map(criteria, fn criterion ->
      case Map.fetch(timeouts, key(Map.get(criterion, :command))) do
        {:ok, ms} when not is_map_key(criterion, :timeout) -> Map.put(criterion, :timeout, ms)
        _other -> criterion
      end
    end)
  end

  defp explain_origin(:declared), do: "declared in #{@ci_file}"

  defp explain_origin({:detected, id}) do
    label = Ecosystems.by_id(id).label
    "detected: #{label}"
  end

  @doc """
  Appends the implicit criterion to the end of the task's criteria, so the written criteria
  come first in the report. Without a recognised ecosystem the list is returned unchanged, and
  the same holds when a criterion already declares a command listed in `includes_suite`: the
  suite will run inside it, so the implicit one would only run it twice.

  Accepts `detect: false` to use only the `ci.json` declaration (see `command/2`).
  """
  @spec append([map()], Path.t(), keyword()) :: [map()]
  def append(criteria, root, opts \\ []) do
    criteria = with_stage_timeouts(criteria, root)

    if already_includes_suite?(criteria, root) do
      criteria
    else
      case criterion(root, opts) do
        nil -> criteria
        implicit -> criteria ++ [implicit]
      end
    end
  end

  defp already_includes_suite?(criteria, root) do
    case commands_including_suite(root) do
      [] -> false
      keys -> Enum.any?(criteria, &(key(Map.get(&1, :command)) in keys))
    end
  end

  # Tolerant end to end, like `declared/1`. A malformed list is invalid AS A WHOLE: matching the
  # valid entries and ignoring the rest would let a badly written field skip the suite partially.
  defp commands_including_suite(root) do
    with {:ok, text} <- File.read(Path.join(root, @ci_file)),
         {:ok, %{"includes_suite" => list}} when is_list(list) <- Jason.decode(text),
         true <- Enum.all?(list, &is_binary/1) do
      list |> Enum.map(&key/1) |> Enum.reject(&is_nil/1)
    else
      _not_declared -> []
    end
  end

  # The same key `Factory.Criteria` deduplicates with, on purpose: a command that matches
  # `includes_suite` by this key would also mirror an identical criterion in the batch.
  defp key(command) do
    case command |> to_string() |> String.trim() |> String.split(~r/\s+/, trim: true) do
      [] -> nil
      argv -> Criteria.command_key(argv)
    end
  end
end
