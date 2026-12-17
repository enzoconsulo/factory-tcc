defmodule Clinic.Repo.Migrations.CreatePatientsAndDoctors do
  use Ecto.Migration

  def change do
    create table(:patients) do
      add :name, :string, null: false
      add :phone, :string

      timestamps(type: :utc_datetime_usec)
    end

    create table(:doctors) do
      add :name, :string, null: false
      add :specialty, :string

      timestamps(type: :utc_datetime_usec)
    end
  end
end
