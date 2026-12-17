defmodule Factory.Team.Lesson do
  @moduledoc """
  A lesson proposed to a specialist from a gate finding - Plus FAB-707.8.

  `text` is NORMALIZED by whoever builds the changeset (`Factory.Team.Lessons`): one line,
  with no file path or line number - which is what makes the SAME finding comparable across
  different tasks, each with its own `file:line`.

  `state` never goes back from `:promoted`/`:rejected` to `:proposed`: those are the steps of
  the human or automatic decision (`Factory.Team.Lessons.promote/1`,
  `Factory.Team.Lessons.reject/1`), and this module only describes them.
  """

  use Ecto.Schema

  import Ecto.Changeset

  alias Factory.Projects.Project
  alias Factory.Tasks.Task

  @type t :: %__MODULE__{}

  @states [:proposed, :promoted, :rejected]

  @doc "The three states of a lesson."
  @spec states() :: [atom()]
  def states, do: @states

  schema "lessons" do
    field :identifier, :string
    field :text, :string
    field :state, Ecto.Enum, values: @states, default: :proposed

    belongs_to :project, Project
    belongs_to :task, Task

    timestamps(type: :utc_datetime_usec)
  end

  @fields [:project_id, :task_id, :identifier, :text, :state]

  @spec changeset(t() | Ecto.Changeset.t(), map()) :: Ecto.Changeset.t()
  def changeset(lesson, attrs) do
    lesson
    |> cast(attrs, @fields)
    |> validate_required([:project_id, :task_id, :identifier, :text])
    |> assoc_constraint(:project)
    |> assoc_constraint(:task)
  end
end
