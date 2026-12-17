defmodule Factory.PlannerTest do
  @moduledoc """
  A natural-language request becomes a graph of 8 to 12 tasks, written in a single
  transaction — or nothing is written.
  """

  use Factory.DataCase, async: true

  import Ecto.Query, only: [from: 2]

  alias Factory.Autopilot.History
  alias Factory.Criteria.Suite
  alias Factory.Management.CiFile
  alias Factory.Planner
  alias Factory.Projects.Phase
  alias Factory.Projects.Project
  alias Factory.Provider.Fake
  alias Factory.Tasks.Cycle
  alias Factory.Tasks.Dispatch
  alias Factory.Tasks.Task
  alias Factory.Tasks.Usage
  alias Factory.Team

  setup do
    root = Path.join(System.tmp_dir!(), "planner-#{System.unique_integer([:positive])}")
    File.mkdir_p!(root)
    File.mkdir_p!(Path.join(root, "_management"))
    File.write!(Path.join(root, "_management/ci.json"), "{}")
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

  defp generic_project! do
    root = Path.join(System.tmp_dir!(), "planner-#{System.unique_integer([:positive])}")
    File.mkdir_p!(root)
    File.mkdir_p!(Path.join(root, "_management"))
    File.write!(Path.join(root, "_management/ci.json"), "{}")
    on_exit(fn -> File.rm_rf(root) end)

    %Project{}
    |> Project.changeset(%{
      name: "project-#{System.unique_integer([:positive])}",
      path: root,
      domain: "presentation"
    })
    |> Repo.insert!()
  end

  defp task_json(id, opts \\ []) do
    %{
      "id" => id,
      "title" => Keyword.get(opts, :title, "task #{id}"),
      "goal" => Keyword.get(opts, :goal, "part #{id} of the system exists"),
      "context" => Keyword.get(opts, :context, "depends on what already exists"),
      "areas" =>
        Keyword.get(opts, :areas, ["lib/example_#{id}.ex", "test/example_#{id}_test.exs"]),
      "criteria" =>
        Keyword.get(opts, :criteria, [
          %{
            "text" => "part #{id} works",
            "command" => "mix test test/example_#{id}_test.exs"
          }
        ]),
      "dependencies" => Keyword.get(opts, :dependencies, []),
      "specialist" => Keyword.get(opts, :specialist)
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

  describe "the code map of a project that is not Elixir (FAB-303.2)" do
    test "plan/3 sends the file tree in the prefix", %{project: project} do
      File.mkdir_p!(Path.join(project.path, "src"))
      File.write!(Path.join(project.path, "src/app.js"), "x")
      needle = script!(valid_plan(9))

      assert {:ok, _} = Planner.plan("build X", project, needle: needle)

      assert prefix_text(needle) =~ "- `src/app.js`"
    end
  end

  describe "role-planner catalog entries" do
    setup do
      directory =
        Path.join(System.tmp_dir!(), "planner-cat-#{System.unique_integer([:positive])}")

      File.mkdir_p!(directory)
      on_exit(fn -> File.rm_rf(directory) end)

      File.write!(Path.join(directory, "persona-craft.md"), """
      ---
      id: persona-craft
      labels: role-planner
      ---

      body of persona-craft
      """)

      {:ok, directory: directory}
    end

    defp prefix_text(needle) do
      [request | _] = Fake.seen(needle)
      Enum.map_join(request.prefix, "
", & &1.text)
    end

    test "plan/3 puts the entry in a <knowledge> block of the prefix", %{
      project: project,
      directory: directory
    } do
      needle = script!(valid_plan(9))

      assert {:ok, _} =
               Planner.plan("build X", project,
                 needle: needle,
                 directory: directory,
                 planner_entries: nil
               )

      text = prefix_text(needle)
      assert text =~ ~s(<entry id="persona-craft">)
      assert text =~ "body of persona-craft"
    end

    test "plan/3 injects the :plan map entries, not the :replan ones", %{
      project: project,
      directory: directory
    } do
      for id <- ["only-plan", "only-replan"] do
        File.write!(Path.join(directory, "#{id}.md"), """
        ---
        id: #{id}
        labels: role-planner
        ---

        body of #{id}
        """)
      end

      map = %{plan: ["only-plan"], replan: ["only-replan"]}

      needle = script!(valid_plan(9))

      assert {:ok, _} =
               Planner.plan("build X", project,
                 needle: needle,
                 directory: directory,
                 planner_entries: map
               )

      text = prefix_text(needle)
      assert text =~ ~s(<entry id="only-plan">)
      refute text =~ "only-replan"
      refute text =~ "persona-craft"
    end

    test "entries: [id] injects that entry even when no phase map lists it (canary WITH arm)", %{
      project: project,
      directory: directory
    } do
      File.write!(Path.join(directory, "not-in-map.md"), """
      ---
      id: not-in-map
      labels: role-planner
      ---

      body of not-in-map
      """)

      needle = script!(valid_plan(9))

      assert {:ok, _} =
               Planner.plan("build X", project,
                 needle: needle,
                 directory: directory,
                 planner_entries: %{plan: ["persona-craft"], conception: ["persona-craft"]},
                 entries: ["not-in-map"]
               )

      text = prefix_text(needle)
      assert text =~ ~s(<entry id="not-in-map">)
      refute text =~ "body of persona-craft"
    end

    test "entries: :none leaves the block out", %{project: project, directory: directory} do
      needle = script!(valid_plan(9))

      assert {:ok, _} =
               Planner.plan("build X", project,
                 needle: needle,
                 directory: directory,
                 entries: :none
               )

      refute prefix_text(needle) =~ "persona-craft"
    end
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

  describe "the planner's own run is recorded (FAB-407.8)" do
    test "its usage is saved on the first task, with the role plan and a positive cost",
         %{project: project} do
      needle = script!(valid_plan(9))

      assert {:ok, %{tasks: [first | _]}} =
               Planner.plan("build module X", project, needle: needle)

      costs =
        Repo.all(
          from(u in Usage,
            join: d in Dispatch,
            on: d.id == u.dispatch_id,
            join: c in Cycle,
            on: c.id == d.cycle_id,
            where: c.task_id == ^first.id and c.role == "plan",
            select: u.cost_usd
          )
        )

      assert [cost] = costs
      assert Decimal.compare(cost, 0) == :gt

      assert_in_delta History.planning_spent(project.id),
                      Decimal.to_float(cost),
                      1.0e-9
    end

    test "a plan the provider never answered records nothing", %{project: project} do
      {:ok, needle} = Fake.start(script: [{:error, :boom}])

      assert {:error, {:provider, :boom}} =
               Planner.plan("build module X", project, needle: needle)

      assert History.planning_spent(project.id) == 0.0
    end

    test "a paid call that failed records its cost as a planning run (FAB-407.12)",
         %{project: project} do
      usage = %Factory.Provider.Usage{input_tokens: 196_000, output_tokens: 50}
      {:ok, needle} = Fake.start(script: [{:error, {:with_usage, :timeout, usage}}])

      assert {:error, {:provider, :timeout}} =
               Planner.plan("build module X", project, needle: needle)

      assert [%{responses: 1, reason: ":timeout"}] =
               Repo.all(
                 from(r in Factory.Projects.PlanningRun, where: r.project_id == ^project.id)
               )

      assert History.planning_spent(project.id) > 0.0
    end
  end

  describe "command criteria are validated against the allowlist (Q08 g)" do
    @bad_command ~s(uv run python -I -c "import json; assert 1")
    @good_command "uv run pytest tests/test_one.py"

    defp plan_with_command(command) do
      criterion = %{"text" => "it is checked", "command" => command}
      task = task_json(1, criteria: [criterion], areas: ["lib/example_1.ex", "tests/test_one.py"])
      %{"tasks" => [task | Enum.map(2..8, &task_json/1)]}
    end

    defp two_answers(first, second) do
      {:ok, needle} =
        Fake.start(
          script: [
            Fake.response(blocks: [json_block(first)]),
            Fake.response(blocks: [json_block(second)])
          ]
        )

      needle
    end

    defp criteria_commands(project) do
      Repo.all(
        from(c in Factory.Tasks.Criterion,
          join: t in Task,
          on: t.id == c.task_id,
          where: t.project_id == ^project.id and not is_nil(c.command),
          select: c.command
        )
      )
    end

    test "a refused command goes back ONCE; the corrected plan is written with 2 usages",
         %{project: project} do
      needle = two_answers(plan_with_command(@bad_command), plan_with_command(@good_command))

      assert {:ok, %{tasks: [first | _]}} = Planner.plan("build it", project, needle: needle)

      assert @good_command in criteria_commands(project)
      refute @bad_command in criteria_commands(project)

      # the second call carried the refusal (criterion + reason) and the planner's own answer
      assert [_, second] = Fake.seen(needle)

      assert [%{role: :user}, %{role: :assistant}, %{role: :user, content: feedback}] =
               second.messages

      assert feedback =~ "it is checked"
      assert feedback =~ "chaining_forbidden"

      usages =
        Repo.aggregate(
          from(u in Usage,
            join: d in Dispatch,
            on: d.id == u.dispatch_id,
            join: c in Cycle,
            on: c.id == d.cycle_id,
            where: c.task_id == ^first.id and c.role == "plan"
          ),
          :count
        )

      assert usages == 2
    end

    test "two answers of 3 and 4 model turns record a dispatch of 7 turns (FAB-305.9)",
         %{project: project} do
      {:ok, needle} =
        Fake.start(
          script: [
            %{Fake.response(blocks: [json_block(plan_with_command(@bad_command))]) | turns: 3},
            %{Fake.response(blocks: [json_block(plan_with_command(@good_command))]) | turns: 4}
          ]
        )

      assert {:ok, %{tasks: [first | _]}} = Planner.plan("build it", project, needle: needle)

      turns =
        Repo.one(
          from(d in Dispatch,
            join: c in Cycle,
            on: c.id == d.cycle_id,
            where: c.task_id == ^first.id and c.role == "plan",
            select: d.turns
          )
        )

      assert turns == 7
    end

    test "a second refusal is an error and nothing is written", %{project: project} do
      needle = two_answers(plan_with_command(@bad_command), plan_with_command(@bad_command))

      assert {:error, {:criteria_refused, [refusal | _]}} =
               Planner.plan("build it", project, needle: needle)

      assert refusal.reason == :chaining_forbidden
      assert count_tasks(project) == 0
    end

    test "an inline script goes back with the reason; the corrected plan is written (FAB-404.8)",
         %{project: project} do
      inline = ~s(node -e "JSON.parse\(require\('fs'\).readFileSync\('ci.json'\)\)")
      needle = two_answers(plan_with_command(inline), plan_with_command(@good_command))

      assert {:ok, _} = Planner.plan("build it", project, needle: needle)

      assert [_, second] = Fake.seen(needle)
      assert List.last(second.messages).content =~ "inline_script"
      assert List.last(second.messages).content =~ "quotes"
      assert @good_command in criteria_commands(project)
      refute inline in criteria_commands(project)
    end

    test "a valid plan costs ONE call", %{project: project} do
      needle = script!(plan_with_command(@good_command))
      assert {:ok, _} = Planner.plan("build it", project, needle: needle)
      assert [_] = Fake.seen(needle)
    end

    test "criteria without a command never reach the allowlist", %{project: project} do
      inspected = %{"text" => "reads well", "level" => "inspected"}
      tasks = [task_json(1, criteria: [inspected]) | Enum.map(2..8, &task_json/1)]
      needle = script!(%{"tasks" => tasks})

      assert {:ok, _} = Planner.plan("build it", project, needle: needle)
      assert [_] = Fake.seen(needle)
    end

    test "replan/3 also gives the planner one chance, and records both runs",
         %{project: project} do
      original =
        %Task{}
        |> Task.changeset(%{
          project_id: project.id,
          code: "T-030",
          title: "too big",
          status: :blocked,
          attempts: 3
        })
        |> Repo.insert!()

      bad = %{
        "tasks" => [
          task_json(1, criteria: [%{"text" => "c", "command" => "a && b"}]),
          task_json(2)
        ]
      }

      good = %{"tasks" => [task_json(1), task_json(2)]}
      needle = two_answers(bad, good)

      assert {:ok, %{tasks: [_, _]}} = Planner.replan(original, "stuck", needle: needle)
      assert length(Fake.seen(needle)) == 2
    end
  end

  describe "phases and milestones" do
    defp phased_plan(phases), do: Map.put(valid_plan(8), "phases", phases)

    defp phase_json(version, tasks) do
      %{
        "version" => version,
        "title" => "phase #{version}",
        "milestones" => Enum.map(tasks, &%{"title" => "task #{&1} done", "task" => &1})
      }
    end

    test "phases are written with milestones citing the real task codes", %{project: project} do
      needle = script!(phased_plan([phase_json("v1", [1, 2]), phase_json("v2", [8])]))

      assert {:ok, %{tasks: tasks}} = Planner.plan("phased", project, needle: needle)

      phases =
        Phase
        |> from(where: [project_id: ^project.id], order_by: :position, preload: :milestones)
        |> Repo.all()

      assert [%{version: "v1", position: 1}, %{version: "v2", position: 2}] = phases
      [first, second] = phases

      assert first.milestones |> Enum.sort_by(& &1.position) |> Enum.map(& &1.task_code) ==
               tasks |> Enum.take(2) |> Enum.map(& &1.code)

      assert [%{task_code: code, position: 1}] = second.milestones
      assert code == List.last(tasks).code
    end

    test "a milestone citing a task that is not in the plan refuses the whole plan",
         %{project: project} do
      needle = script!(phased_plan([phase_json("v1", [1, 99])]))

      assert {:error, {:unknown_milestone_task, 99}} =
               Planner.plan("phased", project, needle: needle)

      assert count_tasks(project) == 0
      assert Repo.aggregate(from(p in Phase, where: p.project_id == ^project.id), :count) == 0
    end

    test "a repeated version refuses the plan", %{project: project} do
      needle = script!(phased_plan([phase_json("v1", [1]), phase_json("v1", [2])]))

      assert {:error, :duplicate_phase_version} =
               Planner.plan("phased", project, needle: needle)

      assert count_tasks(project) == 0
    end

    test "a plan without phases is still accepted", %{project: project} do
      needle = script!(valid_plan(8))

      assert {:ok, _plan} = Planner.plan("old format", project, needle: needle)
      assert Repo.aggregate(from(p in Phase, where: p.project_id == ^project.id), :count) == 0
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

  describe "team (FAB-707.6)" do
    defp specialist_json(opts) do
      %{
        "identifier" => Keyword.fetch!(opts, :identifier),
        "name" => Keyword.get(opts, :name, "specialist #{Keyword.fetch!(opts, :identifier)}"),
        "base" => Keyword.get(opts, :base, []),
        "project" => Keyword.get(opts, :project, "files and invariants of this project")
      }
    end

    test "a catalog-based team writes the specialist and links the tasks", %{project: project} do
      tasks =
        Enum.map(1..8, fn
          1 -> task_json(1, specialist: "elixir-phoenix")
          id -> task_json(id)
        end)

      plan = %{
        "tasks" => tasks,
        "team" => [
          specialist_json(
            identifier: "elixir-phoenix",
            name: "Elixir/Phoenix developer",
            base: ["elixir-phoenix"],
            project: "this project writes everything through Ecto.Multi; mix test proves it"
          )
        ]
      }

      needle = script!(plan)

      assert {:ok, %{tasks: written}} =
               Planner.plan("build with a specialist", project, needle: needle)

      assert [specialist] = Team.list_active(project.id)
      assert specialist.identifier == "elixir-phoenix"
      assert specialist.origin == :catalog
      assert specialist.base == "elixir-phoenix@2"
      assert specialist.prompt =~ "this project writes everything through Ecto.Multi"

      entry = Factory.Catalog.get("elixir-phoenix")
      assert String.starts_with?(specialist.prompt, entry.body)

      first = written |> List.first() |> Repo.preload(:specialist)
      assert first.specialist.id == specialist.id

      Enum.each(Enum.drop(written, 1), fn task ->
        assert task.specialist_id == nil
      end)
    end

    test "a specialist outside the catalog is stored as synthesized", %{project: project} do
      tasks =
        Enum.map(1..8, fn
          1 -> task_json(1, specialist: "custom")
          id -> task_json(id)
        end)

      plan = %{"tasks" => tasks, "team" => [specialist_json(identifier: "custom")]}
      needle = script!(plan)

      assert {:ok, _plan} = Planner.plan("synthesized", project, needle: needle)

      assert [specialist] = Team.list_active(project.id)
      assert specialist.origin == :synthesized
      assert specialist.base == nil
      assert specialist.prompt == "files and invariants of this project"
    end

    test "a plan without a team keeps writing as before", %{project: project} do
      needle = script!(valid_plan(8))

      assert {:ok, %{tasks: tasks}} = Planner.plan("no team at all", project, needle: needle)

      assert Enum.all?(tasks, &(&1.specialist_id == nil))
      assert Team.list_active(project.id) == []
    end

    test "a base outside the catalog is refused, nothing is written", %{project: project} do
      plan = %{
        "tasks" => Enum.map(1..8, &task_json/1),
        "team" => [specialist_json(identifier: "ghost", base: ["technology-that-does-not-exist"])]
      }

      needle = script!(plan)

      assert {:error, _reason} = Planner.plan("request", project, needle: needle)
      assert count_tasks(project) == 0
      assert Team.list_active(project.id) == []
    end

    test "a task pointing at a specialist that was not composed is refused", %{
      project: project
    } do
      tasks =
        Enum.map(1..8, fn
          1 -> task_json(1, specialist: "never-composed")
          id -> task_json(id)
        end)

      needle = script!(%{"tasks" => tasks})

      assert {:error, _reason} = Planner.plan("request", project, needle: needle)
      assert count_tasks(project) == 0
    end

    test "more than 5 specialists is refused, nothing is written", %{project: project} do
      team = Enum.map(1..6, fn n -> specialist_json(identifier: "spec-#{n}") end)
      plan = %{"tasks" => Enum.map(1..8, &task_json/1), "team" => team}
      needle = script!(plan)

      assert {:error, _reason} = Planner.plan("request", project, needle: needle)
      assert count_tasks(project) == 0
      assert Team.list_active(project.id) == []
    end

    test "both doctrines describe the team and the catalog block" do
      for path <- ["planner.md", "generic/planner.md"] do
        text = [:code.priv_dir(:factory), "doctrine", path] |> Path.join() |> File.read!()
        assert text =~ "specialist-catalog"
        assert text =~ "`team`"
      end
    end
  end

  describe "replan/3 — replanning mode" do
    alias Factory.Tasks.Cycle
    alias Factory.Tasks.Dependency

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

    test "replan/3 injects the :replan map entries, not the :plan ones", %{project: project} do
      directory =
        Path.join(System.tmp_dir!(), "planner-rp-#{System.unique_integer([:positive])}")

      File.mkdir_p!(directory)
      on_exit(fn -> File.rm_rf(directory) end)

      for id <- ["only-plan", "only-replan"] do
        File.write!(Path.join(directory, "#{id}.md"), """
        ---
        id: #{id}
        labels: role-planner
        ---

        body of #{id}
        """)
      end

      needle = replan_script(2)

      assert {:ok, _} =
               Planner.replan(stuck_task!(project), "stuck",
                 needle: needle,
                 directory: directory,
                 planner_entries: %{plan: ["only-plan"], replan: ["only-replan"]}
               )

      text = prefix_text(needle)
      assert text =~ ~s(<entry id="only-replan">)
      refute text =~ "only-plan"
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

    test "a closing example block after the plan does not hide it; on_invalid sees the raw text",
         %{project: project} do
      original = stuck_task!(project)
      plan = Jason.encode!(%{"tasks" => [task_json(1), task_json(2, dependencies: [1])]})

      text = "Plan:
```json
#{plan}
```
To run it:
```bash
mix test
```
"
      {:ok, needle} = Fake.start(script: [Fake.response(blocks: [%{type: :text, text: text}])])
      assert {:ok, _} = Planner.replan(original, "stuck", needle: needle)

      me = self()
      bad = "```json
{not json
```"
      {:ok, needle} = Fake.start(script: [Fake.response(blocks: [%{type: :text, text: bad}])])

      assert {:error, {:invalid_json, _}} =
               Planner.plan("build X", project,
                 needle: needle,
                 on_invalid: fn raw, error -> send(me, {:invalid, raw, error}) end
               )

      assert_received {:invalid, ^bad, {:invalid_json, _}}
    end

    test "a failure inside the write rolls back the cancellation too", %{project: project} do
      original = stuck_task!(project)
      stuck_task!(project, %{code: "T-020a", status: :done})

      assert {:error, {:write_failed, _step, _}} =
               Planner.replan(original, "stuck", needle: replan_script(2))

      assert Repo.get!(Task, original.id).status == :blocked
      assert count_tasks(project) == 2
    end

    test "a substitute replanned again: its own whole code plus a letter (FAB-407.17)", %{
      project: project
    } do
      original = stuck_task!(project, %{code: "T-001a"})
      stuck_task!(project, %{code: "T-001b", status: :cancelled})

      assert {:ok, %{cancelled: cancelled, tasks: tasks}} =
               Planner.replan(original, "stuck", needle: replan_script(2))

      assert Enum.map(tasks, & &1.code) == ["T-001aa", "T-001ab"]
      assert cancelled.status == :cancelled
      assert Repo.get!(Task, original.id).status == :cancelled
    end

    test "the rule has no depth limit: T-001aa replanned gives T-001aaa... (FAB-407.17)", %{
      project: project
    } do
      original = stuck_task!(project, %{code: "T-001a"})
      {:ok, %{tasks: [first, _]}} = Planner.replan(original, "stuck", needle: replan_script(2))

      assert {:ok, %{tasks: tasks}} =
               Planner.replan(Repo.get!(Task, first.id), "stuck again", needle: replan_script(3))

      assert Enum.map(tasks, & &1.code) == ["T-001aaa", "T-001aab", "T-001aac"]
    end

    test "substitute_code/2 is the code of the original plus the index's letter" do
      assert Planner.substitute_code("T-001", 0) == "T-001a"
      assert Planner.substitute_code("T-001a", 1) == "T-001ab"
    end

    test "a write that fails keeps the planner's cost against the original (FAB-407.17)", %{
      project: project
    } do
      original = stuck_task!(project)
      stuck_task!(project, %{code: "T-020a", status: :cancelled})

      assert {:error, {:write_failed, {:task, _}, _}} =
               Planner.replan(original, "stuck", needle: replan_script(2))

      assert History.task_spent(original.id) > 0.0
      assert Repo.get!(Task, original.id).status == :blocked
      assert count_tasks(project) == 2
    end

    test "the doctrine has a maintenance section for a delivered project (FAB-407.6)" do
      doctrine = File.read!(Application.app_dir(:factory, "priv/doctrine/planner.md"))
      assert doctrine =~ "## Maintenance of a delivered project"
      assert doctrine =~ "DEFECT REPORT"
    end

    test "the doctrine has a replanning mode section" do
      text = File.read!(Path.join([:code.priv_dir(:factory), "doctrine", "planner.md"]))
      assert text =~ "## Replanning mode"
      assert text =~ "2 to 4 tasks"
      assert text =~ "A replan whose motive starts with `environment:`"
    end
  end

  describe "the planner doctrine" do
    for {track, path} <- [software: "planner.md", generic: "generic/planner.md"] do
      @doctrine_path path

      test "#{track}: a criterion command is ONE simple command, no inline script (Q08 g)" do
        text = File.read!(Path.join([:code.priv_dir(:factory), "doctrine", @doctrine_path]))

        assert text =~ "ONE simple command"
        assert text =~ "python -c"
        assert text =~ "write a test"
      end

      test "#{track}: a criterion is proved here, a person or a later phase is a human check" do
        text = File.read!(Path.join([:code.priv_dir(:factory), "doctrine", @doctrine_path]))

        assert text =~ "another operating system"
        assert text =~ "human check"
        assert text =~ "A replan whose motive starts with `environment:`"
      end
    end

    test "the generic foundation declares its checker in a valid _management/ci.json" do
      text =
        File.read!(Path.join([:code.priv_dir(:factory), "doctrine", "generic", "planner.md"]))

      block =
        ~r/```json
(.*?)
```/s
        |> Regex.scan(text)
        |> Enum.map(fn [_, body] -> body end)
        |> Enum.find(&String.contains?(&1, "ecosystem"))

      assert block, "the generic doctrine has no example json block for _management/ci.json"
      root = Path.join(System.tmp_dir!(), "ci-gen-example-#{System.unique_integer([:positive])}")
      File.mkdir_p!(Path.join(root, "_management"))
      on_exit(fn -> File.rm_rf(root) end)
      File.write!(Path.join(root, "_management/ci.json"), block)

      assert {:ok, _command, :declared} = Suite.command(root)
      assert :ok = CiFile.validate(block)
      assert text =~ "_management/ci.json"
      assert block =~ "\"tests\""
    end

    test "states the exact expected response format" do
      text =
        [:code.priv_dir(:factory), "doctrine", "planner.md"]
        |> Path.join()
        |> File.read!()

      assert text =~ "```json"
      assert text =~ "dependencies"
      assert text =~ "report_result"
    end

    test "requires the foundation to create _management/ci.json, with a valid example" do
      text =
        [:code.priv_dir(:factory), "doctrine", "planner.md"]
        |> Path.join()
        |> File.read!()

      assert text =~ "_management/ci.json"
      assert text =~ "ecosystem"
      assert text =~ "\"tests\""

      block =
        ~r/```json
(.*?)
```/s
        |> Regex.scan(text)
        |> Enum.map(fn [_, body] -> body end)
        |> Enum.find(&String.contains?(&1, "ecosystem"))

      assert block, "the doctrine has no example json block for _management/ci.json"
      assert {:ok, decoded} = Jason.decode(block)
      assert Map.has_key?(decoded, "ecosystem")

      root = Path.join(System.tmp_dir!(), "ci-json-example-#{System.unique_integer([:positive])}")
      File.mkdir_p!(Path.join(root, "_management"))
      on_exit(fn -> File.rm_rf(root) end)
      File.write!(Path.join(root, "_management/ci.json"), block)

      assert {:ok, _command, :declared} = Suite.command(root)
    end

    test "both doctrines say `command` only passes with exit code 0, and the expected-failure case" do
      [
        Path.join([:code.priv_dir(:factory), "doctrine", "planner.md"]),
        Path.join([:code.priv_dir(:factory), "doctrine", "generic", "planner.md"])
      ]
      |> Enum.each(fn path ->
        text = File.read!(path)

        assert text =~ ~r/exits with\s+code\s+0/,
               "#{path} does not say a command passes with exit code 0"

        assert text =~ ~r/without a shell/,
               "#{path} does not say the command runs without a shell"

        assert text =~ "ASSERTS the",
               "#{path} does not say an expected-failure criterion becomes a test that ASSERTS the failure"
      end)
    end
  end

  describe "the doctrine sent to the agent follows the project track" do
    test "a generic domain gets priv/doctrine/generic/planner.md" do
      project = generic_project!()
      needle = script!(valid_plan(8))

      assert {:ok, _} = Planner.plan("create a deck for an investor", project, needle: needle)

      text = prefix_text(needle)
      assert text =~ "generation TOOL"
      assert text =~ "mechanical CHECKER"
      refute text =~ "Phoenix/Elixir is the default of no type"
    end

    test "the default software domain gets priv/doctrine/planner.md, untouched", %{
      project: project
    } do
      needle = script!(valid_plan(8))

      assert {:ok, _} = Planner.plan("build module W", project, needle: needle)

      text = prefix_text(needle)
      assert text =~ "Phoenix/Elixir is the default of no type"
      refute text =~ "generation TOOL"
      refute text =~ "mechanical CHECKER"
    end
  end

  describe "a generic plan with a judged criterion" do
    test "is stored with level :judged and the ## Rubric context preserved" do
      project = generic_project!()

      tasks =
        Enum.map(1..8, fn
          1 ->
            task_json(1,
              context: "deck narrative

## Rubric
- presents the problem
- has a call to action",
              criteria: [%{"text" => "the argument convinces the investor", "level" => "judged"}]
            )

          id ->
            task_json(id)
        end)

      needle = script!(%{"tasks" => tasks})

      assert {:ok, %{tasks: stored}} =
               Planner.plan("create a deck for an investor", project, needle: needle)

      task_1 = stored |> List.first() |> Repo.preload(:criteria)

      assert [%{level: :judged, text: "the argument convinces the investor"}] =
               task_1.criteria

      assert task_1.context =~ "## Rubric"
      assert task_1.context =~ "- presents the problem"
    end
  end

  describe "generic/planner.md" do
    test "has the markers of the structure/generation/checker trio and the proof ladder" do
      text =
        :factory
        |> Application.app_dir("priv")
        |> Path.join("doctrine/generic/planner.md")
        |> File.read!()

      assert text =~ "CHECKER"
      assert text =~ "FIRST task"
      assert text =~ "level"
      assert text =~ "## Rubric"
      assert text =~ "inspected"
      assert text =~ "judged"
    end
  end

  describe "the project's stack (FAB-707.11)" do
    defp plan_with(request, project, extra) do
      Planner.plan(request, project, needle: script!(Map.merge(valid_plan(8), extra)))
    end

    test "type with an empty stack and no technology named stores the default path", %{
      project: project
    } do
      assert {:ok, %{project: stored}} =
               plan_with("build a command line tool", project, %{"type" => "cli", "stack" => []})

      assert stored.type == "cli"
      assert stored.stack == ["node", "node-test"]
      assert stored.stack_fixed == false
      assert %Project{stack: ["node", "node-test"]} = Repo.get!(Project, project.id)
    end

    test "a technology named in the request beats the plan's proposal", %{project: project} do
      extra = %{"type" => "api", "stack" => ["python"]}

      assert {:ok, %{project: stored}} = plan_with("an API in React and Elixir", project, extra)

      assert stored.stack_fixed == true
      assert "react" in stored.stack
      assert "elixir" in stored.stack
    end

    test "a valid deviation is accepted and the proposed stack stored", %{project: project} do
      extra = %{
        "type" => "cli",
        "stack" => ["python"],
        "deviation" => %{"criterion" => "platform", "reason" => "only runs on iOS"}
      }

      assert {:ok, %{project: stored}} = plan_with("a tool", project, extra)
      assert stored.stack == ["python"]
      assert stored.stack_fixed == false
    end

    test "a plan without type is still written, with a warning and an empty stack", %{
      project: project
    } do
      log =
        ExUnit.CaptureLog.capture_log(fn ->
          assert {:ok, %{project: stored}} = plan_with("build X", project, %{})
          assert stored.stack == []
          assert stored.type == nil
          assert stored.stack_fixed == false
        end)

      assert log =~ "plan without type"
    end

    test "an unknown type is only a warning, nothing blocks the planning", %{project: project} do
      log =
        ExUnit.CaptureLog.capture_log(fn ->
          assert {:ok, %{project: stored, tasks: tasks}} =
                   plan_with("build something", project, %{"type" => "fantasy"})

          assert length(tasks) == 8
          assert stored.stack == []
        end)

      assert log =~ "unknown_type"
    end

    test "both doctrines carry the six closed types and the four deviation criteria" do
      for path <- ["planner.md", "generic/planner.md"] do
        text = [:code.priv_dir(:factory), "doctrine", path] |> Path.join() |> File.read!()

        for word <- Factory.Stack.types() ++ ~w(platform ecosystem integration deploy) do
          assert text =~ "\"#{word}\"", "#{path} does not cite \"#{word}\""
        end

        assert text =~ "\"stack\""
      end
    end

    test "the software doctrine's type/stack example is accepted and stored", %{project: project} do
      text = [:code.priv_dir(:factory), "doctrine", "planner.md"] |> Path.join() |> File.read!()

      block =
        ~r/```json\n(.*?)\n```/s
        |> Regex.scan(text)
        |> Enum.map(fn [_, body] -> body end)
        |> Enum.find(&(&1 =~ "\"type\"" and not (&1 =~ "tasks")))

      assert block, "the doctrine has no json example with only type/stack"
      assert {:ok, example} = Jason.decode(block)

      assert {:ok, %{project: stored}} = plan_with("a command line tool", project, example)
      assert stored.type == example["type"]
      assert stored.stack != []
    end
  end

  describe "profile fallback for an old project (FAB-707.14)" do
    test "a project with no stack receives the profile's", %{project: project} do
      File.write!(Path.join(project.path, "mix.exs"), "")

      assert {:ok, %{project: stored}} =
               Planner.plan("x", project, needle: script!(valid_plan(8)))

      assert stored.stack == ["elixir"]
      assert Repo.get!(Project, project.id).stack == ["elixir"]
    end

    test "never overwrites a stack the resolver decided", %{project: project} do
      File.write!(Path.join(project.path, "mix.exs"), "")

      assert {:ok, %{project: stored}} =
               plan_with("a command line tool", project, %{"type" => "cli", "stack" => []})

      assert stored.stack == ["node", "node-test"]
    end

    test "never overwrites a stack the user fixed", %{project: project} do
      File.write!(Path.join(project.path, "mix.exs"), "")
      project = project |> Project.changeset(%{stack_fixed: true}) |> Repo.update!()

      assert {:ok, %{project: stored}} =
               Planner.plan("x", project, needle: script!(valid_plan(8)))

      assert stored.stack == []
    end

    test "no marker: the stack stays empty", %{project: project} do
      assert {:ok, %{project: stored}} =
               Planner.plan("x", project, needle: script!(valid_plan(8)))

      assert stored.stack == []
    end
  end

  describe "a small request on a project with finished work (FAB-407.3)" do
    defp finished!(project, status \\ :done) do
      %Task{}
      |> Task.changeset(%{
        project_id: project.id,
        code: "T-#{System.unique_integer([:positive]) + 100}",
        title: "earlier work",
        status: status
      })
      |> Repo.insert!()
    end

    defp new_tasks(project), do: count_tasks(project) - 1

    test "1 task is accepted when the project has a done task", %{project: project} do
      finished!(project)

      assert {:ok, %{tasks: [_one]}} =
               Planner.plan("add --version", project, needle: script!(valid_plan(1)))

      assert new_tasks(project) == 1
    end

    test "the range goes in the MESSAGE, never in the prefix", %{project: project} do
      finished!(project)
      needle = script!(valid_plan(2))
      {:ok, _} = Planner.plan("add --version", project, needle: needle)

      [request] = Fake.seen(needle)
      [%{content: message}] = request.messages
      assert message =~ "add --version"
      assert message =~ "1 to 12"
      refute Enum.any?(request.prefix, &(&1.text =~ "the plan accepts"))
    end

    test "maintenance: the message carries the decisions and the map, the prefix does not (FAB-407.6)",
         %{project: project} do
      finished!(project)
      management = Path.join(project.path, "_management")
      File.mkdir_p!(management)
      File.write!(Path.join(management, "DECISIONS.md"), "- D-7: payments go through Stripe\n")
      File.write!(Path.join(management, "MAP.md"), "lib/pay.ex - PAY-MAP-LINE\n")
      needle = script!(valid_plan(1))
      {:ok, _} = Planner.plan("add refunds", project, needle: needle)

      [request] = Fake.seen(needle)
      [%{content: message}] = request.messages
      assert message =~ "<decisions>"
      assert message =~ "payments go through Stripe"
      assert message =~ "<map>"
      assert message =~ "PAY-MAP-LINE"
      refute Enum.any?(request.prefix, &(&1.text =~ "payments go through Stripe"))
    end

    test "a phase plan does not get the decisions twice (FAB-407.6)", %{project: project} do
      finished!(project)
      management = Path.join(project.path, "_management")
      File.mkdir_p!(management)
      File.write!(Path.join(management, "DECISIONS.md"), "- D-7: Stripe\n")

      plan =
        Map.put(valid_plan(1), "phases", [
          %{"version" => "P3", "title" => "p3", "milestones" => [%{"title" => "m", "task" => 1}]}
        ])

      needle = script!(plan)
      request = "Plan phase P3.\n\n<decisions>\n- D-7: Stripe\n</decisions>"
      {:ok, _} = Planner.plan(request, project, needle: needle, require_phase: "P3")

      [%{messages: [%{content: message}]}] = Fake.seen(needle)
      assert length(String.split(message, "<decisions>")) == 2
    end

    test "without a done task the decisions are not added", %{project: project} do
      management = Path.join(project.path, "_management")
      File.mkdir_p!(management)
      File.write!(Path.join(management, "DECISIONS.md"), "- D-7: Stripe\n")
      needle = script!(valid_plan(8))
      {:ok, _} = Planner.plan("build X", project, needle: needle)

      assert [%{messages: [%{content: "build X"}]}] = Fake.seen(needle)
    end

    test "the default range sends the request untouched", %{project: project} do
      needle = script!(valid_plan(8))
      {:ok, _} = Planner.plan("build X", project, needle: needle)

      assert [%{messages: [%{content: "build X"}]}] = Fake.seen(needle)
    end

    test "a new project still refuses fewer than 8", %{project: project} do
      assert {:error, {:task_count_out_of_range, 1}} =
               Planner.plan("x", project, needle: script!(valid_plan(1)))
    end

    test "a task that is not done does not count", %{project: project} do
      finished!(project, :blocked)
      finished!(project, :cancelled)

      assert {:error, {:task_count_out_of_range, 1}} =
               Planner.plan("x", project, needle: script!(valid_plan(1)))
    end

    test "a done task of ANOTHER project does not count", %{project: project} do
      other =
        %Project{}
        |> Project.changeset(%{
          name: "other-#{System.unique_integer([:positive])}",
          path: "/tmp/o"
        })
        |> Repo.insert!()

      finished!(other)

      assert {:error, {:task_count_out_of_range, 1}} =
               Planner.plan("x", project, needle: script!(valid_plan(1)))
    end

    test "the upper bound stays 12", %{project: project} do
      finished!(project)

      assert {:error, {:task_count_out_of_range, 13}} =
               Planner.plan("x", project, needle: script!(valid_plan(13)))

      assert new_tasks(project) == 0
    end
  end

  describe "the project's DESIGN.md reaches the phase planner (FAB-707.28)" do
    defp phase_plan do
      Map.put(valid_plan(8), "phases", [
        %{"version" => "P1", "title" => "p1", "milestones" => [%{"title" => "m", "task" => 1}]}
      ])
    end

    defp seen_prefix(needle) do
      [request | _] = Fake.seen(needle)
      Enum.map_join(request.prefix, "\n", & &1.text)
    end

    test "with the file, the prefix carries the <design> block", %{project: project} do
      management = Path.join(project.path, "_management")
      File.mkdir_p!(management)
      File.write!(Path.join(management, "DESIGN.md"), "# Lojinha\nRadius 8px everywhere.\n")
      needle = script!(phase_plan())

      assert {:ok, _} =
               Planner.plan("Plan phase P1.", project, needle: needle, require_phase: "P1")

      text = seen_prefix(needle)
      assert text =~ "<design>"
      assert text =~ "Radius 8px everywhere."
    end

    test "without the file, no block", %{project: project} do
      needle = script!(phase_plan())

      assert {:ok, _} =
               Planner.plan("Plan phase P1.", project, needle: needle, require_phase: "P1")

      refute seen_prefix(needle) =~ "<design>"
    end
  end

  # FAB-707.37 (R-U3): the DESIGN.md never goes without a reader. An interface phase whose plan
  # touches no screen file (for the project's surface) goes back once; the second time it stands.
  describe "an interface phase with no screen task" do
    defp ui_plan(screen?) do
      plan = phase_plan()
      ui = if screen?, do: "internal/ui/list.go", else: "internal/list.go"
      plan = put_in(plan, ["tasks", Access.at(0), "areas"], [ui, "test/example_1_test.exs"])

      # A screen task with no specialist goes back too (R-U53): this one names its own.
      if screen? do
        plan
        |> Map.put("team", [
          %{"identifier" => "ui", "name" => "UI", "base" => [], "project" => "screens"}
        ])
        |> put_in(["tasks", Access.at(0), "specialist"], "ui")
      else
        plan
      end
    end

    defp plan_ui(project, maps, opts \\ []) do
      {:ok, needle} =
        Fake.start(script: Enum.map(maps, &Fake.response(blocks: [json_block(&1)])))

      opts =
        Keyword.merge(
          [needle: needle, require_phase: "P1", interface: true, surface: :terminal],
          opts
        )

      {Planner.plan("Plan phase P1.", project, opts), needle}
    end

    defp design_file!(project) do
      File.mkdir_p!(Path.join(project.path, "_management"))
      File.write!(Path.join(project.path, "_management/DESIGN.md"), "# Design\n")
    end

    test "goes back once, saying which extensions and folders count", %{project: project} do
      design_file!(project)
      {result, needle} = plan_ui(project, [ui_plan(false), ui_plan(true)])

      assert {:ok, %{width_left: 0}} = result
      [_first, second] = Fake.seen(needle)
      text = second.messages |> List.last() |> Map.fetch!(:content)
      assert text =~ "the phase has an interface and no task of the plan touches a screen file"
      assert text =~ ".heex"
      assert text =~ "screens"
      assert text =~ "cmd/**"
    end

    test "the second time the plan goes on, the issue left recorded", %{project: project} do
      design_file!(project)
      {result, needle} = plan_ui(project, [ui_plan(false), ui_plan(false)])

      assert {:ok, %{tasks: [_, _, _, _, _, _, _, _], width_left: 1}} = result
      assert length(Fake.seen(needle)) == 2
    end

    test "a plan with one screen task costs one call", %{project: project} do
      design_file!(project)
      {result, needle} = plan_ui(project, [ui_plan(true)])

      assert {:ok, %{width_left: 0}} = result
      assert [_] = Fake.seen(needle)
    end

    test "without DESIGN.md, no call more", %{project: project} do
      {result, needle} = plan_ui(project, [ui_plan(false)])
      assert {:ok, %{width_left: 0}} = result
      assert [_] = Fake.seen(needle)
    end

    # FAB-707.39: every sketched screen of the phase is the subject of a task.
    defp named(plan, text), do: put_in(plan, ["tasks", Access.at(0), "context"], text)

    test "a sketched screen no task names sends the plan back once", %{project: project} do
      design_file!(project)
      first = named(ui_plan(true), "Builds `month` (_management/conception/screens/month.html).")
      second = named(ui_plan(true), "Builds `month` and `edit`.")
      {result, needle} = plan_ui(project, [first, second], screens: ["month", "edit"])

      assert {:ok, %{width_left: 0}} = result
      [_first, asked] = Fake.seen(needle)
      text = asked.messages |> List.last() |> Map.fetch!(:content)
      assert text =~ "no task names the screen `edit`"
      assert text =~ "_management/conception/screens/edit.html"
      refute text =~ "the screen `month`"
      refute text =~ "gives it no reader"
    end

    test "the id counts whole, and the second time the plan goes on", %{project: project} do
      design_file!(project)
      near = named(ui_plan(true), "Builds `edit-goal` and the credit list.")
      {result, needle} = plan_ui(project, [near, near], screens: ["edit"])

      assert {:ok, %{width_left: 1}} = result
      assert length(Fake.seen(needle)) == 2
    end

    test "every sketched screen named: one call", %{project: project} do
      design_file!(project)
      plan = named(ui_plan(true), "Ports _management/conception/screens/edit.html.")
      {result, needle} = plan_ui(project, [plan], screens: ["edit"])

      assert {:ok, %{width_left: 0}} = result
      assert [_] = Fake.seen(needle)
    end

    test "in a phase with no interface, no call more", %{project: project} do
      design_file!(project)
      {result, needle} = plan_ui(project, [ui_plan(false)], interface: false)
      assert {:ok, %{width_left: 0}} = result
      assert [_] = Fake.seen(needle)
    end
  end

  describe "nothing passes validation to die at write time (FAB-407.11)" do
    defp plan_with_first(overrides) do
      tasks = [task_json(1, overrides) | Enum.map(2..8, &task_json/1)]
      %{"tasks" => tasks}
    end

    test "text the planner writes is not capped at 255 characters", %{project: project} do
      long = String.duplicate("x", 400)

      plan =
        [title: "T " <> long, areas: ["lib/" <> long <> ".ex", "test/" <> long <> "_test.exs"]]
        |> Keyword.put(:criteria, [
          %{"text" => "it works", "command" => "mix test test/" <> long <> "_test.exs"}
        ])
        |> plan_with_first()
        |> Map.put("phases", [
          %{
            "version" => "v1",
            "title" => "P " <> long,
            "milestones" => [%{"title" => "M " <> long, "task" => 1}]
          }
        ])
        |> Map.put("team", [
          %{
            "identifier" => "id-" <> long,
            "name" => "N " <> long,
            "base" => [],
            "project" => "files and invariants"
          }
        ])
        |> then(fn plan ->
          update_in(plan, ["tasks", Access.at(0)], &Map.put(&1, "specialist", "id-" <> long))
        end)

      assert {:ok, %{tasks: [first | _]}} =
               Planner.plan("build it", project, needle: script!(plan))

      first = Repo.preload(first, [:areas, :criteria])
      assert String.length(first.title) == 402
      assert [%{path: path}, _test] = Enum.sort_by(first.areas, & &1.path)
      assert String.length(path) == 407
      assert [%{command: command}] = first.criteria
      assert String.length(command) > 400
    end

    test "a repeated dependency id and a repeated area are written once", %{project: project} do
      tasks =
        Enum.map(1..8, fn
          1 ->
            task_json(1)

          2 ->
            task_json(2,
              dependencies: [1, 1],
              areas: ["lib/a.ex", " lib/a.ex", "lib/a.ex "],
              criteria: [%{"text" => "part 2 works", "command" => "mix test"}]
            )

          id ->
            task_json(id)
        end)

      assert {:ok, %{tasks: written}} =
               Planner.plan("build it", project, needle: script!(%{"tasks" => tasks}))

      second = Enum.at(written, 1)
      assert [_one] = second.dependencies
      assert [%{path: "lib/a.ex"}] = second.areas
    end

    test "an area that is a directory once trimmed is refused", %{project: project} do
      plan = plan_with_first(areas: ["lib/x/ "])

      assert {:error, {:directory_area, 1, "lib/x/ "}} =
               Planner.plan("build it", project, needle: script!(plan))

      assert count_tasks(project) == 0
    end

    test "an executed criterion without a command is refused, with the criterion named",
         %{project: project} do
      plan =
        plan_with_first(criteria: [%{"text" => "it runs", "level" => "executed"}])

      assert {:error, {:executed_without_command, 1, "it runs"}} =
               Planner.plan("build it", project, needle: script!(plan))

      assert count_tasks(project) == 0
    end

    test "a judged criterion needs the task's ## Rubric at plan time", %{project: project} do
      judged = [%{"text" => "the argument convinces", "level" => "judged"}]

      assert {:error, {:judged_without_rubric, 1}} =
               Planner.plan("deck", project,
                 needle: script!(plan_with_first(criteria: judged, context: "no rubric here"))
               )

      assert count_tasks(project) == 0

      with_rubric = "narrative

## Rubric
- presents the problem"

      assert {:ok, _} =
               Planner.plan("deck", project,
                 needle: script!(plan_with_first(criteria: judged, context: with_rubric))
               )
    end

    test "a ``` inside a task context does not truncate the plan", %{project: project} do
      context = "example:
```bash
mix test
```
and {braces} too"
      plan = plan_with_first(context: context)

      assert {:ok, %{tasks: [first | _]}} =
               Planner.plan("build it", project, needle: script!(plan))

      assert first.context == context
    end
  end

  describe "a refused plan goes back once and its cost is kept (FAB-407.12)" do
    defp cycle_plan do
      tasks =
        Enum.map(1..8, fn
          1 -> task_json(1, dependencies: [2])
          2 -> task_json(2, dependencies: [1])
          id -> task_json(id)
        end)

      %{"tasks" => tasks}
    end

    test "a dependency cycle goes back with its path; the corrected plan is written",
         %{project: project} do
      needle = two_answers(cycle_plan(), valid_plan(8))

      assert {:ok, %{tasks: tasks}} = Planner.plan("build it", project, needle: needle)
      assert length(tasks) == 8

      assert [_, second] = Fake.seen(needle)
      assert [_, %{role: :assistant}, %{role: :user, content: feedback}] = second.messages
      assert feedback =~ "cycle: 1 -> 2 -> 1"
    end

    test "the count and the range go back with a plan of the wrong size", %{project: project} do
      needle = two_answers(valid_plan(3), valid_plan(9))

      assert {:ok, _} = Planner.plan("build it", project, needle: needle)
      assert [_, second] = Fake.seen(needle)
      assert [_, _, %{content: feedback}] = second.messages
      assert feedback =~ "3 task(s)" and feedback =~ "8 to 12"
    end

    test "an unknown dependency and an invalid JSON go back as well", %{project: project} do
      tasks = [task_json(1, dependencies: [99]) | Enum.map(2..8, &task_json/1)]
      needle = two_answers(%{"tasks" => tasks}, valid_plan(8))
      assert {:ok, _} = Planner.plan("build it", project, needle: needle)
      assert [_, second] = Fake.seen(needle)
      assert List.last(second.messages).content =~ "task 1 depends on 99"

      {:ok, needle} =
        Fake.start(
          script: [
            Fake.response(blocks: [%{type: :text, text: "```json
{invalid
```"}]),
            Fake.response(blocks: [json_block(valid_plan(8))])
          ]
        )

      assert {:ok, _} = Planner.plan("build it again", project, needle: needle)
      assert [_, second] = Fake.seen(needle)
      assert List.last(second.messages).content =~ "does not parse"
    end

    test "a second refusal is the error, and BOTH paid responses count toward the ceiling",
         %{project: project} do
      assert {:error, {:dependency_cycle, [1, 2, 1]}} =
               Planner.plan("build it", project, needle: two_answers(cycle_plan(), cycle_plan()))

      assert [%{responses: 2, reason: reason}] =
               Repo.all(
                 from(r in Factory.Projects.PlanningRun, where: r.project_id == ^project.id)
               )

      assert reason =~ "dependency_cycle"
      both = History.planning_spent(project.id)
      assert both > 0.0

      # ONE refused response (a retry that never got an answer) costs half of the two.
      other = generic_project!()
      {:ok, one} = Fake.start(script: [Fake.response(blocks: [json_block(cycle_plan())])])
      assert {:error, {:dependency_cycle, _}} = Planner.plan("build it", other, needle: one)
      assert_in_delta both, 2 * History.planning_spent(other.id), 1.0e-9
      assert count_tasks(project) == 0
    end
  end

  describe "what a builder cannot produce goes back in the review round (FAB-305.9)" do
    @gates "_management/conception/quality-gates.json"

    defp answers!(maps) do
      {:ok, needle} =
        Fake.start(script: Enum.map(maps, &Fake.response(blocks: [json_block(&1)])))

      needle
    end

    # 8 independent tasks; task 5 gets `opts`: nothing else of the review applies.
    defp plan_with(opts) do
      %{"tasks" => Enum.map(1..8, &if(&1 == 5, do: task_json(5, opts), else: task_json(&1)))}
    end

    defp feedback(needle) do
      [_first, second] = Fake.seen(needle)
      second.messages |> List.last() |> Map.fetch!(:content)
    end

    test "a binary area goes back once and the answer without it is written",
         %{project: project} do
      binary =
        plan_with(areas: ["lib/example_5.ex", "test/example_5_test.exs", "assets/icon.png"])

      needle = answers!([binary, valid_plan(8)])

      assert {:ok, %{tasks: tasks, width_left: 0}} =
               Planner.plan("build", project, needle: needle)

      refute Enum.any?(
               tasks,
               &(&1.areas |> Enum.map(fn a -> a.path end) |> Enum.member?("assets/icon.png"))
             )

      text = feedback(needle)
      assert text =~ "some tasks ask for what a builder cannot produce"
      assert text =~ "- `assets/icon.png` (task 5) is a binary file"
      assert text =~ "have the task write the script that generates it"
    end

    test "an unapproved installer in the context goes back naming the approved ones",
         %{project: project} do
      poetry = plan_with(context: "run poetry add pytest first")
      needle = answers!([poetry, valid_plan(8)])

      assert {:ok, %{width_left: 0}} = Planner.plan("build", project, needle: needle)

      text = feedback(needle)
      assert text =~ "- task 5 names `poetry add`, which no builder can run"
      assert text =~ "the approved installers of Python are `uv sync`"
      assert text =~ "Declare the dependencies in the manifest and lockfile those read"
    end

    test "an approved installer and a text image are no finding", %{project: project} do
      fine =
        plan_with(
          context: "uv add textual",
          areas: ["lib/example_5.ex", "test/example_5_test.exs", "assets/logo.svg"]
        )

      needle = answers!([fine])

      assert {:ok, %{width_left: 0}} = Planner.plan("build", project, needle: needle)
      assert [_] = Fake.seen(needle)
    end

    test "h. a binary area the task's official scaffold produces is no finding (R-U15)",
         %{project: project} do
      scaffolded =
        plan_with(
          context: "start from `npx create-expo-app . --template blank`",
          areas: ["package.json", "test/example_5_test.exs", "assets/icon.png"]
        )

      needle = answers!([scaffolded])

      assert {:ok, %{width_left: 0}} = Planner.plan("build", project, needle: needle)
      assert [_] = Fake.seen(needle)
    end

    test "i. without the scaffold named, the binary area goes back offering it (R-U15)",
         %{project: project} do
      binary = plan_with(areas: ["package.json", "test/example_5_test.exs", "assets/icon.png"])
      needle = answers!([binary, valid_plan(8)])

      assert {:ok, %{width_left: 0}} = Planner.plan("build", project, needle: needle)

      assert feedback(needle) =~
               "Leave it out, have the task run the official scaffold that produces it and " <>
                 "name that command in the context, or have the task write the script that " <>
                 "generates it and name that command in a criterion."
    end

    test "a binary that a criterion generates with a script of the task is no finding",
         %{project: project} do
      generated =
        plan_with(
          areas: ["scripts/icons.mjs", "assets/icon.png"],
          criteria: [%{"text" => "icons exist", "command" => "node ./scripts/icons.mjs"}]
        )

      needle = answers!([generated])

      assert {:ok, %{width_left: 0}} = Planner.plan("build", project, needle: needle)
      assert [_] = Fake.seen(needle)
    end

    test "with a management finding it is ONE extra answer carrying both lines",
         %{project: project} do
      both =
        plan_with(
          areas: ["lib/example_5.ex", "test/example_5_test.exs", "assets/icon.png"],
          criteria: [%{"text" => "reads `#{@gates}`", "command" => "mix test"}]
        )

      needle = answers!([both, both])

      assert {:ok, %{width_left: 2}} = Planner.plan("build", project, needle: needle)
      assert length(Fake.seen(needle)) == 2

      text = feedback(needle)
      assert text =~ "needs `#{@gates}`"
      assert text =~ "- `assets/icon.png` (task 5) is a binary file"
    end

    test "the planner insisting is written as it came, without a loop", %{project: project} do
      same = plan_with(areas: ["lib/example_5.ex", "test/example_5_test.exs", "assets/ICON.PNG"])
      needle = answers!([same, same])

      assert {:ok, %{tasks: tasks, width_left: 1}} =
               Planner.plan("build", project, needle: needle)

      assert length(tasks) == 8
      assert length(Fake.seen(needle)) == 2
    end

    test "a replan with a binary area goes back in the replan's own review round",
         %{project: project} do
      original =
        %Task{}
        |> Task.changeset(%{
          project_id: project.id,
          code: "T-030",
          title: "icons",
          status: :blocked
        })
        |> Repo.insert!()

      substitute = fn areas ->
        %{"tasks" => [task_json(1), task_json(2, areas: areas)]}
      end

      needle =
        answers!([
          substitute.(["test/example_2_test.exs", "assets/icon.png"]),
          substitute.(["test/example_2_test.exs", "scripts/icon.mjs"])
        ])

      assert {:ok, %{tasks: [_, second]}} = Planner.replan(original, "stuck", needle: needle)
      assert "scripts/icon.mjs" in Enum.map(Repo.preload(second, :areas).areas, & &1.path)
      assert feedback(needle) =~ "- `assets/icon.png` (task 2) is a binary file"
    end
  end
end
