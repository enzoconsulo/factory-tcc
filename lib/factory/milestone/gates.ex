defmodule Factory.Milestone.Gates do
  @moduledoc """
  The quality gates of a phase with a screen (FAB-705.3), generated from the limits the concept
  wrote in `roadmap.json` (`"quality"`, validated by `Factory.Conception.Roadmap`).

  A phase with `"interface": true` in a roadmap with `quality` gets six criteria, each one the
  command of a stage of the project's `_management/ci.json` (the foundation declares them; the
  factory installs nothing: Playwright, axe and Lighthouse are `devDependencies` of the project,
  called by its own scripts - the rule of `Factory.Criteria.Allowlist`):

  | gate | stage | text |
  |---|---|---|
  | `contrast` | `gate:contrast` | `contrast WCAG AA (4.5:1 text, 3:1 large) on / at 375, 768, 1280 px` |
  | `axe` | `gate:axe` | `axe: no serious or critical violation` (the script reads `limits.axe_impacts`, the list of levels that fail, never the sentence in `limits.axe`) |
  | `perf` | `gate:perf` | `performance: lcp_ms <= 2500` |
  | `overflow` | `gate:overflow` | `no horizontal scroll at 375 px` |
  | `e2e` | `gate:e2e` | `end-to-end flows: <flow>; <flow>` |
  | `visual` | `gate:visual` | `visual regression: screenshots match the committed baseline` |

  A stage the project did not declare gives a criterion with `missing: true` and no command: the
  milestone FAILS it (the foundation owes the stage), it is never inconclusive.

  The scripts read what to check from `_management/conception/quality-gates.json`
  (`write_contract/4`), rewritten before every milestone with the URL of the running app.

  ## Where there is no URL (FAB-705.7)

  A roadmap whose `quality` says `"screens": "stage"` (a terminal program, a native window) gets
  TWO criteria: `e2e` and `screens` (stage `gate:screens`, `screens: <names> written to
  <folder>`). The other four need a web page. The contract then carries `"screens": {"dir",
  "names"}`: the folder `screens_dir/2` (written relative to the project root, so a worktree's
  gate writes into its own tree), which `write_contract/4` EMPTIES, and in which the project's
  command writes one `<name>.png`, `<name>.txt` or `<name>.svg` (the toolkit's own export, up to
  2 MB) per name; a name left without a file fails the gate (`missing_screens/3`).
  """

  alias Factory.Management.CiFile
  alias Factory.Management.Json
  alias Factory.Milestone.Server

  @gates ~w(contrast axe perf overflow e2e visual)
  @stage_gates ~w(e2e screens)
  # In the order a name's file is taken when there is more than one (`Factory.Conception.Phases`).
  @screen_files ~w(.png .txt .svg)
  @svg_limit 2 * 1024 * 1024
  @contract "_management/conception/quality-gates.json"

  @typedoc "A quality gate turned into a milestone criterion."
  @type criterion :: %{
          gate: String.t(),
          text: String.t(),
          command: String.t() | nil,
          missing: boolean()
        }

  @doc """
  The commands of the `gate:*` stages of the tree's `ci.json`, when the tree also declares
  `serve` (R-Z46); no `serve`, no commands. A command that runs one of them needs the app up
  (`runs_gate?/2`), whichever way its task or milestone was born.
  """
  @spec gate_commands(Path.t()) :: [String.t()]
  def gate_commands(root) do
    with {:ok, _spec} <- Server.declared(root),
         %CiFile{} = ci <- CiFile.load(root) do
      for gate <- @gates,
          command = get_in(CiFile.stage(ci, stage_name(gate)), ["command"]),
          is_binary(command) and command != "",
          do: command
    else
      _ -> []
    end
  end

  @doc "Whether `command` contains the command of one of `gates` (`gate_commands/1`)."
  @spec runs_gate?(term(), [String.t()]) :: boolean()
  def runs_gate?(command, gates) when is_binary(command),
    do: Enum.any?(gates, &String.contains?(command, &1))

  def runs_gate?(_command, _gates), do: false

  @doc "The gate names, in the order the milestone runs them."
  @spec names() :: [String.t()]
  def names, do: @gates

  @doc "The `ci.json` stage of a gate (`\"gate:contrast\"`)."
  @spec stage_name(String.t()) :: String.t()
  def stage_name(gate), do: "gate:" <> gate

  @doc """
  The gate criteria of a roadmap `entry`: `[]` when the phase has no interface or the roadmap no
  `quality`; otherwise six (two in the `stage` mode), with the limits written in the text and
  the command of each stage.
  """
  @spec criteria(map(), map(), Path.t()) :: [criterion()]
  def criteria(%{"quality" => %{} = quality}, %{"interface" => true} = entry, root) do
    gates = if stage?(quality), do: @stage_gates, else: @gates

    Enum.map(gates, fn gate ->
      command = command(root, gate)
      text = if gate == "screens", do: screens_text(quality, entry), else: text(gate, quality)
      %{gate: gate, text: text, command: command, missing: is_nil(command)}
    end)
  end

  def criteria(_roadmap, _entry, _root), do: []

  @doc "Whether the project writes the screens itself (`quality.screens` is `\"stage\"`)."
  @spec stage?(map()) :: boolean()
  def stage?(quality), do: quality["screens"] == "stage"

  @doc "The folder of the screens of phase `phase_id` in the tree `root`."
  @spec screens_dir(Path.t(), String.t()) :: Path.t()
  def screens_dir(root, phase_id), do: Path.join(root, relative_screens_dir(phase_id))

  defp relative_screens_dir(phase_id),
    do: Path.join(["_management/conception/milestones", phase_id, "screens"])

  @doc """
  The names of a `stage` roadmap with none of `<name>.png`, `<name>.txt` or `<name>.svg` (an
  svg above 2 MB is not a screen), in the tree `root`.
  """
  @spec missing_screens(map(), map(), Path.t()) :: [String.t()]
  def missing_screens(%{"quality" => quality}, entry, root) do
    dir = screens_dir(root, entry["id"])

    Enum.reject(quality["pages"], fn name -> Enum.any?(@screen_files, &screen?(dir, name, &1)) end)
  end

  defp screen?(dir, name, ".svg") do
    match?(
      {:ok, %File.Stat{type: :regular, size: size}} when size <= @svg_limit,
      File.stat(Path.join(dir, name <> ".svg"))
    )
  end

  defp screen?(dir, name, extension), do: File.regular?(Path.join(dir, name <> extension))

  @doc "Why a `gate:screens` that passed did not deliver: the names it left without a file."
  @spec undelivered_screens([String.t()]) :: String.t()
  def undelivered_screens(names) do
    "the gate passed but wrote no <name>.png, <name>.txt nor <name>.svg (an svg up to 2 MB) " <>
      "for: #{Enum.join(names, ", ")}"
  end

  @doc """
  Writes the contract the project's gate scripts read (`url`, `widths`, `pages`, `flows`,
  `limits`) and returns its path. `url` is `nil` when the project declares no `serve` stage. In
  the `stage` mode it also carries `screens` (`dir` and `names`) and empties that folder, so a
  file of an earlier run never stands for a screen the command did not write.
  """
  @spec write_contract(map(), String.t() | nil, Path.t(), map()) :: Path.t()
  def write_contract(%{"quality" => quality}, url, root, entry \\ %{}) do
    path = Path.join(root, @contract)

    contract = %{
      "url" => url,
      "widths" => quality["widths"],
      "pages" => quality["pages"],
      "flows" => quality["flows"],
      "limits" =>
        quality
        |> Map.take(["contrast", "axe", "performance"])
        |> Map.put("axe_impacts", axe_impacts(quality["axe"]))
    }

    contract =
      if stage?(quality) do
        dir = screens_dir(root, entry["id"])
        _ = File.rm_rf!(dir)
        File.mkdir_p!(dir)
        # Relative: the file is committed, and the gates run in the root of the tree they are in.
        relative = relative_screens_dir(entry["id"])
        Map.put(contract, "screens", %{"dir" => relative, "names" => quality["pages"]})
      else
        contract
      end

    File.mkdir_p!(Path.dirname(path))
    File.write!(path, Json.encode!(contract))
    path
  end

  defp command(root, gate) do
    case root |> CiFile.load() |> CiFile.stage(stage_name(gate)) do
      %{"command" => command} when is_binary(command) ->
        case String.trim(command) do
          "" -> nil
          trimmed -> trimmed
        end

      _undeclared ->
        nil
    end
  end

  defp text("contrast", quality) do
    "contrast WCAG #{quality["contrast"]} (#{ratios(quality["contrast"])}) on " <>
      "#{Enum.join(quality["pages"], ", ")} at #{Enum.join(quality["widths"], ", ")} px"
  end

  defp text("axe", quality), do: "axe: #{quality["axe"]} violation"

  defp text("perf", %{"performance" => %{"metric" => metric, "limit" => limit}}),
    do: "performance: #{metric} #{comparison(metric)} #{limit}"

  defp text("overflow", quality), do: "no horizontal scroll at #{Enum.min(quality["widths"])} px"

  defp text("e2e", quality), do: "end-to-end flows: #{Enum.join(quality["flows"], "; ")}"

  defp text("visual", _quality),
    do: "visual regression: screenshots match the committed baseline"

  # The impact words of the axe sentence, whole word, any case, in the axis order.
  defp axe_impacts(axe) when is_binary(axe) do
    Regex.scan(~r/\b(minor|moderate|serious|critical)\b/i, axe)
    |> Enum.map(fn [_, word] -> String.downcase(word) end)
  end

  defp axe_impacts(_), do: []

  defp screens_text(quality, entry) do
    "screens: one <name>.png, <name>.txt or <name>.svg for " <>
      "#{Enum.join(quality["pages"], ", ")} " <>
      "written to _management/conception/milestones/#{entry["id"]}/screens"
  end

  defp ratios("AAA"), do: "7:1 text, 4.5:1 large"
  defp ratios(_aa), do: "4.5:1 text, 3:1 large"

  # A time is a ceiling, a Lighthouse score a floor.
  defp comparison("score"), do: ">="
  defp comparison(_time), do: "<="
end
