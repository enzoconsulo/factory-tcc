defmodule Factory.Conception.RoadmapTest do
  use ExUnit.Case, async: true

  alias Factory.Conception.Roadmap

  test "extract reads a roadmap whose text carries a fence inside a string (FAB-407.11)" do
    json = Jason.encode!(%{"phases" => [%{"id" => "a", "objective" => "run ```mix test``` now"}]})
    text = "Roadmap:\n\n```json\n#{json}\n```\n\nDone."

    assert {:ok, %{"phases" => [%{"id" => "a", "objective" => objective}]}, prose} =
             Roadmap.extract(text)

    assert objective =~ "```mix test```"
    assert prose =~ "Roadmap:" and prose =~ "Done." and not (prose =~ "```")
  end

  describe "FAB-705.3 · quality limits and interface phases" do
    defp phase(id, extra \\ %{}) do
      Map.merge(
        %{
          "id" => id,
          "title" => "phase #{id}",
          "objective" => "what is true after #{id}",
          "deliverables" => ["thing #{id}"],
          "milestone" => %{"criterion" => "#{id} works", "command" => "mix test"},
          "planned_tasks" => Enum.map(1..8, &"task #{&1}"),
          "depends_on" => []
        },
        extra
      )
    end

    defp quality(extra \\ %{}) do
      Map.merge(
        %{
          "contrast" => "AA",
          "axe" => "no serious or critical",
          "performance" => %{"metric" => "lcp_ms", "limit" => 2500},
          "flows" => ["sign up and see the dashboard"]
        },
        extra
      )
    end

    test "an interface phase without quality is refused" do
      roadmap = %{"phases" => [phase("P1", %{"interface" => true})]}
      assert {:error, {:invalid_quality, _field}} = Roadmap.validate(roadmap)
    end

    test "a non-numeric performance limit or no flow is refused" do
      for bad <- [
            quality(%{"performance" => %{"metric" => "lcp_ms", "limit" => "fast"}}),
            quality(%{"performance" => %{"metric" => "lcp_ms"}}),
            quality(%{"flows" => []}),
            Map.delete(quality(), "flows")
          ] do
        roadmap = %{"quality" => bad, "phases" => [phase("P1", %{"interface" => true})]}
        assert {:error, {:invalid_quality, _field}} = Roadmap.validate(roadmap), inspect(bad)
      end
    end

    test "quality and interface survive validation, with the defaults filled in" do
      roadmap = %{
        "quality" => quality(),
        "phases" => [phase("P1", %{"interface" => true}), phase("P2", %{"depends_on" => ["P1"]})]
      }

      assert {:ok, %{"quality" => q, "phases" => [p1, p2]}} = Roadmap.validate(roadmap)
      assert q["performance"] == %{"metric" => "lcp_ms", "limit" => 2500}
      assert q["widths"] == [375, 768, 1280]
      assert q["pages"] == ["/"]
      assert q["flows"] == ["sign up and see the dashboard"]
      assert q["contrast"] == "AA"
      assert p1["interface"] == true
      refute p2["interface"]
    end

    test "a roadmap without interface phases nor quality is unchanged" do
      assert {:ok, map} = Roadmap.validate(%{"phases" => [phase("P1")]})
      refute Map.has_key?(map, "quality")
      assert map["phases"] == [phase("P1")]
    end
  end
end
