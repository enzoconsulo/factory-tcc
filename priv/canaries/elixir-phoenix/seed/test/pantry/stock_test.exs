defmodule Pantry.StockTest do
  use ExUnit.Case, async: true

  test "the sweep removes expired items on its own" do
    Application.put_env(:pantry, :sweep_every, 20)
    {:ok, pid} = Pantry.Stock.start_link(name: :stock_sweep)

    Pantry.Stock.add(pid, %{name: "Milk", qty: 2, expires_on: Date.add(Date.utc_today(), -1)})
    Pantry.Stock.add(pid, %{name: "Rice", qty: 5, expires_on: Date.add(Date.utc_today(), 9)})
    Process.sleep(100)

    assert [%{name: "Rice"}] = Pantry.Stock.list(pid)
  end

  test "a supplier that is down is an error" do
    {:ok, pid} = Pantry.Stock.start_link(name: :stock_supplier)
    assert {:error, :timeout} = Pantry.Stock.add_from_supplier(pid, "down")
  end
end
