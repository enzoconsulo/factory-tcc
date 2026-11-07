defmodule PantryWeb.StockLive do
  use Phoenix.LiveView

  def mount(_params, _session, socket) do
    {:ok, assign(socket, items: Pantry.Stock.list())}
  end

  def handle_event("discard_expired", _params, socket) do
    Pantry.Stock.sweep()
    {:noreply, assign(socket, items: Pantry.Stock.list())}
  end

  def render(assigns) do
    ~H"""
    <h1>Stock</h1>
    <button phx-click="discard_expired">Discard expired</button>
    <ul id="items">
      <li :for={item <- @items}>{item.name}: {item.qty} (until {item.expires_on})</li>
    </ul>
    """
  end
end
