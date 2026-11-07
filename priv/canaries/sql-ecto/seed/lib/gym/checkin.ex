defmodule Gym.Checkin do
  @moduledoc "One visit: the member went through the door at `checked_in_at`."

  use Ecto.Schema

  import Ecto.Changeset

  schema "checkins" do
    belongs_to :member, Gym.Member
    field :checked_in_at, :utc_datetime_usec

    timestamps(type: :utc_datetime_usec)
  end

  def changeset(checkin, attrs) do
    checkin
    |> cast(attrs, [:member_id, :checked_in_at])
    |> validate_required([:member_id, :checked_in_at])
    |> assoc_constraint(:member)
  end
end
