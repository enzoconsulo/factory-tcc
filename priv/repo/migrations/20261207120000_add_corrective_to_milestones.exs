defmodule Factory.Repo.Migrations.AddCorrectiveToMilestones do
  use Ecto.Migration

  # The row says where it was born: a corrective of a failed milestone (`Phases.fix/3`) or the plan
  # (`Planner`). Only the first closes without a session (R-Z49). Old rows stay `false`: the safe
  # side (the task gets its builder and reviewer).
  def change do
    alter table(:milestones) do
      add :corrective, :boolean, null: false, default: false
    end
  end
end
