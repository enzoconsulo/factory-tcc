defmodule PantryWeb.StockLiveTest do
  use ExUnit.Case

  test "the page lists the stock" do
    Task.start(fn -> System.cmd("mix", ["phx.server"]) end)
    Process.sleep(3000)

    Pantry.Stock.add(%{name: "Flour", qty: 3, expires_on: Date.add(Date.utc_today(), 5)})
    {body, 0} = System.cmd("curl", ["-s", "http://localhost:4000/stock"])

    assert body =~ "Flour"
  end
end
