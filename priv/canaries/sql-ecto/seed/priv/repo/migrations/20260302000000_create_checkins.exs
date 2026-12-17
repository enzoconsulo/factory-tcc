defmodule Gym.Repo.Migrations.CreateCheckins do
  use Ecto.Migration

  def change do
    create table(:checkins) do
      add :member_id, references(:members, on_delete: :delete_all), null: false
      add :checked_in_at, :utc_datetime_usec, null: false

      timestamps(type: :utc_datetime_usec)
    end

    create index(:checkins, [:member_id])
    create index(:checkins, [:checked_in_at])
  end
end
