defmodule Factory.Repo.Migrations.DispatchInjectedEntries do
  @moduledoc """
  `dispatches.injected_entries` - Plus FAB-707.12: which catalog entries
  (`Factory.Catalog.Selection`) were injected into that dispatch. Without it there is no way
  to measure approval per entry.
  """

  use Ecto.Migration

  def change do
    alter table(:dispatches) do
      add :injected_entries, {:array, :string}, null: false, default: []
    end
  end
end
