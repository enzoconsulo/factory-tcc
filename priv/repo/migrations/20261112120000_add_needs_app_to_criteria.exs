defmodule Factory.Repo.Migrations.AddNeedsAppToCriteria do
  use Ecto.Migration

  # A criterion that only proves itself with the app up (a corrective of the simulated users, of
  # a quality gate or of a milestone command): the verifier starts the `serve` stage for it
  # (FAB-705.3).
  def change do
    alter table(:criteria) do
      add :needs_app, :boolean, null: false, default: false
    end
  end
end
