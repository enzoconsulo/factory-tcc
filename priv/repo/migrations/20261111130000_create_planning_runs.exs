defmodule Factory.Repo.Migrations.CreatePlanningRuns do
  use Ecto.Migration

  # What a REFUSED plan cost (FAB-407.12). A plan that is written records its cost as a `plan`
  # cycle on its first task; one that is refused has no task to hang it on, so the paid
  # responses are kept here, per project, and `Autopilot.History.planning_spent/1` adds them.
  def change do
    create table(:planning_runs) do
      add :project_id, references(:projects, on_delete: :delete_all), null: false
      add :reason, :text, null: false
      add :model, :string
      add :responses, :integer, null: false, default: 0
      add :cost_usd, :decimal, precision: 12, scale: 6, null: false, default: 0

      timestamps(type: :utc_datetime_usec, updated_at: false)
    end

    create index(:planning_runs, [:project_id])
  end
end
