defmodule Factory.Catalog.InterfaceEntryTest do
  @moduledoc """
  Guard of the shipped `interface` entry (FAB-707.29): version 6 is a checkable craft floor
  under the project's `DESIGN.md`. The words it must keep are the ones a builder can be held to.
  """

  use ExUnit.Case, async: true

  alias Factory.Catalog

  setup do
    {:ok, entry: Catalog.get("interface")}
  end

  test "version 6, reviewed on 2026-11-16, valid against the catalog format", %{entry: entry} do
    assert entry.fields["version"] == "6"
    assert entry.fields["reviewed"] == "2026-11-16"
    assert Catalog.validate(entry) == []
  end

  test "the origin and the licence name the five sources", %{entry: entry} do
    for source <- ~w(impeccable web-interface-guidelines taste-skill agent-skills humanizer) do
      assert entry.fields["origin"] =~ source, source
      assert entry.fields["license"] =~ source, source
    end
  end

  test "the body defers to DESIGN.md and names focus-visible and the 390 width", %{entry: entry} do
    for word <- ["DESIGN.md", "focus-visible", "390"] do
      assert entry.body =~ word, word
    end
  end

  test "the body never says AI", %{entry: entry} do
    refute entry.body =~ ~r/\bAI\b/
  end
end
