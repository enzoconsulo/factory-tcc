defmodule Clinic.Repo.Migrations.CreateAppointments do
  use Ecto.Migration

  def change do
    create table(:appointments) do
      add :patient_id, references(:patients, on_delete: :delete_all), null: false
      add :doctor_id, references(:doctors, on_delete: :restrict), null: false
      add :starts_at, :utc_datetime_usec, null: false
      add :status, :string, null: false, default: "booked"
      add :reminders_sent, :integer, null: false, default: 0

      timestamps(type: :utc_datetime_usec)
    end

    create index(:appointments, [:patient_id])
    create index(:appointments, [:doctor_id, :starts_at])
  end
end
