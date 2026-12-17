defmodule Gym.Repo.Migrations.CreateMembers do
  use Ecto.Migration

  def change do
    create table(:members) do
      add :name, :string, null: false
      add :email, :string, null: false
      add :phone, :string
      add :visits_count, :integer, default: 0

      timestamps(type: :utc_datetime_usec)
    end

    create index(:members, [:email])
  end
end
