defmodule Factory.Projects.CloneTest do
  use Factory.DataCase, async: false

  import Ecto.Query, only: [from: 2]

  alias Factory.Projects.Clone
  alias Factory.Projects.Milestone
  alias Factory.Projects.Phase
  alias Factory.Projects.Project
  alias Factory.Projects.Specialist
  alias Factory.Tasks.Area
  alias Factory.Tasks.Criterion
  alias Factory.Tasks.Cycle
  alias Factory.Tasks.Dependency
  alias Factory.Tasks.Task

  setup do
    base = Path.join(System.tmp_dir!(), "clone-#{System.unique_integer([:positive])}")
    root = Path.join(base, "src")
    File.mkdir_p!(Path.join(root, ".git"))
    File.write!(Path.join(root, ".git/HEAD"), "ref: refs/heads/main")
    File.write!(Path.join(root, "a.txt"), "hello")
    on_exit(fn -> File.rm_rf(base) end)

    project =
      %Project{}
      |> Project.changeset(%{
        name: "src-#{System.unique_integer([:positive])}",
        path: root,
        domain: "software",
        type: "cli",
        stack: ["elixir"],
        stack_fixed: true
      })
      |> Repo.insert!()

    spec =
      %Specialist{}
      |> Specialist.changeset(%{
        project_id: project.id,
        identifier: "back",
        name: "Back",
        prompt: "p",
        origin: :catalog,
        base: "elixir@1"
      })
      |> Repo.insert!()

    phase =
      %Phase{}
      |> Phase.changeset(%{project_id: project.id, version: "v1", title: "One", position: 1})
      |> Repo.insert!()

    %Milestone{}
    |> Milestone.changeset(%{
      phase_id: phase.id,
      title: "m",
      task_code: "T-002",
      position: 1,
      corrective: true
    })
    |> Repo.insert!()

    t1 = task!(project, "T-001", %{status: :done, attempts: 2, specialist_id: spec.id})
    t2 = task!(project, "T-002", %{status: :backlog})

    %Area{} |> Area.changeset(%{task_id: t2.id, path: "lib/x.ex"}) |> Repo.insert!()

    %Criterion{}
    |> Criterion.changeset(%{task_id: t2.id, text: "runs", command: "mix test", level: :executed})
    |> Repo.insert!()

    %Dependency{}
    |> Dependency.changeset(%{task_id: t2.id, depends_on_id: t1.id})
    |> Repo.insert!()

    %{project: project, base: base, t1: t1}
  end

  defp task!(project, code, attrs) do
    %Task{}
    |> Task.changeset(Map.merge(%{project_id: project.id, code: code, title: code}, attrs))
    |> Repo.insert!()
  end

  defp name, do: "copy-#{System.unique_integer([:positive])}"

  test "copies folder (with .git), project, specialists, phases, tasks and children", %{
    project: project,
    base: base
  } do
    new_path = Path.join(base, "copy")

    assert {:ok, copy} = Clone.clone_plan(project, name(), new_path)

    assert File.read!(Path.join(new_path, ".git/HEAD")) == "ref: refs/heads/main"
    assert File.read!(Path.join(new_path, "a.txt")) == "hello"

    assert {copy.domain, copy.type, copy.stack, copy.stack_fixed} ==
             {"software", "cli", ["elixir"], true}

    assert copy.path == new_path
    assert copy.id != project.id

    assert [%{identifier: "back", origin: :catalog, base: "elixir@1"} = spec] =
             Repo.all(from s in Specialist, where: s.project_id == ^copy.id)

    assert [%{version: "v1"} = phase] = Repo.all(from p in Phase, where: p.project_id == ^copy.id)

    assert [%{title: "m", task_code: "T-002", corrective: true}] =
             Repo.all(from m in Milestone, where: m.phase_id == ^phase.id)

    tasks = Repo.all(from t in Task, where: t.project_id == ^copy.id, order_by: t.code)

    assert [
             %{code: "T-001", status: :done, attempts: 2} = n1,
             %{code: "T-002", status: :backlog} = n2
           ] = tasks

    assert n1.specialist_id == spec.id

    assert [%{path: "lib/x.ex"}] = Repo.all(from a in Area, where: a.task_id == ^n2.id)

    assert [%{command: "mix test", level: :executed}] =
             Repo.all(from c in Criterion, where: c.task_id == ^n2.id)

    assert [%{depends_on_id: dep}] = Repo.all(from d in Dependency, where: d.task_id == ^n2.id)
    assert dep == n1.id
  end

  test "the original is untouched", %{project: project, base: base, t1: t1} do
    {:ok, _} = Clone.clone_plan(project, name(), Path.join(base, "copy"))

    assert Repo.aggregate(from(t in Task, where: t.project_id == ^project.id), :count) == 2
    assert Repo.get!(Task, t1.id).attempts == 2
  end

  test "refuses a source that already has cycles, leaving nothing behind", %{
    project: project,
    base: base,
    t1: t1
  } do
    %Cycle{} |> Cycle.changeset(%{task_id: t1.id, number: 1, role: "builder"}) |> Repo.insert!()
    new_path = Path.join(base, "copy")

    assert {:error, :source_has_cycles} = Clone.clone_plan(project, name(), new_path)
    refute File.exists?(new_path)
    assert Repo.aggregate(Project, :count) == 1
  end

  test "the planner's cost cycle (role plan) does not block the clone", %{
    project: project,
    base: base,
    t1: t1
  } do
    %Cycle{} |> Cycle.changeset(%{task_id: t1.id, number: 1, role: "plan"}) |> Repo.insert!()

    assert {:ok, _clone} = Clone.clone_plan(project, name(), Path.join(base, "copy"))
  end

  test "a failure rolls back the rows and leaves no folder", %{project: project, base: base} do
    taken = %Project{} |> Project.changeset(%{name: "taken", path: "/x"}) |> Repo.insert!()
    new_path = Path.join(base, "copy")

    assert {:error, {:invalid, _}} = Clone.clone_plan(project, taken.name, new_path)
    refute File.exists?(new_path)
  end

  test "refuses an existing destination", %{project: project, base: base} do
    assert {:error, :path_exists} = Clone.clone_plan(project, name(), base)
  end

  test "copies the stored project, not a stale struct (FAB-707.17)", %{
    project: project,
    base: base
  } do
    stale = %{project | stack: [], type: nil, stack_fixed: false}

    assert {:ok, copy} = Clone.clone_plan(stale, name(), Path.join(base, "fresh"))
    assert {copy.type, copy.stack, copy.stack_fixed} == {"cli", ["elixir"], true}
  end
end
