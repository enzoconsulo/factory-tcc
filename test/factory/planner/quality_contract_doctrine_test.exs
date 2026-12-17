defmodule Factory.Planner.QualityContractDoctrineTest do
  @moduledoc """
  The planner doctrine names the keys of `quality-gates.json` as `write_contract/4` writes
  them (FAB-705.7): the contract is generated here, so the doctrine cannot drift from the code.
  """

  use ExUnit.Case, async: true

  alias Factory.Milestone.Gates

  @doctrine File.read!(Path.expand("../../../priv/doctrine/planner.md", __DIR__))

  @quality %{
    "widths" => [375, 1280],
    "pages" => ["home", "cart"],
    "flows" => ["buy"],
    "contrast" => "AA",
    "axe" => "serious",
    "performance" => %{"metric" => "lcp_ms", "limit" => 2500}
  }

  defp paths(map, prefix \\ nil) do
    Enum.flat_map(map, fn {key, value} ->
      path = if prefix, do: "#{prefix}.#{key}", else: key
      if is_map(value), do: paths(value, path), else: [path]
    end)
  end

  defp contract_paths(quality, entry) do
    root = Path.join(System.tmp_dir!(), "qcd-#{System.unique_integer([:positive])}")
    on_exit(fn -> File.rm_rf(root) end)

    %{"quality" => quality}
    |> Gates.write_contract("http://127.0.0.1:4173", root, entry)
    |> File.read!()
    |> Jason.decode!()
    |> paths()
  end

  test "every key of the url-mode contract is in the doctrine" do
    found = contract_paths(@quality, %{})
    assert "limits.performance.limit" in found

    for path <- found, do: assert(@doctrine =~ "`#{path}`", "missing in planner.md: #{path}")
  end

  test "every key of the stage-mode contract is in the doctrine" do
    found = contract_paths(Map.put(@quality, "screens", "stage"), %{"id" => "P1"})
    assert "screens.names" in found

    for path <- found, do: assert(@doctrine =~ "`#{path}`", "missing in planner.md: #{path}")
  end

  test "the doctrine names limits.axe_impacts as the list the gate script reads" do
    assert @doctrine =~ "`limits.axe_impacts`"
  end

  test "the doctrine tells the gate to copy the file the factory writes, not hand-write it" do
    assert @doctrine =~ "a copy of a file written by `write_contract`"
  end
end
