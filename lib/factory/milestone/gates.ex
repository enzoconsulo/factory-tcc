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
  | `axe` | `gate:axe` | `axe: no serious or critical violation` |
  | `perf` | `gate:perf` | `performance: lcp_ms <= 2500` |
  | `overflow` | `gate:overflow` | `no horizontal scroll at 375 px` |
  | `e2e` | `gate:e2e` | `end-to-end flows: <flow>; <flow>` |
  | `visual` | `gate:visual` | `visual regression: screenshots match the committed baseline` |

  A stage the project did not declare gives a criterion with `missing: true` and no command: the
  milestone FAILS it (the foundation owes the stage), it is never inconclusive.

  The scripts read what to check from `_management/conception/quality-gates.json`
  (`write_contract/3`), rewritten before every milestone with the URL of the running app.
  """

  alias Factory.Management.CiFile
  alias Factory.Management.Json

  @gates ~w(contrast axe perf overflow e2e visual)
  @contract "_management/conception/quality-gates.json"

  @typedoc "A quality gate turned into a milestone criterion."
  @type criterion :: %{
          gate: String.t(),
          text: String.t(),
          command: String.t() | nil,
          missing: boolean()
        }

  @doc "The gate names, in the order the milestone runs them."
  @spec names() :: [String.t()]
  def names, do: @gates

  @doc "The `ci.json` stage of a gate (`\"gate:contrast\"`)."
  @spec stage_name(String.t()) :: String.t()
  def stage_name(gate), do: "gate:" <> gate

  @doc """
  The gate criteria of a roadmap `entry`: `[]` when the phase has no interface or the roadmap no
  `quality`; otherwise six, with the limits written in the text and the command of each stage.
  """
  @spec criteria(map(), map(), Path.t()) :: [criterion()]
  def criteria(%{"quality" => %{} = quality}, %{"interface" => true}, root) do
    Enum.map(@gates, fn gate ->
      command = command(root, gate)
      %{gate: gate, text: text(gate, quality), command: command, missing: is_nil(command)}
    end)
  end

  def criteria(_roadmap, _entry, _root), do: []

  @doc """
  Writes the contract the project's gate scripts read (`url`, `widths`, `pages`, `flows`,
  `limits`) and returns its path. `url` is `nil` when the project declares no `serve` stage.
  """
  @spec write_contract(map(), String.t() | nil, Path.t()) :: Path.t()
  def write_contract(%{"quality" => quality}, url, root) do
    path = Path.join(root, @contract)

    contract = %{
      "url" => url,
      "widths" => quality["widths"],
      "pages" => quality["pages"],
      "flows" => quality["flows"],
      "limits" => Map.take(quality, ["contrast", "axe", "performance"])
    }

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

  defp ratios("AAA"), do: "7:1 text, 4.5:1 large"
  defp ratios(_aa), do: "4.5:1 text, 3:1 large"

  # A time is a ceiling, a Lighthouse score a floor.
  defp comparison("score"), do: ">="
  defp comparison(_time), do: "<="
end
