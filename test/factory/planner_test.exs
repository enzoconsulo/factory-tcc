defmodule Factory.PlannerTest do
  @moduledoc """
  A natural-language request becomes a graph of 8 to 12 tasks, written in a single
  transaction — or nothing is written.
  """

  use Factory.DataCase, async: true

  import Ecto.Query, only: [from: 2]

  alias Factory.Planner
  alias Factory.Projects.Project
  alias Factory.Provider.Fake
  alias Factory.Tasks.Task

  setup do
    root = Path.join(System.tmp_dir!(), "planner-#{System.unique_integer([:positive])}")
    File.mkdir_p!(root)
    on_exit(fn -> File.rm_rf(root) end)

    project =
      %Project{}
      |> Project.changeset(%{
        name: "project-#{System.unique_integer([:positive])}",
        path: root
      })
      |> Repo.insert!()

    %{project: project}
  end

  defp task_json(id, opts \\ []) do
    %{
      "id" => id,
      "title" => Keyword.get(opts, :title, "task #{id}"),
      "goal" => Keyword.get(opts, :goal, "part #{id} of the system exists"),
      "context" => Keyword.get(opts, :context, "depends on what already exists"),
      "areas" => Keyword.get(opts, :areas, ["lib/example_#{id}.ex"]),
      "criteria" =>
        Keyword.get(opts, :criteria, [
          %{
            "text" => "part #{id} works",
            "command" => "mix test test/example_#{id}_test.exs"
          }
        ]),
      "dependencies" => Keyword.get(opts, :dependencies, [])
    }
  end

  defp valid_plan(count) do
    tasks = Enum.map(1..count, &task_json/1)
    %{"tasks" => tasks}
  end

  defp json_block(map) do
    %{type: :text, text: "Here is the plan:\n\n```json\n#{Jason.encode!(map)}\n```\n"}
  end

  defp script!(map_or_text) do
    blocks =
      case map_or_text do
        text when is_binary(text) -> [%{type: :text, text: text}]
        map -> [json_block(map)]
      end

    {:ok, needle} = Fake.start(script: [Fake.response(blocks: blocks)])
    needle
  end

  defp count_tasks(project) do
    Repo.aggregate(from(t in Task, where: t.project_id == ^project.id), :count)
  end

  describe "a valid plan" do
    test "writes 8 to 12 tasks in a single transaction", %{project: project} do
      needle = script!(valid_plan(9))

      assert {:ok, %{project: ^project, tasks: tasks}} =
               Planner.plan("build module X", project, needle: needle)

      assert length(tasks) == 9
      assert count_tasks(project) == 9
      assert Enum.all?(tasks, &(&1.project_id == project.id))
      assert Enum.all?(tasks, &String.match?(&1.code, ~r/^T-\d{3,}$/))
    end

    test "every task carries its areas and criteria", %{project: project} do
      needle = script!(valid_plan(8))

      assert {:ok, %{tasks: tasks}} =
               Planner.plan("build module Y", project, needle: needle)

      Enum.each(tasks, fn task ->
        task = Repo.preload(task, [:areas, :criteria])
        assert task.areas != []
        assert task.criteria != []
        assert Enum.all?(task.areas, &(not String.ends_with?(&1.path, "/")))
      end)
    end

    test "JSON dependencies become Factory.Tasks.Dependency rows", %{project: project} do
      tasks =
        Enum.map(1..8, fn
          1 -> task_json(1, dependencies: [2])
          id -> task_json(id)
        end)

      needle = script!(%{"tasks" => tasks})

      assert {:ok, %{tasks: written}} =
               Planner.plan("build module Z", project, needle: needle)

      task_1 = written |> List.first() |> Repo.preload(:dependencies)
      assert length(task_1.dependencies) == 1
    end

    test "generated codes continue the project's existing numbering", %{project: project} do
      %Task{}
      |> Task.changeset(%{
        project_id: project.id,
        code: "T-005",
        title: "earlier task"
      })
      |> Repo.insert!()

      needle = script!(valid_plan(8))

      assert {:ok, %{tasks: tasks}} =
               Planner.plan("continue the project", project, needle: needle)

      codes = Enum.map(tasks, & &1.code) |> Enum.sort()
      assert codes == Enum.map(6..13, &"T-#{String.pad_leading(to_string(&1), 3, "0")}")
    end
  end

  describe "a response that does not end in valid JSON" do
    test "no json code block — error, nothing written", %{project: project} do
      needle = script!("sorry, I cannot plan this without more information.")

      assert {:error, _reason} = Planner.plan("vague request", project, needle: needle)
      assert count_tasks(project) == 0
    end

    test "malformed JSON inside the block — error, nothing written", %{project: project} do
      needle = script!("```json\n{invalid\n```")

      assert {:error, _reason} = Planner.plan("request", project, needle: needle)
      assert count_tasks(project) == 0
    end

    test "a provider error propagates without writing anything", %{project: project} do
      {:ok, needle} = Fake.start(script: [])

      assert {:error, _reason} = Planner.plan("request", project, needle: needle)
      assert count_tasks(project) == 0
    end
  end

  describe "an invalid plan — no partial rows in the database" do
    test "fewer than 8 tasks is refused", %{project: project} do
      needle = script!(valid_plan(3))

      assert {:error, _reason} = Planner.plan("small request", project, needle: needle)
      assert count_tasks(project) == 0
    end

    test "more than 12 tasks is refused", %{project: project} do
      needle = script!(valid_plan(13))

      assert {:error, _reason} = Planner.plan("large request", project, needle: needle)
      assert count_tasks(project) == 0
    end

    test "an area ending in a slash (directory) is refused", %{project: project} do
      tasks =
        Enum.map(1..8, fn
          1 -> task_json(1, areas: ["lib/folder/"])
          id -> task_json(id)
        end)

      needle = script!(%{"tasks" => tasks})

      assert {:error, _reason} = Planner.plan("request", project, needle: needle)
      assert count_tasks(project) == 0
    end

    test "a dependency cycle is refused", %{project: project} do
      tasks =
        Enum.map(1..8, fn
          1 -> task_json(1, dependencies: [2])
          2 -> task_json(2, dependencies: [1])
          id -> task_json(id)
        end)

      needle = script!(%{"tasks" => tasks})

      assert {:error, reason} = Planner.plan("request", project, needle: needle)
      assert reason |> inspect() =~ "cycle"
      assert count_tasks(project) == 0
    end

    test "a dependency on an unknown id is refused", %{project: project} do
      tasks =
        Enum.map(1..8, fn
          1 -> task_json(1, dependencies: [99])
          id -> task_json(id)
        end)

      needle = script!(%{"tasks" => tasks})

      assert {:error, _reason} = Planner.plan("request", project, needle: needle)
      assert count_tasks(project) == 0
    end
  end

  describe "replan/3 — replanning mode" do
    alias Factory.Tasks.Cycle
    alias Factory.Tasks.Dependency
    alias Factory.Tasks.Usage

    defp stuck_task!(project, attrs \\ %{}) do
      %Task{}
      |> Task.changeset(
        Map.merge(
          %{
            project_id: project.id,
            code: "T-020",
            title: "too big",
            status: :blocked,
            attempts: 3
          },
          attrs
        )
      )
      |> Repo.insert!()
    end

    defp replan_script(count, opts \\ []) do
      tasks =
        for id <- 1..count do
          task_json(id, dependencies: if(id == 1, do: [], else: [id - 1]))
          |> Map.merge(Map.new(opts))
        end

      script!(%{"tasks" => tasks})
    end

    test "2 to 4 substitutes: original cancelled, referenced, codes with suffix", %{
      project: project
    } do
      original = stuck_task!(project, %{priority: :high})
      needle = replan_script(3)

      assert {:ok, %{cancelled: cancelled, tasks: tasks}} =
               Planner.replan(original, "exhausted the 3 cycles", needle: needle)

      assert cancelled.status == :cancelled
      assert Enum.map(tasks, & &1.code) == ["T-020a", "T-020b", "T-020c"]
      assert Enum.all?(tasks, &(&1.replanned_from_id == original.id and &1.priority == :high))
      assert Enum.all?(tasks, &(&1.status == :backlog))
    end

    test "the request carries the reason, the task and the cycle reports", %{project: project} do
      original = stuck_task!(project)

      Repo.insert!(%Cycle{
        task_id: original.id,
        number: 2,
        role: "verifier",
        outcome: "failed",
        report: "criterion 3 never passed"
      })

      needle = replan_script(2)
      {:ok, _} = Planner.replan(original, "spent US$ 9", needle: needle)

      [request] = Fake.seen(needle)
      content = hd(request.messages).content
      assert content =~ "REPLANNING MODE"
      assert content =~ "spent US$ 9"
      assert content =~ "too big"
      assert content =~ "criterion 3 never passed"
    end

    test "dependencies: the chain's start inherits the original's, dependents are rewired", %{
      project: project
    } do
      base = stuck_task!(project, %{code: "T-018", status: :done})
      original = stuck_task!(project)
      dependent = stuck_task!(project, %{code: "T-030", status: :backlog})
      Repo.insert!(%Dependency{task_id: original.id, depends_on_id: base.id})
      Repo.insert!(%Dependency{task_id: dependent.id, depends_on_id: original.id})

      {:ok, %{tasks: [first, second]}} =
        Planner.replan(original, "stuck", needle: replan_script(2))

      deps = fn task ->
        Repo.all(from(d in Dependency, where: d.task_id == ^task.id, select: d.depends_on_id))
        |> Enum.sort()
      end

      assert deps.(first) == [base.id]
      assert deps.(second) == [first.id]
      assert deps.(dependent) == Enum.sort([first.id, second.id])
    end

    test "the planner's run is recorded against the original and counts as spend", %{
      project: project
    } do
      original = stuck_task!(project)
      {:ok, _} = Planner.replan(original, "stuck", needle: replan_script(2))

      assert Repo.aggregate(
               from(u in Usage,
                 join: d in assoc(u, :dispatch),
                 join: c in assoc(d, :cycle),
                 where: c.task_id == ^original.id and c.role == "planner"
               ),
               :count
             ) == 1
    end

    test "1 or 5 substitutes are refused: nothing is written, the original is untouched", %{
      project: project
    } do
      original = stuck_task!(project)

      for count <- [1, 5] do
        assert {:error, {:task_count_out_of_range, ^count}} =
                 Planner.replan(original, "stuck", needle: replan_script(count))
      end

      assert count_tasks(project) == 1
      assert Repo.get!(Task, original.id).status == :blocked
    end

    test "invalid JSON writes no task (only the failed run's cost)", %{project: project} do
      original = stuck_task!(project)
      needle = script!("no plan here")

      assert {:error, {:response_without_json, _}} =
               Planner.replan(original, "stuck", needle: needle)

      assert count_tasks(project) == 1
      assert Repo.get!(Task, original.id).status == :blocked
    end

    test "a failure inside the write rolls back the cancellation too", %{project: project} do
      original = stuck_task!(project)
      stuck_task!(project, %{code: "T-020a", status: :done})

      assert {:error, {:write_failed, _step, _}} =
               Planner.replan(original, "stuck", needle: replan_script(2))

      assert Repo.get!(Task, original.id).status == :blocked
      assert count_tasks(project) == 2
    end

    test "the doctrine has a replanning mode section" do
      text = File.read!(Path.join([:code.priv_dir(:factory), "doctrine", "planner.md"]))
      assert text =~ "## Replanning mode"
      assert text =~ "2 to 4 tasks"
    end
  end

  describe "the planner doctrine" do
    test "states the exact expected response format" do
      text =
        [:code.priv_dir(:factory), "doctrine", "planner.md"]
        |> Path.join()
        |> File.read!()

      assert text =~ "```json"
      assert text =~ "dependencies"
      assert text =~ "report_result"
    end
  end
end
