defmodule Factory.Repo.Migrations.CreateLessons do
  @moduledoc """
  `lessons` (Plus FAB-707.8): each finding of a rejection (verifier or reviewer) on a task
  with a specialist becomes a `proposed` row. `state` is an `Ecto.Enum` in the changeset,
  like `specialists.origin` - no database CHECK, same doctrine.

  No unique index: the SAME `text` may repeat per `identifier` on purpose - the count of
  repetitions (`Factory.Team.Lessons`) decides the promotion, and a unique index would stop
  it from ever being born again.
  """

  use Ecto.Migration

  def change do
    create table(:lessons) do
      add :project_id, references(:projects, on_delete: :delete_all), null: false
      add :task_id, references(:tasks, on_delete: :delete_all), null: false
      add :identifier, :string, null: false
      add :text, :text, null: false
      add :state, :string, null: false, default: "proposed"

      timestamps(type: :utc_datetime_usec)
    end

    create index(:lessons, [:project_id, :identifier, :state])
    create index(:lessons, [:task_id])
  end
end
