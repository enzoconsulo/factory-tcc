defmodule Mix.Tasks.Factory.Foundation do
  @shortdoc "Runs the foundation proof and prints the table ecosystem x scenario"

  @moduledoc """
  Runs only the battery of the foundation proof (`test/factory/foundation/`, tag `:foundation`,
  no model) and prints the table ecosystem x scenario with the degree of each cell:

    * `real` — the toolchain is on this machine and the scenario used it (no network);
    * `double` — the installer is a double;
    * `n/a` — the scenario does not apply, with the reason under the table;
    * `FAIL` — the scenario applies and did not pass (red or skipped for a known defect).

  Exits with a non-zero status when the battery fails or any cell is `FAIL`.

      mix factory.foundation
      mix factory.foundation --ecosystem node
      mix factory.foundation --real

  `--ecosystem id` runs the cells of that ecosystem and the ones of every ecosystem. `--real`
  adds the paid degree: the `:real_cli` probe (one real, cheap `claude` session with a 75 s tool
  call, `test/factory/provider/claude_cli/real_transport_test.exs`) and prints the version of the
  `claude` CLI. It spends quota: run it when the `claude` CLI is updated and before a real run.

  The battery runs in a child `mix test` (`MIX_ENV=test`, the environment of this shell, so
  `MIX_TEST_PARTITION` holds), which writes each passed cell in a ledger file
  (`FACTORY_FOUNDATION_LEDGER`, see `Factory.FoundationCase`).
  """

  use Mix.Task

  alias Factory.Foundation
  alias Factory.Tools.Command

  @switches [ecosystem: :string, real: :boolean]
  @dir "test/factory/foundation"
  @probe "test/factory/provider/claude_cli/real_transport_test.exs"
  @limit :timer.minutes(60)

  @impl Mix.Task
  def run(argv) do
    {opts, _rest} = OptionParser.parse!(argv, strict: @switches)
    Mix.Task.run("compile")
    sheets = selected(opts[:ecosystem])
    started = System.monotonic_time(:millisecond)

    {battery_ok?, ledger} = battery(opts[:ecosystem])
    failures = table(sheets, ledger)
    seconds = div(System.monotonic_time(:millisecond) - started, 1000)
    Mix.shell().info("\nfoundation proof: #{seconds} s")

    real_ok? = if opts[:real], do: real(), else: true

    unless battery_ok? and failures == 0 and real_ok? do
      Mix.raise("foundation proof failed: #{failures} cell(s) FAIL")
    end
  end

  defp selected(nil), do: Foundation.sheets()

  defp selected(name) do
    case Enum.filter(Foundation.sheets(), &(Atom.to_string(&1.id) == name)) do
      [] -> Mix.raise("unknown ecosystem #{name}: " <> Foundation.missing_sheet(name))
      sheets -> sheets
    end
  end

  defp battery(ecosystem) do
    ledger = Path.join(System.tmp_dir!(), "foundation-#{System.unique_integer([:positive])}.tsv")
    File.write!(ledger, "")
    System.put_env("FACTORY_FOUNDATION_LEDGER", ledger)
    System.put_env("MIX_ENV", "test")

    filter =
      case ecosystem do
        nil -> ["--only", "foundation"]
        id -> ["--only", "ecosystem:#{id}", "--only", "ecosystem:any"]
      end

    result = Command.run(File.cwd!(), "mix", ["test", @dir | filter], timeout: @limit)
    {passed?, output} = outcome(result)
    Mix.shell().info(output)

    cells =
      ledger
      |> File.read!()
      |> String.split(~r/\r?\n/, trim: true)
      |> Map.new(fn line ->
        [scenario, id, degree] = String.split(line, "\t")
        {{scenario, id}, degree}
      end)

    _ = File.rm(ledger)
    System.delete_env("FACTORY_FOUNDATION_LEDGER")
    {passed?, cells}
  end

  defp outcome({:ok, %{code: 0, stdout: out}}), do: {true, out}
  defp outcome({:ok, %{stdout: out}}), do: {false, out}
  defp outcome({:error, reason}), do: {false, "mix test did not run: #{inspect(reason)}"}

  # Prints the table and returns how many cells FAIL.
  defp table(sheets, ledger) do
    scenarios = Foundation.scenario_ids()
    header = ["ecosystem" | Enum.map(scenarios, &(&1 |> Atom.to_string() |> String.upcase()))]

    rows =
      Enum.map(sheets, fn sheet ->
        [Atom.to_string(sheet.id) | Enum.map(scenarios, &cell(sheet, &1, ledger))]
      end)

    widths =
      Enum.map(0..(length(header) - 1), fn i ->
        [header | rows] |> Enum.map(&String.length(Enum.at(&1, i))) |> Enum.max()
      end)

    line = fn row ->
      row
      |> Enum.zip(widths)
      |> Enum.map_join(" | ", fn {text, w} -> String.pad_trailing(text, w) end)
    end

    Mix.shell().info("\n" <> Enum.map_join([header | rows], "\n", line))

    Mix.shell().info(
      "\nagnostic scenarios (#{Enum.join(Foundation.agnostic_scenarios(), ", ")}) run once for every ecosystem."
    )

    for sheet <- sheets, {scenario, reason} <- Enum.sort(sheet.not_applicable) do
      Mix.shell().info("n/a #{sheet.id} #{scenario}: #{reason}")
    end

    rows |> List.flatten() |> Enum.count(&(&1 == "FAIL"))
  end

  defp cell(sheet, scenario, ledger) do
    case Foundation.degree(sheet, scenario) do
      {:na, _reason} ->
        "n/a"

      _degree ->
        id = if scenario in Foundation.agnostic_scenarios(), do: "any", else: sheet.id
        Map.get(ledger, {Atom.to_string(scenario), to_string(id)}, "FAIL")
    end
  end

  # The paid degree: the real `claude` session of the R-F1 probe, and the CLI's version.
  defp real do
    version =
      case Command.run(File.cwd!(), "claude", ["--version"]) do
        {:ok, %{code: 0, stdout: out}} -> String.trim(out)
        other -> "unknown (#{inspect(other)})"
      end

    Mix.shell().info("\nclaude CLI: #{version}")

    result =
      Command.run(File.cwd!(), "mix", ["test", "--only", "real_cli", @probe], timeout: @limit)

    {passed?, output} = outcome(result)
    Mix.shell().info(output)
    Mix.shell().info("real probe (:real_cli): " <> if(passed?, do: "passed", else: "FAILED"))
    passed?
  end
end
