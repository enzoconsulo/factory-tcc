defmodule Gym.Member do
  @moduledoc "A gym member, as the front desk knows them."

  use Ecto.Schema

  import Ecto.Changeset

  schema "members" do
    field :name, :string
    field :email, :string
    field :phone, :string
    field :visits_count, :integer, default: 0

    timestamps(type: :utc_datetime_usec)
  end

  def changeset(member, attrs) do
    member
    |> cast(attrs, [:name, :email, :phone, :visits_count])
    |> validate_required([:name, :email])
    |> validate_format(:email, ~r/@/)
  end
end
