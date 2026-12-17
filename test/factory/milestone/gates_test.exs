defmodule Factory.Milestone.GatesTest do
  @moduledoc """
  FAB-705.3: the quality gates of an interface phase come from the concept's limits; each one is
  a stage of the project's `_management/ci.json`, and a stage the foundation did not declare is a
  `missing` gate (it fails, it is never inconclusive).
  """

  use ExUnit.Case, async: true

  alias Factory.Milestone.Gates

  @gates ~w(contrast axe perf overflow e2e visual)

  setup do
    root = Path.join(System.tmp_dir!(), "gates-#{System.unique_integer([:positive])}")
    File.mkdir_p!(Path.join(root, "_management"))
    on_exit(fn -> File.rm_rf(root) end)
    %{root: root}
  end

  defp ci_json(root, gates) do
    stages =
      [%{"name" => "tests", "command" => "mix test"}] ++
        Enum.map(gates, &%{"name" => "gate:#{&1}", "command" => "elixir gates/#{&1}.exs"})

    File.write!(Path.join(root, "_management/ci.json"), Jason.encode!(%{"stages" => stages}))
  end

  defp roadmap do
    %{
      "quality" => %{
        "contrast" => "AA",
        "axe" => "no serious or critical",
        "performance" => %{"metric" => "lcp_ms", "limit" => 2500},
        "widths" => [375, 768, 1280],
        "pages" => ["/"],
        "flows" => ["sign up", "buy a ticket"]
      },
      "phases" => [%{"id" => "P1", "interface" => true}, %{"id" => "P2"}]
    }
  end

  test "an interface phase gets six criteria written with the limits and the ci.json commands",
       %{root: root} do
    ci_json(root, @gates)
    [p1, _] = roadmap()["phases"]
    criteria = Gates.criteria(roadmap(), p1, root)

    assert Enum.map(criteria, & &1.gate) == @gates
    assert Enum.all?(criteria, &(&1.missing == false))

    for criterion <- criteria do
      assert criterion.command == "elixir gates/#{criterion.gate}.exs"
    end

    texts = Enum.map_join(criteria, "\n", & &1.text)
    assert texts =~ "2500"
    assert texts =~ "375"
    assert texts =~ "contrast WCAG AA (4.5:1 text, 3:1 large) on / at 375, 768, 1280 px"
    assert texts =~ "performance: lcp_ms <= 2500"
    assert texts =~ "no horizontal scroll at 375 px"
    assert texts =~ "end-to-end flows: sign up; buy a ticket"
    assert texts =~ "axe: no serious or critical violation"
    assert texts =~ "visual regression: screenshots match the committed baseline"
  end

  test "a phase without interface, or a roadmap without quality, has no gate", %{root: root} do
    ci_json(root, @gates)
    [p1, p2] = roadmap()["phases"]
    assert Gates.criteria(roadmap(), p2, root) == []
    assert Gates.criteria(Map.delete(roadmap(), "quality"), p1, root) == []
  end

  test "a gate whose stage is not declared is missing, without a command", %{root: root} do
    ci_json(root, @gates -- ["perf"])
    [p1, _] = roadmap()["phases"]
    criteria = Gates.criteria(roadmap(), p1, root)

    assert length(criteria) == 6
    assert %{missing: true, command: nil} = Enum.find(criteria, &(&1.gate == "perf"))
    assert Enum.count(criteria, & &1.missing) == 1
  end

  test "the contract for the project's scripts carries the url, the widths and the limits",
       %{root: root} do
    path = Gates.write_contract(roadmap(), "http://127.0.0.1:4173", root)

    assert path == Path.join(root, "_management/conception/quality-gates.json")
    text = File.read!(path)
    assert String.ends_with?(text, "}\n"), "quality-gates.json must end in a newline (FAB-404.9)"
    contract = Jason.decode!(text)
    assert contract["url"] == "http://127.0.0.1:4173"
    assert contract["widths"] == [375, 768, 1280]
    assert contract["pages"] == ["/"]
    assert contract["flows"] == ["sign up", "buy a ticket"]
    assert contract["limits"]["performance"] == %{"metric" => "lcp_ms", "limit" => 2500}
    assert contract["limits"]["contrast"] == "AA"
  end

  test "limits.axe_impacts lists the impact words of the axe sentence, in order", %{root: root} do
    for {axe, expected} <- [
          {"no serious or critical", ["serious", "critical"]},
          {"critical", ["critical"]},
          {"No Moderate, serious", ["moderate", "serious"]},
          {"none", []}
        ] do
      roadmap = put_in(roadmap(), ["quality", "axe"], axe)
      path = Gates.write_contract(roadmap, "http://127.0.0.1:4173", root)
      limits = path |> File.read!() |> Jason.decode!() |> Map.fetch!("limits")
      assert limits["axe_impacts"] == expected, axe
      assert limits["axe"] == axe
    end
  end

  # R-U11: the toolkit's own export (Textual saves an svg) is a stage screen; an svg above
  # 2 MB is not, and no file at all is still missing.
  test "missing_screens/3: an svg stands for the name, an svg above 2 MB does not", %{root: root} do
    roadmap = %{"quality" => %{"screens" => "stage", "pages" => ["main", "detail", "big"]}}
    entry = %{"id" => "P1"}
    dir = Gates.screens_dir(root, "P1")
    File.mkdir_p!(dir)
    File.write!(Path.join(dir, "main.svg"), "<svg/>")
    File.write!(Path.join(dir, "big.svg"), :binary.copy("x", 2 * 1024 * 1024 + 1))

    assert Gates.missing_screens(roadmap, entry, root) == ["detail", "big"]
  end
end
