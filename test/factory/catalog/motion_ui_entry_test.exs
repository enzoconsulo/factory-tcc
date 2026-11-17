defmodule Factory.Catalog.MotionUiEntryTest do
  @moduledoc """
  Guard of the shipped `motion-ui` entry and its canary (FAB-707.30): interface motion with rules
  a check can hold a builder to. The canary measures something only if every hidden criterion
  fails on the seed as shipped.
  """

  use ExUnit.Case, async: true

  alias Factory.Catalog

  @canary Path.expand("../../../priv/canaries/motion-ui", __DIR__)

  setup do
    {:ok, entry: Catalog.get("motion-ui")}
  end

  test "valid against the catalog format, with a row in INDEX.md", %{entry: entry} do
    assert entry, "priv/specialists/motion-ui.md is missing"
    assert Catalog.validate(entry) == []
    assert entry.fields["labels"] == "motion-ui"
    assert {"motion-ui", _} = List.keyfind(Catalog.summaries(), "motion-ui", 0)
  end

  test "the origin and the licence name the source", %{entry: entry} do
    assert entry.fields["origin"] =~ "emilkowalski/skills"
    assert entry.fields["origin"] =~ "64eb3de"
    assert entry.fields["license"] =~ "MIT"
  end

  test "the body holds the rules a check can hold a builder to", %{entry: entry} do
    for word <- [
          "transform",
          "opacity",
          "transition: all",
          "ease-out",
          "ease-in",
          "linear",
          "cubic-bezier",
          "transform-origin",
          "prefers-reduced-motion",
          "(hover: hover)",
          "500 ms",
          "50 ms"
        ] do
      assert entry.body =~ word, word
    end
  end

  test "the canary has the shape of the other builder canaries" do
    spec = @canary |> Path.join("canary.json") |> File.read!() |> Jason.decode!()

    assert spec["stack"] == ["motion-ui"]
    assert length(spec["visible"]) in 1..2
    assert length(spec["hidden"]) in 7..11
    assert File.regular?(Path.join(@canary, "hidden/_canary/check.mjs"))

    for area <- spec["areas"], do: assert(File.regular?(Path.join([@canary, "seed", area])), area)
  end

  @tag :tmp_dir
  test "the visible checks pass on the seed and every hidden check fails on it", %{tmp_dir: tmp} do
    node = System.find_executable("node") || flunk("node is not on the PATH")
    spec = @canary |> Path.join("canary.json") |> File.read!() |> Jason.decode!()
    File.cp_r!(Path.join(@canary, "seed"), tmp)
    File.cp_r!(Path.join(@canary, "hidden"), tmp)

    for %{"command" => "node " <> args, "text" => text} <- spec["visible"] do
      {out, code} = System.cmd(node, String.split(args), cd: tmp, stderr_to_stdout: true)
      assert code == 0, "visible check fails on the seed: #{text}\n#{out}"
    end

    for %{"command" => "node " <> args, "text" => text} <- spec["hidden"] do
      {out, code} = System.cmd(node, String.split(args), cd: tmp, stderr_to_stdout: true)
      assert code != 0, "hidden check passes on the seed, so it measures nothing: #{text}\n#{out}"
    end
  end
end
