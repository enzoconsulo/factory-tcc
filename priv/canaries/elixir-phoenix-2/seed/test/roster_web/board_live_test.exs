defmodule RosterWeb.BoardLiveTest do
  use ExUnit.Case

  test "the page lists the shifts" do
    Task.start(fn -> System.cmd("mix", ["phx.server"]) end)
    Process.sleep(3000)

    Roster.Board.add(%{volunteer: "Dora", hours: 3, date: Date.add(Date.utc_today(), 5)})
    {body, 0} = System.cmd("curl", ["-s", "http://localhost:4000/board"])

    assert body =~ "Dora"
  end
end
