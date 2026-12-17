defmodule Factory.Catalog.VisualCraftEntryTest do
  @moduledoc """
  Guard of the shipped `visual-craft` entry (FAB-407.31): how far to take a screen. It goes to
  every screen task of a web, mobile or desktop product, never to a terminal one.
  """

  use ExUnit.Case, async: true

  alias Factory.Catalog
  alias Factory.Catalog.Selection

  setup do
    {:ok, entry: Catalog.get("visual-craft")}
  end

  test "valid against the catalog format, with a row in INDEX.md", %{entry: entry} do
    assert entry, "priv/specialists/visual-craft.md is missing"
    assert Catalog.validate(entry) == []
    assert entry.fields["labels"] == "visual-craft"
    assert {"visual-craft", _} = List.keyfind(Catalog.summaries(), "visual-craft", 0)
  end

  test "the origin and the licence name the sources", %{entry: entry} do
    for source <- ~w(impeccable taste-skill emilkowalski/skills frontend-design) do
      assert entry.fields["origin"] =~ source, source
      assert entry.fields["license"] =~ source, source
    end
  end

  test "the body holds the bar: signature, depth, drawn data, motion, every state", %{
    entry: entry
  } do
    for word <- ["signature element", "Three planes", "shape", "Live", "Idle", "sketch"] do
      assert entry.body =~ word, word
    end
  end

  test "it follows the interface entry on every surface with a canvas, never in a terminal" do
    for {surface, path, before} <- [
          {:web, "src/pages/Cart.tsx", "interface"},
          {:mobile, "src/screens/home.tsx", "interface-mobile"},
          {:desktop, "Views/Main.xaml", "interface-desktop"}
        ] do
      assert [^before, "visual-craft" | _] = Selection.for_task([path], [], surface: surface)
    end

    refute "visual-craft" in Selection.for_task(["internal/ui/list.go"], [], surface: :terminal)
    refute "visual-craft" in Selection.for_task(["cmd/app/main.css"], [], surface: :terminal)
    refute "visual-craft" in Selection.for_task(["lib/ledger.ex"], [])
  end
end
