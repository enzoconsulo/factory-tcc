defmodule Factory.Repo.Migrations.CreateConception do
  @moduledoc """
  FAB-407.4: the conception flow. `projects.conception_state` is the human gate (null = the
  project never went through conception; `awaiting_approval` blocks planning) and
  `conception_steps` is one row per step per project, with status and cost, which is what lets a
  rerun resume after the last concluded step.
  """

  use Ecto.Migration

  def change do
    alter table(:projects) do
      add :conception_state, :string
    end

    create table(:conception_steps) do
      add :project_id, references(:projects, on_delete: :delete_all), null: false
      add :key, :string, null: false
      add :name, :string, null: false
      add :status, :string, null: false, default: "pending"
      add :model, :string
      add :effort, :string
      add :output_path, :string
      add :input_tokens, :integer, null: false, default: 0
      add :cache_write_tokens, :integer, null: false, default: 0
      add :cache_read_tokens, :integer, null: false, default: 0
      add :output_tokens, :integer, null: false, default: 0
      add :cost_usd, :decimal, null: false, default: 0
      add :error, :text
      add :finished_at, :utc_datetime_usec

      timestamps(type: :utc_datetime_usec)
    end

    create unique_index(:conception_steps, [:project_id, :key])
  end
end
