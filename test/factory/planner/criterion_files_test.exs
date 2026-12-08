defmodule Factory.Planner.CriterionFilesTest do
  @moduledoc """
  FAB-407.13 (R-A9): a criterion whose command names a project file that does not exist yet is
  accepted only when that file is in the `areas` of its own task or of a task it depends on
  (transitively). A builder writes only its own `areas`, so a criterion that runs a file a LATER
  task creates fails until that task runs - the defect of plan p4 in the R-M2 measurement (the
  criteria of T-003/5/6/7 ran test files only T-008 created). The plan is refused with the task,
  the criterion and the file.
  """

  use Factory.DataCase, async: true

  import Ecto.Query, only: [from: 2]

  alias Factory.Planner
  alias Factory.Planner.CriterionFiles
  alias Factory.Projects.Project
  alias Factory.Provider.Fake
  alias Factory.Tasks.Task

  doctest CriterionFiles

  setup do
    root = Path.join(System.tmp_dir!(), "criterion-files-#{System.unique_integer([:positive])}")
    File.mkdir_p!(root)
    File.mkdir_p!(Path.join(root, "_management"))
    File.write!(Path.join(root, "_management/ci.json"), "{}")
    on_exit(fn -> File.rm_rf(root) end)

    project =
      %Project{}
      |> Project.changeset(%{name: "cf-#{System.unique_integer([:positive])}", path: root})
      |> Repo.insert!()

    %{project: project, root: root}
  end

  defp task_json(id, opts \\ []) do
    %{
      "id" => id,
      "title" => "task #{id}",
      "goal" => "part #{id} exists",
      "context" => "c",
      "areas" => Keyword.get(opts, :areas, ["lib/part_#{id}.js", "test/part_#{id}.test.js"]),
      "criteria" => [
        %{
          "text" => "part #{id} passes",
          "command" => Keyword.get(opts, :command, "node --test test/part_#{id}.test.js")
        }
      ],
      "dependencies" => Keyword.get(opts, :dependencies, []),
      "reads" => []
    }
  end

  # The shape of p4: task 3 runs `test/pages.test.js`, which belongs to task 8, and task 8
  # depends on task 3 (it tests what 3 builds).
  defp p4(opts \\ []) do
    three =
      task_json(3,
        command: "node --test test/pages.test.js",
        dependencies: Keyword.get(opts, :three_dependencies, [1])
      )

    eight =
      task_json(8,
        areas: ["test/pages.test.js", "test/styles.test.js"],
        command: "node --test test/styles.test.js",
        dependencies: Keyword.get(opts, :eight_dependencies, [1, 2, 3])
      )

    %{"tasks" => [task_json(1), task_json(2), three] ++ Enum.map(4..7, &task_json/1) ++ [eight]}
  end

  defp answer(map) do
    Fake.response(blocks: [%{type: :text, text: "```json\n#{Jason.encode!(map)}\n```"}])
  end

  defp plan(project, maps) do
    {:ok, needle} = Fake.start(script: Enum.map(maps, &answer/1))
    {Planner.plan("Plan it.", project, needle: needle, width_review: false), needle}
  end

  defp count_tasks(project),
    do: Repo.aggregate(from(t in Task, where: t.project_id == ^project.id), :count)

  describe "Planner.plan/3" do
    test "the p4 defect goes back once with the task, the criterion and the file, then is refused",
         %{project: project} do
      {result, needle} = plan(project, [p4(), p4()])

      assert {:error, {:criterion_files_not_owned, [refusal]}} = result

      assert refusal == %{
               task: 3,
               criterion: "part 3 passes",
               file: "test/pages.test.js",
               owner: 8
             }

      assert Planner.refusal?(elem(result, 1))
      assert count_tasks(project) == 0

      [_first, second] = Fake.seen(needle)
      retry = second.messages |> List.last() |> Map.fetch!(:content)
      assert retry =~ "task 3"
      assert retry =~ "part 3 passes"
      assert retry =~ "`test/pages.test.js`"
      assert retry =~ "task 8"
    end

    test "the same plan with task 8 before task 3 (a declared dependency) is written",
         %{project: project} do
      fixed = p4(three_dependencies: [1, 8], eight_dependencies: [1, 2])

      assert {{:ok, %{tasks: tasks}}, _needle} = plan(project, [fixed])
      assert length(tasks) == 8
    end

    test "a TRANSITIVE dependency owns the file too", %{project: project} do
      # 3 -> 2 -> 8: task 3 reaches task 8 through task 2.
      plan = p4(three_dependencies: [2], eight_dependencies: [1])

      plan =
        update_in(plan["tasks"], fn tasks ->
          Enum.map(tasks, &if(&1["id"] == 2, do: Map.put(&1, "dependencies", [8]), else: &1))
        end)

      assert {{:ok, _written}, _needle} = plan(project, [plan])
    end

    test "the file in the task's own areas is written", %{project: project} do
      plan = p4()

      plan =
        update_in(plan["tasks"], fn tasks ->
          Enum.map(tasks, fn
            %{"id" => 3} = t -> Map.put(t, "areas", ["lib/part_3.js", "test/pages.test.js"])
            %{"id" => 8} = t -> Map.put(t, "areas", ["test/styles.test.js"])
            t -> t
          end)
        end)

      assert {{:ok, _written}, _needle} = plan(project, [plan])
    end

    test "a file that already exists in the tree needs no owner", %{project: project, root: root} do
      File.mkdir_p!(Path.join(root, "test"))
      File.write!(Path.join(root, "test/pages.test.js"), "")

      assert {{:ok, _written}, _needle} = plan(project, [p4(), p4()])
    end
  end

  describe "CriterionFiles.unowned/2" do
    test "a file in no task's areas is reported with no owner", %{root: root} do
      tasks = [task_json(1, command: "node --test test/nobody.test.js")]

      assert [%{task: 1, file: "test/nobody.test.js", owner: nil}] =
               CriterionFiles.unowned(tasks, root)
    end

    test "reads the file out of a runner's arguments and leaves the rest alone", %{root: root} do
      commands = [
        "mix test test/part_1.test.js:12",
        "uv run pytest test/part_1.test.js::test_one -q",
        "node --test ./test/part_1.test.js",
        "npx @playwright/test test",
        "python -m http.server",
        "python -m unittest tests.test_x",
        "go test ./...",
        "npm run test:unit",
        "npx vitest --config=vitest.config.ts",
        "node --test test/*.test.js",
        "curl http://localhost:4000/index.html",
        "node _management/simulated_users/driver.mjs replay P1-U1"
      ]

      for command <- commands do
        tasks = [task_json(1, command: command)]
        assert CriterionFiles.unowned(tasks, root) == [], command
      end
    end

    test "the program itself is not read as a project file", %{root: root} do
      tasks = [task_json(1, command: "bin/run.sh test/part_1.test.js")]
      assert CriterionFiles.unowned(tasks, root) == []
    end

    test "a criterion without a command is never checked", %{root: root} do
      tasks = [
        put_in(task_json(1)["criteria"], [%{"text" => "looks right", "level" => "inspected"}])
      ]

      assert CriterionFiles.unowned(tasks, root) == []
    end

    test "without a tree to look at, nothing is refused" do
      assert CriterionFiles.unowned([task_json(1, command: "node x/y.js")], nil) == []
    end
  end

  test "the doctrines say a criterion's file belongs to the task or to one before it" do
    for path <- ["planner.md", "generic/planner.md"] do
      text = [:code.priv_dir(:factory), "doctrine", path] |> Path.join() |> File.read!()
      assert text =~ "file a criterion runs", path
    end
  end
end
