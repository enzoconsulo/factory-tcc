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
      roadmap = %{"surface" => "web", "phases" => [phase("P1", %{"interface" => true})]}
      assert {:error, {:invalid_quality, _field}} = Roadmap.validate(roadmap)
    end

    test "a non-numeric performance limit or no flow is refused" do
      for bad <- [
            quality(%{"performance" => %{"metric" => "lcp_ms", "limit" => "fast"}}),
            quality(%{"performance" => %{"metric" => "lcp_ms"}}),
            quality(%{"flows" => []}),
            Map.delete(quality(), "flows")
          ] do
        roadmap = %{
          "surface" => "web",
          "quality" => bad,
          "phases" => [phase("P1", %{"interface" => true})]
        }

        assert {:error, {:invalid_quality, _field}} = Roadmap.validate(roadmap), inspect(bad)
      end
    end

    test "quality and interface survive validation, with the defaults filled in" do
      roadmap = %{
        "surface" => "web",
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
      assert {:ok, map} = Roadmap.validate(%{"surface" => "none", "phases" => [phase("P1")]})
      refute Map.has_key?(map, "quality")
      assert map["phases"] == [phase("P1")]
      assert map["surface"] == "none"
    end
  end

  describe "FAB-407.23 · the surface of the product" do
    defp screen_phase(id), do: phase(id, %{"interface" => true})

    defp with_screen(surface, extra \\ %{}) do
      %{"surface" => surface, "quality" => quality(extra), "phases" => [screen_phase("P1")]}
    end

    test "a new roadmap without `surface` is refused" do
      assert {:error, {:invalid_surface, nil}} = Roadmap.validate(%{"phases" => [phase("P1")]})

      assert {:error, {:invalid_surface, nil}} =
               Roadmap.validate(Map.delete(with_screen("web"), "surface"))
    end

    test "a surface outside the list is refused" do
      for bad <- ["tv", "", "Web App", 3, true] do
        roadmap = %{"surface" => bad, "phases" => [phase("P1")]}
        assert {:error, {:invalid_surface, _}} = Roadmap.validate(roadmap), inspect(bad)
      end
    end

    test "the five surfaces pass and are kept" do
      for surface <- ~w(web mobile desktop terminal none) do
        assert {:ok, %{"surface" => ^surface}} =
                 Roadmap.validate(%{"surface" => surface, "phases" => [phase("P1")]})
      end

      for surface <- ~w(web mobile desktop) do
        assert {:ok, %{"surface" => ^surface}} = Roadmap.validate(with_screen(surface))
      end

      assert Roadmap.surfaces() == ~w(web mobile desktop terminal none)
    end

    test "case and spaces around the value are forgiven" do
      assert {:ok, %{"surface" => "mobile"}} =
               Roadmap.validate(%{"surface" => " Mobile ", "phases" => [phase("P1")]})
    end

    # FAB-705.7 changed this rule on purpose: a terminal product's screens come from its own
    # `gate:screens` stage, so only `none` still refuses an interface phase.
    test "none with an interface phase is refused, naming the phase" do
      roadmap = %{
        "surface" => "none",
        "quality" => quality(),
        "phases" => [phase("P1"), phase("P2", %{"interface" => true, "depends_on" => ["P1"]})]
      }

      assert {:error, {:interface_without_screen, "P2", "none"}} = Roadmap.validate(roadmap)

      sentence = Factory.Conception.refusal_summary({:interface_without_screen, "P2", "none"})
      assert sentence =~ "P2"
      assert sentence =~ "none"
    end

    test "FAB-705.7 · terminal with an interface phase passes in `stage`, without performance" do
      roadmap = with_screen("terminal") |> update_in(["quality"], &Map.delete(&1, "performance"))

      assert {:ok, %{"surface" => "terminal", "quality" => q}} = Roadmap.validate(roadmap)
      assert q["screens"] == "stage"
      assert q["pages"] == ["main"]
      assert q["performance"] == nil
      assert q["widths"] == []
      assert q["flows"] == ["sign up and see the dashboard"]

      assert {:ok, %{"quality" => %{"widths" => [], "pages" => ["main", "detail-2"]}}} =
               Roadmap.validate(
                 with_screen("terminal", %{"widths" => [80], "pages" => ["main", "detail-2"]})
               )
    end

    test "FAB-705.7 · the screens mode is limited by the surface" do
      for {surface, mode} <- [{"terminal", "url"}, {"web", "stage"}, {"none", "stage"}] do
        roadmap = with_screen(surface, %{"screens" => mode})
        roadmap = if surface == "none", do: %{roadmap | "phases" => [phase("P1")]}, else: roadmap

        assert {:error, {:invalid_quality, "screens"}} = Roadmap.validate(roadmap),
               "#{surface} with #{mode}"
      end

      assert {:ok, %{"quality" => desktop}} = Roadmap.validate(with_screen("desktop"))
      refute Map.has_key?(desktop, "screens"), "url mode keeps the block as it was"
      assert desktop["widths"] == [1024, 1280]

      for surface <- ~w(desktop mobile) do
        assert {:ok, %{"quality" => %{"screens" => "stage", "pages" => ["main"]}}} =
                 Roadmap.validate(with_screen(surface, %{"screens" => "stage"}))
      end

      assert {:ok, %{"quality" => web}} =
               Roadmap.validate(with_screen("web", %{"screens" => "url"}))

      refute Map.has_key?(web, "screens")
    end

    test "FAB-705.7 · a stage screen name becomes a file name: anything else is refused" do
      for bad <- [["../x"], ["Main"], ["/"], ["a b"], []] do
        assert {:error, {:invalid_quality, "pages"}} =
                 Roadmap.validate(with_screen("terminal", %{"pages" => bad})),
               inspect(bad)
      end
    end

    test "an old roadmap without the field reads web with an interface phase, none without" do
      assert Roadmap.surface(%{"phases" => [phase("P1"), screen_phase("P2")]}) == :web
      assert Roadmap.surface(%{"phases" => [phase("P1")]}) == :none
    end

    test "a written surface reads as its atom" do
      for surface <- ~w(web mobile desktop terminal none) do
        assert Roadmap.surface(%{"surface" => surface, "phases" => [phase("P1")]}) ==
                 String.to_atom(surface)
      end
    end

    test "absent widths take the surface's default; written widths stay" do
      for {surface, widths} <- [
            {"web", [375, 768, 1280]},
            {"mobile", [390]},
            {"desktop", [1024, 1280]}
          ] do
        assert {:ok, %{"quality" => %{"widths" => ^widths}}} =
                 Roadmap.validate(with_screen(surface))

        assert Roadmap.default_widths(String.to_atom(surface)) == widths
      end

      for surface <- ~w(web mobile desktop) do
        assert {:ok, %{"quality" => %{"widths" => [320, 1440]}}} =
                 Roadmap.validate(with_screen(surface, %{"widths" => [320, 1440]}))
      end
    end
  end
end
