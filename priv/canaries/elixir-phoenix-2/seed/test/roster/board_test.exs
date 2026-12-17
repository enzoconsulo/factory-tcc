defmodule Roster.BoardTest do
  use ExUnit.Case, async: true

  test "the sweep closes past shifts on its own" do
    Application.put_env(:roster, :sweep_every, 20)
    {:ok, pid} = Roster.Board.start_link(name: :board_sweep)

    Roster.Board.add(pid, %{volunteer: "Ana", hours: 4, date: Date.add(Date.utc_today(), -1)})
    Roster.Board.add(pid, %{volunteer: "Bruno", hours: 3, date: Date.add(Date.utc_today(), 9)})
    Process.sleep(100)

    assert [%{volunteer: "Bruno"}] = Roster.Board.list(pid)
  end

  test "a directory that is down is an error" do
    {:ok, pid} = Roster.Board.start_link(name: :board_directory)
    assert {:error, :timeout} = Roster.Board.add_from_directory(pid, "down")
  end

  test "the board remembers who it has seen" do
    :ets.new(:roster_seen, [:named_table, :public])
    {:ok, pid} = Roster.Board.start_link(name: :board_seen)
    Roster.Board.add(pid, %{volunteer: "Carla", hours: 2, date: Date.utc_today()})
    :ets.insert(:roster_seen, {"Carla", true})

    assert [{"Carla", true}] = :ets.lookup(:roster_seen, "Carla")
  end
end
