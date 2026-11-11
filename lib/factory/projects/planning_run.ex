defmodule Factory.Projects.PlanningRun do
  @moduledoc """
  A planner run that produced no plan: the reason it was refused and what its paid responses
  cost (FAB-407.12). A written plan keeps its cost as a `plan` cycle on its first task; a
  refused one has no task, so the cost is kept here, at the project level, and
  `Factory.Autopilot.History.planning_spent/1` sums it with the cycles.
  """

  use Ecto.Schema

  import Ecto.Changeset

  alias Factory.Projects.Project

  @type t :: %__MODULE__{}

  schema "planning_runs" do
    field :reason, :string
    field :model, :string
    field :responses, :integer, default: 0
    field :cost_usd, :decimal, default: Decimal.new(0)

    belongs_to :project, Project

    timestamps(type: :utc_datetime_usec, updated_at: false)
  end

  @spec changeset(t() | Ecto.Changeset.t(), map()) :: Ecto.Changeset.t()
  def changeset(run, attrs) do
    run
    |> cast(attrs, [:project_id, :reason, :model, :responses, :cost_usd])
    |> validate_required([:project_id, :reason])
    |> validate_number(:cost_usd, greater_than_or_equal_to: 0)
    |> assoc_constraint(:project)
  end
end
