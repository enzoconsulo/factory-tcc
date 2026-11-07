defmodule Pantry.ReportTest do
  use ExUnit.Case, async: true

  test "the CSV has a header and one row per item" do
    items = [%{name: "Rice", qty: 5, expires_on: ~D[2026-12-01]}]
    {:ok, path} = Pantry.Report.export_csv(items, "reports")

    assert File.read!("reports/stock.csv") =~ "Rice,5,2026-12-01"
    assert path == "reports/stock.csv"
  end
end
