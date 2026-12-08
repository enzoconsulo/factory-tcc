defmodule Factory.Planner.FoundationCiTest do
  @moduledoc """
  FAB-407.28: the first plan of a new project, on a tree without `_management/ci.json`, goes
  back to the planner when no task declares that file in its `areas`.
  """

  use Factory.DataCase, async: true

  alias Factory.Planner
  alias Factory.Projects.Project
  alias Factory.Provider.Fake
  alias Factory.Tasks.Task

  @ci "_management/ci.json"

  setup do
    root = Path.join(System.tmp_dir!(), "foundation-ci-#{System.unique_integer([:positive])}")
    File.mkdir_p!(root)
    on_exit(fn -> File.rm_rf(root) end)

    project =
      %Project{}
      |> Project.changeset(%{name: "fci-#{System.unique_integer([:positive])}", path: root})
      |> Repo.insert!()

    %{project: project, root: root}
  end

  defp task_json(id, areas) do
    %{
      "id" => id,
      "title" => "task #{id}",
      "goal" => "part #{id} exists",
      "context" => "c",
      "areas" => areas ++ ["lib/part_#{id}.js", "test/part_#{id}.test.js"],
      "criteria" => [
        %{"text" => "part #{id} passes", "command" => "node --test test/part_#{id}.test.js"}
      ],
      "dependencies" => if(id == 1, do: [], else: [1]),
      "reads" => []
    }
  end

  defp plan_json(owner_areas),
    do: %{"tasks" => Enum.map(1..8, &task_json(&1, if(&1 == 1, do: owner_areas, else: [])))}

  defp answer(map),
    do: Fake.response(blocks: [%{type: :text, text: "```json\n#{Jason.encode!(map)}\n```"}])

  defp plan(project, maps) do
    {:ok, needle} = Fake.start(script: Enum.map(maps, &answer/1))
    {Planner.plan("Plan it.", project, needle: needle, width_review: false), needle}
  end

  test "a new project's plan with no owner of ci.json is refused, with what to do",
       %{project: project} do
    {result, needle} = plan(project, [plan_json([]), plan_json([])])

    assert {:error, {:foundation_without_ci, [1]}} = result
    assert Planner.refusal?(elem(result, 1))

    [_first, second] = Fake.seen(needle)
    retry = second.messages |> List.last() |> Map.fetch!(:content)
    assert retry =~ @ci
    assert retry =~ "`tests`"
  end

  test "the foundation owning ci.json is accepted", %{project: project} do
    assert {{:ok, _}, _} = plan(project, [plan_json([@ci])])
  end

  test "a tree that already has ci.json accepts a plan with no owner",
       %{project: project, root: root} do
    File.mkdir_p!(Path.join(root, "_management"))
    File.write!(Path.join(root, @ci), "{}")

    assert {{:ok, _}, _} = plan(project, [plan_json([])])
  end

  test "replanning is not checked", %{project: project} do
    stuck =
      Repo.insert!(
        Task.changeset(%Task{}, %{
          project_id: project.id,
          code: "T-020",
          title: "too big",
          status: :blocked,
          attempts: 3
        })
      )

    {:ok, needle} = Fake.start(script: [answer(%{"tasks" => Enum.map(1..2, &task_json(&1, []))})])
    assert {:ok, _} = Planner.replan(stuck, "stuck", needle: needle, width_review: false)
  end

  test "a project with a done task is not a new project", %{project: project} do
    Repo.insert!(
      Task.changeset(%Task{}, %{
        project_id: project.id,
        code: "T-001",
        title: "delivered",
        status: :done
      })
    )

    plan = %{"tasks" => Enum.map(1..2, &task_json(&1, []))}
    assert {{:ok, _}, _} = plan(project, [plan])
  end
end
