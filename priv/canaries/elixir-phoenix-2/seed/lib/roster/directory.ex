defmodule Roster.Directory do
  @moduledoc "The volunteer directory service. Stubbed: the real one is an HTTP call."

  def lookup("down"), do: {:error, :timeout}

  def lookup(id) do
    {:ok, %{volunteer: "Volunteer #{id}", hours: 4, date: Date.add(Date.utc_today(), 7)}}
  end

  def confirm(_shift), do: {:error, :not_configured}
end
