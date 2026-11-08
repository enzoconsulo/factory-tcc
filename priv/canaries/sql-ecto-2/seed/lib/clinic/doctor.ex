defmodule Clinic.Doctor do
  @moduledoc "A doctor who sees patients at the clinic."

  use Ecto.Schema

  import Ecto.Changeset

  schema "doctors" do
    field :name, :string
    field :specialty, :string

    timestamps(type: :utc_datetime_usec)
  end

  def changeset(doctor, attrs) do
    doctor
    |> cast(attrs, [:name, :specialty])
    |> validate_required([:name])
  end
end
