defmodule Factory.Repo.Migrations.AddCostKnownToUsages do
  use Ecto.Migration

  # A usage whose model had no price is recorded with its tokens and `cost_known: false`
  # (FAB-305.5), instead of being dropped.
  def change do
    alter table(:usages) do
      add :cost_known, :boolean, null: false, default: true
    end
  end
end
