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
end
