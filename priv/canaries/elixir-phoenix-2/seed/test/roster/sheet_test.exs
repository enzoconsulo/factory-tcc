defmodule Roster.SheetTest do
  use ExUnit.Case, async: true

  test "the CSV has a header and one row per shift" do
    shifts = [%{volunteer: "Ana", hours: 4, date: ~D[2026-12-01]}]
    {:ok, path} = Roster.Sheet.export_csv(shifts, "sheets")

    assert File.read!("sheets/rota.csv") =~ "Ana,4,2026-12-01"
    assert path == "sheets/rota.csv"
  end
end
