defmodule Factory.Foundation.EntryRuleTest do
  @moduledoc """
  The entry rule of the foundation proof (FAB-506.2): no ecosystem, stack label or catalog entry
  enters the factory without a foundation sheet. For each ecosystem of the catalog: it declares
  `deps`, it has a sheet in `Factory.Foundation`, and every scenario the sheet says applies has its
  file and, when the battery's modules are loaded in this run, one generated test for that
  ecosystem. For each label of `Factory.Stack` and of `Factory.Catalog.list/0`: the ecosystem it
  builds on has a sheet.

  Not async: an async: false module runs after every test file of the run is loaded, so the
  generated tests of the scenario modules can be read here.
  """

  use ExUnit.Case, async: false

  alias Factory.Catalog
  alias Factory.Ecosystems
  alias Factory.Foundation
  alias Factory.Stack

  @moduletag :foundation
  @moduletag ecosystem: :any

  # Every `{scenario, ecosystem}` cell of a scenario test loaded in this run.
  defp generated_cells do
    for {module, _} <- :code.all_loaded(),
        String.starts_with?(Atom.to_string(module), "Elixir.Factory.Foundation.P"),
        function_exported?(module, :__ex_unit__, 0),
        test <- module.__ex_unit__().tests,
        cell = test.tags[:foundation],
        into: MapSet.new(),
        do: cell
  end

  test "every ecosystem of the catalog declares deps and has a foundation sheet" do
    for ecosystem <- Ecosystems.catalog() do
      assert Map.get(ecosystem, :deps) in [:managed, :toolchain],
             "#{ecosystem.id} declares no `deps` in lib/factory/ecosystems.ex"

      sheet = Foundation.sheet(ecosystem.id)
      assert sheet, Foundation.missing_sheet(ecosystem.id)
      assert sheet.deps == ecosystem.deps, "the sheet of #{ecosystem.id} says another `deps`"

      for scenario <- Foundation.ecosystem_scenarios() do
        assert scenario in sheet.applies or Map.has_key?(sheet.not_applicable, scenario),
               "the sheet of #{ecosystem.id} neither applies #{scenario} nor says why not"
      end
    end
  end

  test "the registry holds the ten scenarios of the proof, in table order" do
    assert Foundation.scenario_ids() == [:p1, :p2, :p3, :p4, :p5, :p6, :p7, :p8, :p9, :p10]
  end

  test "every scenario a sheet applies has its file, which generates its tests from the registry" do
    for {id, %{file: file, scope: scope}} <- Foundation.scenarios() do
      path = Path.join(__DIR__, file)
      assert File.regular?(path), "scenario #{id}: #{file} is missing"
      source = File.read!(path)

      case scope do
        :ecosystem -> assert source =~ "Foundation.applicable(:#{id})", "#{file}: not generated"
        :agnostic -> assert source =~ "foundation: {:#{id}, :any}", "#{file}: no cell tag"
      end
    end
  end

  test "every cell the registry applies is a test of this run (when its module is loaded)" do
    cells = generated_cells()
    loaded = MapSet.new(cells, fn {scenario, _} -> scenario end)

    for scenario <- Foundation.ecosystem_scenarios(),
        scenario in loaded,
        sheet <- Foundation.applicable(scenario) do
      assert {scenario, sheet.id} in cells,
             "no test of #{scenario} for #{sheet.id}: " <> Foundation.missing_sheet(sheet.id)
    end

    for scenario <- Foundation.agnostic_scenarios(), scenario in loaded do
      assert {scenario, :any} in cells
    end
  end

  test "every stack and catalog label that builds on an ecosystem points to one with a sheet" do
    labels =
      Stack.reachable_labels()
      |> Enum.concat(Enum.flat_map(Catalog.list(), &Catalog.labels/1))
      |> Enum.uniq()
      |> Enum.sort()

    for label <- labels do
      case Foundation.ecosystem_of(label) do
        {:ok, id} ->
          assert Foundation.sheet(id), Foundation.missing_sheet(id)

        :none ->
          :ok

        :unknown ->
          flunk(
            "the label #{label} points to no known ecosystem: place it in " <>
              "Factory.Foundation (@label_ecosystems or @no_ecosystem), then " <>
              Foundation.missing_sheet(label)
          )
      end
    end
  end

  test "an ecosystem with no sheet fails with the sentence that says what to add" do
    assert Foundation.sheet(:cobol) == nil

    assert Foundation.missing_sheet(:cobol) ==
             "add a foundation sheet for cobol (lib/factory/foundation.ex) and run " <>
               "mix factory.foundation"

    assert Foundation.ecosystem_of("cobol") == :unknown
  end
end
