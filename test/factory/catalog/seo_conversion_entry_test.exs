defmodule Factory.Catalog.SeoConversionEntryTest do
  @moduledoc """
  Guard of the shipped `seo-conversion` entry and its canary (FAB-707.32): a public page that is
  found and that sells, with rules a check can read in the built HTML. The canary measures
  something only if every hidden criterion fails on the seed as shipped.
  """

  use ExUnit.Case, async: true

  alias Factory.Catalog

  @canary Path.expand("../../../priv/canaries/seo-conversion", __DIR__)

  setup do
    {:ok, entry: Catalog.get("seo-conversion")}
  end

  test "valid against the catalog format, with a row in INDEX.md", %{entry: entry} do
    assert entry, "priv/specialists/seo-conversion.md is missing"
    assert Catalog.validate(entry) == []
    assert entry.fields["labels"] == "seo-conversion"
    assert {"seo-conversion", _} = List.keyfind(Catalog.summaries(), "seo-conversion", 0)
  end

  test "the origin and the licence name the source", %{entry: entry} do
    assert entry.fields["origin"] =~ "coreyhaines31/marketingskills"
    assert entry.fields["origin"] =~ "1f83744"
    assert entry.fields["license"] =~ "MIT"
  end

  test "the body holds the rules a check can hold a builder to", %{entry: entry} do
    for word <- [
          "never invent",
          "JSON-LD",
          "60 characters",
          "140-160",
          "<h1>",
          "lang",
          "canonical",
          "og:title",
          "og:description",
          "og:image",
          "1200x630",
          "twitter:card",
          "Product",
          "Offer",
          "priceCurrency",
          "availability",
          "BreadcrumbList",
          "Organization",
          "sitemap.xml",
          "robots.txt",
          "alt",
          "guest checkout",
          "aggregateRating"
        ] do
      assert entry.body =~ word, word
    end
  end

  test "the canary has the shape of the other builder canaries" do
    spec = @canary |> Path.join("canary.json") |> File.read!() |> Jason.decode!()

    assert spec["stack"] == ["seo-conversion"]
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
