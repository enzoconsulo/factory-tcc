defmodule Pantry.Application do
  @moduledoc false

  use Application

  def start(_type, _args) do
    children = [
      Pantry.Stock,
      PantryWeb.Endpoint
    ]

    Supervisor.start_link(children, strategy: :one_for_one, name: Pantry.Supervisor)
  end
end
