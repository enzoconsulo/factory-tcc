defmodule Factory.Repo.Migrations.AddConceptionTile do
  @moduledoc """
  FAB-407.4 part 2: the visual direction the human chose at the approval gate (the number of
  the style tile). Null until approval.
  """

  use Ecto.Migration

  def change do
    alter table(:projects) do
      add :conception_tile, :integer
    end
  end
end
