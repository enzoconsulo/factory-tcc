defmodule Roster.Application do
  @moduledoc false

  use Application

  def start(_type, _args) do
    children = [
      Roster.Board,
      RosterWeb.Endpoint
    ]

    Supervisor.start_link(children, strategy: :one_for_one, name: Roster.Supervisor)
  end
end
