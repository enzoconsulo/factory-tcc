defmodule Factory.Catalog.InterfaceTerminalEntryTest do
  @moduledoc """
  Guard of the `interface-terminal` canary (FAB-707.38): a co-op hours report in plain Node whose
  hidden checks run the CLI and read width, escape codes and column alignment. The canary measures
  something only if every hidden criterion fails on the seed as shipped.
  """

  use ExUnit.Case, async: true

  @canary Path.expand("../../../priv/canaries/interface-terminal", __DIR__)

  test "the canary has the shape of the other builder canaries" do
    spec = @canary |> Path.join("canary.json") |> File.read!() |> Jason.decode!()

    assert spec["stack"] == ["interface-terminal"]
    assert length(spec["visible"]) in 1..2
    assert length(spec["hidden"]) in 7..10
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
