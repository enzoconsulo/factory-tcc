defmodule Factory.Profile.Gap do
  @moduledoc """
  When a label in the PROFILE's stack (`Factory.Profile.derive/1`, by code, no model) has no
  ACTIVE catalog entry, the gap becomes one `blocked` task in the project itself - never a
  warning lost in a log (FAB-707.14).

  `Factory.Catalog.Selection.for_project/2` already warns about the same situation, but over
  the stack STORED on the project; this module reads the profile (disk) and writes. A retired
  entry never covers a label.

  ## Idempotent by title, in ANY status

  The key is the task title (`"Catalog gap: <label>"`) per project, whatever its status -
  including `cancelled`/`done`. Reopening is a human decision; the code never recreates a task
  that once had this title. The task is born `blocked`, never `backlog`: a `backlog` task with
  no dependency is promoted by the engine, and nobody can execute this one until someone writes
  the catalog entry.
  """

  import Ecto.Query, only: [from: 2]

  alias Factory.Catalog
  alias Factory.Profile
  alias Factory.Projects.Project
  alias Factory.Repo
  alias Factory.Tasks.Task

  @doc """
  For each label in the profile's stack with no ACTIVE catalog entry, ensures a `blocked` task.
  `opts` is passed to `Factory.Catalog`, so tests can point at a catalog in `tmp`.
  """
  @spec register(Project.t(), keyword()) :: :ok
  def register(%Project{} = project, opts \\ []) do
    covered = covered_labels(opts)

    stack = project.path |> Profile.derive() |> Map.fetch!(:stack)

    stack
    |> Enum.reject(&covered?(&1, stack, covered))
    |> Enum.each(&ensure(project, &1))

    :ok
  end

  # A base language label (python, node, ...) is a generic marker of the stack: it counts as
  # covered when another label of the same stack already selects an entry (FAB-707.19).
  # A lone base label still has no entry, so it stays a gap.
  @base_labels ~w(python node typescript elixir)

  defp covered?(label, stack, covered) do
    label in covered or
      (label in @base_labels and Enum.any?(stack, &(&1 != label and &1 in covered)))
  end

  defp covered_labels(opts) do
    opts
    |> Catalog.list()
    |> Enum.reject(&Catalog.retired?/1)
    |> Enum.flat_map(&Catalog.labels/1)
    |> Enum.uniq()
  end

  # The title check lives INSIDE the transaction, so two calls in sequence never leave two
  # tasks with the same title.
  defp ensure(project, label) do
    title = "Catalog gap: #{label}"

    Repo.transaction(fn ->
      case Repo.get_by(Task, project_id: project.id, title: title) do
        nil -> insert!(project, label, title)
        existing -> existing
      end
    end)
  end

  defp insert!(project, label, title) do
    %Task{}
    |> Task.changeset(%{
      project_id: project.id,
      code: next_code(project),
      title: title,
      goal: "write the catalog entry for the label \"#{label}\"",
      context: "catalog gap: #{label}",
      status: :blocked,
      priority: :medium
    })
    |> Repo.insert!()
  end

  # Same rule as `Factory.Planner`'s private numbering, kept here on purpose: the planner is
  # not part of this change.
  defp next_code(project) do
    number =
      Task
      |> from(where: [project_id: ^project.id], select: [:code])
      |> Repo.all()
      |> Enum.map(&number_of/1)
      |> Enum.max(fn -> 0 end)
      |> Kernel.+(1)

    "T-" <> String.pad_leading(Integer.to_string(number), 3, "0")
  end

  defp number_of(%{code: code}) do
    case Regex.run(~r/^T-(\d+)/i, code) do
      [_, number] -> String.to_integer(number)
      _other -> 0
    end
  end
end
