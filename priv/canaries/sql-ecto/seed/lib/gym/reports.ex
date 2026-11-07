defmodule Gym.Reports do
  @moduledoc "The manager's reports."

  alias Gym.Checkin
  alias Gym.Repo

  @doc "Visits per member, over all time: `%{member_id => visits}`."
  def visits_per_member do
    Checkin
    |> Repo.all()
    |> Enum.group_by(& &1.member_id)
    |> Map.new(fn {member_id, visits} -> {member_id, length(visits)} end)
  end
end
