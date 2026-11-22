defmodule Factory.Planner.AxisTest do
  @moduledoc """
  The plan review also looks at who writes each file (FAB-407.13): a file three or more tasks
  write, and a file two or more tasks read that has no single owner, send the plan back ONCE,
  from four tasks up and in plans of any kind (new, maintenance, replanning). The plan is
  never lost for it.
  """

  use Factory.DataCase, async: true

  import Ecto.Query, only: [from: 2]

  alias Factory.Planner
  alias Factory.Projects.Project
  alias Factory.Provider.Fake
  alias Factory.Tasks.Area
  alias Factory.Tasks.Task

  @real_plans "test/support/fixtures/real_plans_m3.json"

  setup do
    root = Path.join(System.tmp_dir!(), "axis-#{System.unique_integer([:positive])}")
    File.mkdir_p!(root)
    on_exit(fn -> File.rm_rf(root) end)

    project =
      %Project{}
      |> Project.changeset(%{name: "axis-#{System.unique_integer([:positive])}", path: root})
      |> Repo.insert!()

    %{project: project, root: root}
  end

  # A project with delivered work plans 1 to 12 tasks: the maintenance plan.
  defp delivered(project) do
    insert_task(project, "T-001", :done, ["lib/delivered.ex"])
    project
  end

  defp insert_task(project, code, status, areas) do
    task =
      %Task{}
      |> Task.changeset(%{project_id: project.id, code: code, title: code, status: status})
      |> Repo.insert!()

    for path <- areas do
      %Area{} |> Area.changeset(%{task_id: task.id, path: path}) |> Repo.insert!()
    end

    task
  end

  defp task_json(id, opts \\ []) do
    %{
      "id" => id,
      "title" => "task #{id}",
      "goal" => "part #{id} exists",
      "context" => "what is not obvious",
      "areas" =>
        Keyword.get(opts, :areas, []) ++ ["lib/part_#{id}.ex", "test/part_#{id}_test.exs"],
      "criteria" => [%{"text" => "works", "command" => "mix test test/part_#{id}_test.exs"}],
      "dependencies" => Keyword.get(opts, :deps, []),
      "reads" => Keyword.get(opts, :reads, [])
    }
  end

  # 5 tasks; `app/main.py` is written by the first three, one after the other.
  defp axis_plan do
    %{
      "tasks" => [
        task_json(1, areas: ["app/main.py"]),
        task_json(2, areas: ["app/main.py"], deps: [1]),
        task_json(3, areas: ["app/main.py"], deps: [2]),
        task_json(4),
        task_json(5)
      ]
    }
  end

  defp clean_plan, do: %{"tasks" => for(id <- 1..5, do: task_json(id))}

  # 5 tasks; 4 and 5 read `src/types.ts`, which the tasks in `owners` write (in a chain).
  defp contract_plan(owners) do
    tasks =
      for id <- 1..5 do
        cond do
          id in owners ->
            earlier = Enum.filter(owners, &(&1 < id))
            task_json(id, areas: ["src/types.ts"], deps: Enum.take(earlier, -1))

          id in [4, 5] ->
            task_json(id, reads: ["src/types.ts"])

          true ->
            task_json(id)
        end
      end

    %{"tasks" => tasks}
  end

  defp answers(plans) do
    {:ok, needle} =
      Fake.start(
        script:
          Enum.map(plans, fn plan ->
            text = "```json\n#{Jason.encode!(plan)}\n```"
            Fake.response(blocks: [%{type: :text, text: text}])
          end)
      )

    needle
  end

  defp feedback(needle) do
    assert [_, second] = Fake.seen(needle)
    assert [_user, _assistant, %{role: :user, content: feedback}] = second.messages
    feedback
  end

  defp count_tasks(project) do
    Repo.aggregate(from(t in Task, where: t.project_id == ^project.id), :count)
  end

  describe "a file three or more tasks write" do
    test "sends a plan of 5 back once, naming the file and the three tasks", %{project: project} do
      needle = answers([axis_plan(), clean_plan()])

      assert {:ok, %{tasks: tasks}} =
               Planner.plan("add it", delivered(project), needle: needle)

      assert length(tasks) == 5
      refute Enum.any?(tasks, fn task -> Enum.any?(task.areas, &(&1.path == "app/main.py")) end)

      feedback = feedback(needle)
      assert feedback =~ "`app/main.py`"
      assert feedback =~ "tasks 1, 2, 3"
      assert feedback =~ "one file per feature"
      refute feedback =~ "NARROW"
    end

    test "the same plan returned again is written, not refused", %{project: project} do
      needle = answers([axis_plan(), axis_plan()])

      assert {:ok, %{tasks: tasks, width_left: left}} =
               Planner.plan("add it", delivered(project), needle: needle)

      assert length(tasks) == 5
      assert left > 0
      assert count_tasks(project) == 6
      assert length(Fake.seen(needle)) == 2
    end

    test "a plan of 3 tasks is below the floor and costs one call", %{project: project} do
      plan = %{"tasks" => Enum.take(axis_plan()["tasks"], 3)}
      needle = answers([plan])

      assert {:ok, %{tasks: [_, _, _]}} =
               Planner.plan("add it", delivered(project), needle: needle)

      assert [_] = Fake.seen(needle)
    end
  end

  describe "a file two or more tasks read" do
    test "with no owner goes back, naming it", %{project: project} do
      needle = answers([contract_plan([]), contract_plan([2])])

      assert {:ok, %{tasks: tasks}} =
               Planner.plan("add it", delivered(project), needle: needle)

      assert length(tasks) == 5
      feedback = feedback(needle)
      assert feedback =~ "`src/types.ts`"
      assert feedback =~ "tasks 4, 5"
      assert feedback =~ "no task"
    end

    test "with two owners goes back, naming them", %{project: project} do
      needle = answers([contract_plan([2, 3]), contract_plan([2])])

      assert {:ok, %{tasks: tasks}} =
               Planner.plan("add it", delivered(project), needle: needle)

      assert length(tasks) == 5
      feedback = feedback(needle)
      assert feedback =~ "`src/types.ts`"
      assert feedback =~ "tasks 2, 3"
    end

    test "with one owner before the readers passes in one call", %{project: project} do
      needle = answers([contract_plan([2])])

      assert {:ok, %{tasks: tasks, width_left: 0}} =
               Planner.plan("add it", delivered(project), needle: needle)

      assert length(tasks) == 5
      assert [_] = Fake.seen(needle)
    end

    test "with no owner but already in the tree passes in one call",
         %{project: project, root: root} do
      File.mkdir_p!(Path.join(root, "src"))
      File.write!(Path.join(root, "src/types.ts"), "export type Id = string\n")
      needle = answers([contract_plan([])])

      assert {:ok, %{tasks: tasks}} =
               Planner.plan("add it", delivered(project), needle: needle)

      assert length(tasks) == 5
      assert [_] = Fake.seen(needle)
    end
  end

  describe "replanning" do
    defp substitutes do
      %{
        "tasks" => [
          task_json(1, areas: ["app/main.py"]),
          task_json(2, areas: ["app/main.py"], deps: [1])
        ]
      }
    end

    defp blocked(project) do
      %Task{}
      |> Task.changeset(%{
        project_id: project.id,
        code: "T-030",
        title: "too big",
        status: :blocked,
        attempts: 3
      })
      |> Repo.insert!()
    end

    test "two substitutes and a live task on the same file go back, naming the three",
         %{project: project} do
      original = blocked(project)
      insert_task(project, "T-031", :backlog, ["app/main.py"])
      insert_task(project, "T-032", :ready, ["lib/other.ex"])
      needle = answers([substitutes(), substitutes()])

      assert {:ok, %{tasks: [_, _]}} = Planner.replan(original, "stuck", needle: needle)

      feedback = feedback(needle)
      assert feedback =~ "`app/main.py`"
      assert feedback =~ "tasks 1, 2, T-031"
    end

    test "tasks that are done or cancelled do not count", %{project: project} do
      original = blocked(project)
      insert_task(project, "T-031", :done, ["app/main.py"])
      insert_task(project, "T-032", :cancelled, ["app/main.py"])
      insert_task(project, "T-033", :ready, ["lib/other.ex"])
      insert_task(project, "T-034", :ready, ["lib/another.ex"])
      needle = answers([substitutes()])

      assert {:ok, %{tasks: [_, _]}} = Planner.replan(original, "stuck", needle: needle)
      assert [_] = Fake.seen(needle)
    end
  end

  describe "the real plans of the M3 measurement (guard against a false positive)" do
    for name <- ~w[m3-p2-src m3-p4-src] do
      test "#{name} passes with no extra answer", %{project: project} do
        plan = real_plan(unquote(name))
        needle = answers([plan])

        assert {:ok, %{tasks: tasks, width_left: 0}} =
                 Planner.plan("build it", project, needle: needle)

        assert length(tasks) == length(plan["tasks"])
        assert [_] = Fake.seen(needle)
      end
    end

    # The fixture carries what the database kept of the plan: areas, reads and dependencies.
    defp real_plan(name) do
      tasks = @real_plans |> File.read!() |> Jason.decode!() |> Map.fetch!(name)

      %{
        "tasks" =>
          Enum.map(tasks, fn task ->
            %{
              "id" => task["id"],
              "title" => "task #{task["id"]}",
              "goal" => "#{task["id"]} exists",
              "context" => "what is not obvious",
              "areas" => task["areas"],
              "criteria" => [%{"text" => "works", "command" => command(task["areas"])}],
              "dependencies" => task["dependencies"],
              "reads" => task["reads"]
            }
          end)
      }
    end

    # The fixture lost the commands: m3-p4-src's T-008 ran its `scripts/screenshots.js`, which
    # writes the screenshots in its areas (FAB-305.9).
    defp command(areas) do
      case Enum.find(areas, &String.starts_with?(&1, "scripts/")) do
        nil -> "mix test"
        script -> "node " <> script
      end
    end
  end

  describe "the log line of the accepted plan" do
    test "carries width, depth, speedup and the number of axis files", %{project: project} do
      needle = answers([axis_plan(), axis_plan()])
      # The test environment logs from `:warning` up: this module alone speaks at `:info` here.
      :ok = :logger.set_module_level(Factory.Planner, :info)
      on_exit(fn -> :logger.unset_module_level(Factory.Planner) end)

      log =
        ExUnit.CaptureLog.capture_log(fn ->
          assert {:ok, _written} = Planner.plan("add it", delivered(project), needle: needle)
        end)

      assert log =~ "depth 3"
      assert log =~ "width 3"
      assert log =~ "speedup 1.67"
      assert log =~ "1 axis file(s)"
    end
  end
end
