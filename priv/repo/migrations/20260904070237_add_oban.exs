defmodule Factory.Repo.Migrations.AddOban do
  use Ecto.Migration

  # Oban versions its own migrations; `up/0` applies only the missing delta.
  def up, do: Oban.Migrations.up()

  def down, do: Oban.Migrations.down()
end
