defmodule Pantry.Supplier do
  @moduledoc "The supplier service. Stubbed: the real one is an HTTP call."

  def fetch("down"), do: {:error, :timeout}

  def fetch(id) do
    {:ok, %{name: "Rice #{id}", qty: 10, expires_on: Date.add(Date.utc_today(), 30)}}
  end

  def notify(_item), do: {:error, :not_configured}
end
