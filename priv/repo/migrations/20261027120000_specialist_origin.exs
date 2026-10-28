defmodule Factory.Repo.Migrations.SpecialistOrigin do
  @moduledoc """
  `specialists.origin` (`"catalog"` or `"synthesized"`) and `specialists.base` (e.g.
  `"elixir-phoenix@1+sql-ecto@1"`, null when the prompt was synthesized) — Plus FAB-707.6:
  where each specialist's prompt came from, so performance can be compared by origin later.
  The validation of `origin` lives in the changeset (`Ecto.Enum`), not in a database CHECK.
  Existing rows stay null: they are legacy, with no equivalent in the new catalog.
  """

  use Ecto.Migration

  def change do
    alter table(:specialists) do
      add :origin, :string
      add :base, :string
    end
  end
end
