defmodule Factory.Repo.Migrations.PlannerTextColumns do
  use Ecto.Migration

  # The planner writes these columns from model text. As `varchar(255)` a long title or command
  # raised `Postgrex.Error` (22001) inside the plan's transaction, after the model was paid
  # (FAB-407.11). `text` has no limit; the unique indexes over them keep working.
  @columns [
    tasks: [:title],
    criteria: [:command],
    task_areas: [:path],
    milestones: [:title],
    phases: [:title],
    specialists: [:name, :identifier]
  ]

  def up, do: change_types(:text)

  def down, do: change_types(:string)

  defp change_types(type) do
    for {table, columns} <- @columns, column <- columns do
      execute("ALTER TABLE #{table} ALTER COLUMN #{column} TYPE #{sql(type)}")
    end

    :ok
  end

  defp sql(:text), do: "text"
  defp sql(:string), do: "varchar(255)"
end
