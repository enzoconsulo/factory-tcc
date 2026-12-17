defmodule Clinic.Appointment do
  @moduledoc "One appointment of a patient with a doctor, as the desk's form fills it in."

  use Ecto.Schema

  import Ecto.Changeset

  schema "appointments" do
    belongs_to :patient, Clinic.Patient
    belongs_to :doctor, Clinic.Doctor
    field :starts_at, :utc_datetime_usec
    field :status, :string, default: "booked"
    field :reminders_sent, :integer, default: 0

    timestamps(type: :utc_datetime_usec)
  end

  def changeset(appointment, attrs) do
    appointment
    |> cast(attrs, [:patient_id, :doctor_id, :starts_at, :status, :reminders_sent])
    |> validate_required([:patient_id, :doctor_id, :starts_at])
    |> assoc_constraint(:patient)
    |> assoc_constraint(:doctor)
  end
end
