defmodule Factory.Repo.Migrations.DispatchRequestedEntries do
  @moduledoc """
  `dispatches.requested_entries` - Plus FAB-707.18: the catalog entries the AGENT asked for
  through the `catalog(id)` tool, apart from `injected_entries` (the ones the code put in the
  prompt). Without the split there is no way to tell whether the index is being used.
  """

  use Ecto.Migration

  def change do
    alter table(:dispatches) do
      add :requested_entries, {:array, :string}, null: false, default: []
    end
  end
end
