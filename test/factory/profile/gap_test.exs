defmodule Factory.Profile.GapTest do
  @moduledoc """
  A profile label with no active catalog entry becomes one `blocked` task, idempotent by title.
  """

  use Factory.DataCase, async: true

  import Ecto.Query, only: [from: 2]

  alias Factory.Profile.Gap
  alias Factory.Projects.Project
  alias Factory.Tasks.Task

  setup do
    base = Path.join(System.tmp_dir!(), "gap-#{System.unique_integer([:positive])}")
    root = Path.join(base, "project")
    catalog = Path.join(base, "catalog")
    File.mkdir_p!(root)
    File.mkdir_p!(catalog)
    File.write!(Path.join(root, "mix.exs"), "defp deps, do: []")
    on_exit(fn -> File.rm_rf(base) end)

    project =
      %Project{}
      |> Project.changeset(%{name: "gap-#{System.unique_integer([:positive])}", path: root})
      |> Repo.insert!()

    %{project: project, opts: [directory: catalog], catalog: catalog}
  end

  defp entry(catalog, id, labels, extra \\ "") do
    File.write!(
      Path.join(catalog, "#{id}.md"),
      "---\nid: #{id}\nlabels: #{labels}\n#{extra}\n---\n\nbody\n"
    )
  end

  defp gaps(project) do
    Repo.all(from t in Task, where: t.project_id == ^project.id, order_by: t.code)
  end

  test "an uncovered label becomes a blocked task", %{project: project, opts: opts} do
    assert :ok = Gap.register(project, opts)

    assert [%Task{} = task] = gaps(project)
    assert task.title == "Catalog gap: elixir"
    assert task.status == :blocked
    assert task.code == "T-001"
  end

  test "a covered label creates nothing", %{project: project, opts: opts, catalog: catalog} do
    entry(catalog, "elixir-entry", "elixir")
    assert :ok = Gap.register(project, opts)
    assert gaps(project) == []
  end

  test "a base language label is covered by another label of its stack",
       %{project: project, opts: opts, catalog: catalog} do
    File.rm!(Path.join(project.path, "mix.exs"))
    File.write!(Path.join(project.path, "pyproject.toml"), "dependencies = [\"fastapi\"]")
    entry(catalog, "python-fastapi", "fastapi")

    assert :ok = Gap.register(project, opts)
    assert gaps(project) == []
  end

  test "a lone base label with no entry in the stack is still a gap",
       %{project: project, opts: opts} do
    File.rm!(Path.join(project.path, "mix.exs"))
    File.write!(Path.join(project.path, "pyproject.toml"), "[project]\nname = \"x\"")

    Gap.register(project, opts)
    assert [%Task{title: "Catalog gap: python"}] = gaps(project)
  end

  test "a retired entry does not cover the label", %{
    project: project,
    opts: opts,
    catalog: catalog
  } do
    entry(catalog, "elixir-entry", "elixir", "retired: yes")
    Gap.register(project, opts)
    assert [%Task{title: "Catalog gap: elixir"}] = gaps(project)
  end

  test "is idempotent, even when the task was cancelled", %{project: project, opts: opts} do
    Gap.register(project, opts)
    Gap.register(project, opts)
    assert [task] = gaps(project)

    task |> Task.changeset(%{status: :cancelled}) |> Repo.update!()
    Gap.register(project, opts)
    assert [%Task{status: :cancelled}] = gaps(project)
  end

  test "the new code continues the project's sequence", %{project: project, opts: opts} do
    %Task{}
    |> Task.changeset(%{project_id: project.id, code: "T-007", title: "existing"})
    |> Repo.insert!()

    Gap.register(project, opts)
    assert Enum.map(gaps(project), & &1.code) == ["T-007", "T-008"]
  end
end
