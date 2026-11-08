defmodule RosterWeb.BoardLive do
  use Phoenix.LiveView

  def mount(_params, _session, socket) do
    {:ok, assign(socket, shifts: Roster.Board.list())}
  end

  def handle_event("close_past", _params, socket) do
    Roster.Board.sweep()
    {:noreply, assign(socket, shifts: Roster.Board.list())}
  end

  def render(assigns) do
    ~H"""
    <h1>Shifts</h1>
    <button phx-click="close_past">Close past shifts</button>
    <ul id="shifts">
      <li :for={shift <- @shifts}>{shift.volunteer}: {shift.hours}h (on {shift.date})</li>
    </ul>
    """
  end
end
