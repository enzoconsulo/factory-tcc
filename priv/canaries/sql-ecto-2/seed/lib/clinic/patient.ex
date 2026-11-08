defmodule Clinic.Patient do
  @moduledoc "A patient, as the reception desk knows them."

  use Ecto.Schema

  import Ecto.Changeset

  schema "patients" do
    field :name, :string
    field :phone, :string

    timestamps(type: :utc_datetime_usec)
  end

  def changeset(patient, attrs) do
    patient
    |> cast(attrs, [:name, :phone])
    |> validate_required([:name])
  end
end
