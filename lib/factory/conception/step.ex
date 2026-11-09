defmodule Factory.Conception.Step do
  @moduledoc """
  One row per conception step per project (`conception_steps`): status, the file it wrote,
  the model/effort it ran with and what it cost. A rerun reads these rows to resume after the
  last `done` step instead of paying for it again.

  `status` is `"pending"`, `"done"` or `"failed"`; `"pending"` is also the state of a step that has not run yet; F is
  the one-page summary and style tiles, whose `error` column notes a preview that could not be rendered.
  """

  use Ecto.Schema

  import Ecto.Changeset

  alias Factory.Projects.Project

  @type t :: %__MODULE__{}

  @statuses ~w[pending done failed]

  schema "conception_steps" do
    field :key, :string
    field :name, :string
    field :status, :string, default: "pending"
    field :model, :string
    field :effort, :string
    field :output_path, :string
    field :input_tokens, :integer, default: 0
    field :cache_write_tokens, :integer, default: 0
    field :cache_read_tokens, :integer, default: 0
    field :output_tokens, :integer, default: 0
    field :cost_usd, :decimal, default: Decimal.new(0)
    field :error, :string
    field :finished_at, :utc_datetime_usec

    belongs_to :project, Project

    timestamps(type: :utc_datetime_usec)
  end

  @fields ~w[project_id key name status model effort output_path input_tokens cache_write_tokens
             cache_read_tokens output_tokens cost_usd error finished_at]a

  @doc "Step changeset."
  @spec changeset(t() | Ecto.Changeset.t(), map()) :: Ecto.Changeset.t()
  def changeset(step, attrs) do
    step
    |> cast(attrs, @fields)
    |> validate_required([:project_id, :key, :name, :status])
    |> validate_inclusion(:status, @statuses)
    |> unique_constraint([:project_id, :key])
  end
end
