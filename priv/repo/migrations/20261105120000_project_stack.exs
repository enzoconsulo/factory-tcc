defmodule Factory.Repo.Migrations.ProjectStack do
  @moduledoc """
  `projects.type`, `projects.stack` and `projects.stack_fixed` - Plus FAB-707.11: the project's
  resolved technology stack (see `Factory.Stack`). Existing rows keep `type` null and an
  empty `stack`: they were planned before the stack existed.
  """

  use Ecto.Migration

  def change do
    alter table(:projects) do
      add :type, :string
      add :stack, {:array, :string}, null: false, default: []
      add :stack_fixed, :boolean, null: false, default: false
    end
  end
end
