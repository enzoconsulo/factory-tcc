defmodule Factory.Planner.ProjectTeamTest do
  @moduledoc """
  A phase plan sees the team the project already has (`<project-team>`), may cite it without
  repeating the `team`, and an interface phase whose screen tasks name no specialist goes back
  to the planner once (R-U53, FAB-707.6).
  """

  use Factory.DataCase, async: true

  alias Factory.Planner
  alias Factory.Projects.Project
  alias Factory.Projects.Specialist
  alias Factory.Provider.Fake
  alias Factory.Tasks.Task

  setup do
    root = Path.join(System.tmp_dir!(), "pteam-#{System.unique_integer([:positive])}")
    File.mkdir_p!(root)
    on_exit(fn -> File.rm_rf(root) end)

    project =
      %Project{}
      |> Project.changeset(%{name: "pteam-#{System.unique_integer([:positive])}", path: root})
      |> Repo.insert!()

    # A delivered project: the plan accepts 1 to 12 tasks.
    %Task{}
    |> Task.changeset(%{project_id: project.id, code: "T-000", title: "done", status: :done})
    |> Repo.insert!()

    %{project: project}
  end

  defp specialist!(project, identifier) do
    %Specialist{}
    |> Specialist.changeset(%{
      project_id: project.id,
      identifier: identifier,
      name: "Specialist #{identifier}",
      prompt: "domain text",
      origin: :catalog,
      base: "interface-mobile@1"
    })
    |> Repo.insert!()
  end

  defp task_json(id, opts) do
    base = %{
      "id" => id,
      "title" => "task #{id}",
      "goal" => "part #{id} exists",
      "context" => "what is not obvious",
      "areas" => Keyword.get(opts, :areas, ["lib/part_#{id}.ex", "test/part_#{id}_test.exs"]),
      "criteria" => [%{"text" => "works", "command" => "mix test test/part_#{id}_test.exs"}],
      "dependencies" => Keyword.get(opts, :deps, []),
      "reads" => []
    }

    case Keyword.get(opts, :specialist) do
      nil -> base
      identifier -> Map.put(base, "specialist", identifier)
    end
  end

  defp screen_task(id, opts \\ []),
    do: task_json(id, [areas: ["web/part_#{id}.html", "test/part_#{id}_test.exs"]] ++ opts)

  defp plan_of(tasks), do: %{"tasks" => tasks}

  defp answers(plans) do
    {:ok, needle} =
      Fake.start(
        script:
          Enum.map(plans, fn plan ->
            Fake.response(blocks: [%{type: :text, text: "```json\n#{Jason.encode!(plan)}\n```"}])
          end)
      )

    needle
  end

  defp feedback(needle, index) do
    [_user, _assistant, %{role: :user, content: content}] =
      needle |> Fake.seen() |> Enum.at(index) |> Map.fetch!(:messages)

    content
  end

  defp prefix_text(needle) do
    [request | _] = Fake.seen(needle)
    Enum.map_join(request.prefix, "\n", & &1.text)
  end

  defp interface_opts(needle), do: [needle: needle, interface: true]

  describe "citing the specialists the project already has" do
    test "a: an active specialist outside the plan's team is accepted and linked", %{
      project: project
    } do
      row = specialist!(project, "x")
      needle = answers([plan_of([task_json(1, specialist: "x")])])

      assert {:ok, %{tasks: [task]}} = Planner.plan("build it", project, needle: needle)
      assert Repo.get!(Task, task.id).specialist_id == row.id
    end

    test "b: an identifier in neither the team nor the active ones is refused", %{
      project: project
    } do
      specialist!(project, "x")
      plan = plan_of([task_json(1, specialist: "ghost")])
      needle = answers([plan, plan])

      assert {:error, {:unknown_specialist, "ghost"}} =
               Planner.plan("build it", project, needle: needle)
    end

    test "a deactivated specialist is not citable", %{project: project} do
      project |> specialist!("x") |> Ecto.Changeset.change(active: false) |> Repo.update!()
      plan = plan_of([task_json(1, specialist: "x")])

      assert {:error, {:unknown_specialist, "x"}} =
               Planner.plan("build it", project, needle: answers([plan, plan]))
    end
  end

  describe "the screen tasks with no specialist" do
    test "c: go back once with the note; the second answer without one is accepted", %{
      project: project
    } do
      plan = plan_of([screen_task(1), screen_task(2)])
      needle = answers([plan, plan])

      assert {:ok, %{tasks: [_, _]}} = Planner.plan("build it", project, interface_opts(needle))

      assert length(Fake.seen(needle)) == 2
      note = feedback(needle, 1)
      assert note =~ "2 task"
      assert note =~ "specialist"
      assert note =~ "<project-team>"
      assert note =~ "<specialist-catalog>"
    end

    test "d: a specialist on one screen task asks nothing more", %{project: project} do
      specialist!(project, "x")
      plan = plan_of([screen_task(1, specialist: "x"), screen_task(2)])
      needle = answers([plan])

      assert {:ok, _} = Planner.plan("build it", project, interface_opts(needle))
      assert [_] = Fake.seen(needle)
    end

    test "e: a phase without interface asks nothing more", %{project: project} do
      needle = answers([plan_of([screen_task(1), screen_task(2)])])

      assert {:ok, _} = Planner.plan("build it", project, needle: needle)
      assert [_] = Fake.seen(needle)
    end

    test "f: a narrow plan with no specialist gets ONE extra answer with both notes", %{
      project: project
    } do
      tasks = for id <- 1..9, do: screen_task(id, deps: if(id > 1, do: [id - 1], else: []))
      needle = answers([plan_of(tasks), plan_of(tasks)])

      assert {:ok, _} = Planner.plan("build it", project, interface_opts(needle))

      assert length(Fake.seen(needle)) == 2
      note = feedback(needle, 1)
      assert note =~ "NARROW"
      assert note =~ "9 task"
      assert note =~ "no specialist"
    end

    test "width_review: false turns the question off too", %{project: project} do
      needle = answers([plan_of([screen_task(1), screen_task(2)])])

      assert {:ok, _} =
               Planner.plan("build it", project, interface_opts(needle) ++ [width_review: false])

      assert [_] = Fake.seen(needle)
    end
  end

  describe "the prompt" do
    test "g: carries <project-team> only when the project has an active specialist", %{
      project: project
    } do
      needle = answers([plan_of([task_json(1, [])])])
      assert {:ok, _} = Planner.plan("build it", project, needle: needle)
      refute prefix_text(needle) =~ "
<project-team>
"

      specialist!(project, "x")
      needle = answers([plan_of([task_json(2, [])])])
      assert {:ok, _} = Planner.plan("build it", project, needle: needle)
      text = prefix_text(needle)
      assert text =~ "
<project-team>
- `x`"
      assert text =~ "Specialist x"
      assert text =~ "interface-mobile@1"
    end
  end
end
