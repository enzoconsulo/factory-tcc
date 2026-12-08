defmodule Factory.Planner.ManagementFilesTest do
  @moduledoc """
  FAB-407.25 (R-Z14): a criterion that needs a file under `_management/` that is not in the
  project when the plan is made, and that no task writes, can never pass: the factory writes
  those files itself, later (`_management/conception/quality-gates.json` only before the
  milestone). The R-Z5 measurement's T-011 had one; it was refused as an unprovable criterion
  and replanned into three. The plan review sends it back, in its one extra answer.
  """

  use Factory.DataCase, async: true

  alias Factory.Planner
  alias Factory.Planner.ManagementFiles
  alias Factory.Projects.Project
  alias Factory.Provider.Fake
  alias Factory.SimulatedUsers
  alias Factory.Tasks.Task

  doctest ManagementFiles

  @gates "_management/conception/quality-gates.json"

  setup do
    root = Path.join(System.tmp_dir!(), "management-files-#{System.unique_integer([:positive])}")
    File.mkdir_p!(root)
    File.mkdir_p!(Path.join(root, "_management"))
    File.write!(Path.join(root, "_management/ci.json"), "{}")
    on_exit(fn -> File.rm_rf(root) end)

    project =
      %Project{}
      |> Project.changeset(%{name: "mf-#{System.unique_integer([:positive])}", path: root})
      |> Repo.insert!()

    %{project: project, root: root}
  end

  defp task_json(id, opts) do
    %{
      "id" => id,
      "title" => "task #{id}",
      "goal" => "part #{id} exists",
      "context" => "c",
      "areas" => Keyword.get(opts, :areas, ["lib/part_#{id}.js", "test/part_#{id}.test.js"]),
      "criteria" =>
        [%{"text" => "part #{id} passes", "command" => "node --test test/part_#{id}.test.js"}] ++
          Keyword.get(opts, :criteria, []),
      "dependencies" => Keyword.get(opts, :dependencies, []),
      "reads" => []
    }
  end

  # 8 independent tasks over disjoint files: nothing else of the review applies to it.
  defp plan_citing(criterion, opts \\ []) do
    chain? = Keyword.get(opts, :chain, false)

    tasks =
      for id <- 1..8 do
        deps = if chain? and id > 1, do: [id - 1], else: []
        extra = if id == 5 and criterion != nil, do: [criterion], else: []
        task_json(id, criteria: extra, dependencies: deps)
      end

    %{"tasks" => tasks}
  end

  defp gates_criterion,
    do: %{"text" => "the gates read `#{@gates}`.", "command" => "npm run gate:contrast"}

  defp answer(map) do
    Fake.response(blocks: [%{type: :text, text: "```json\n#{Jason.encode!(map)}\n```"}])
  end

  defp plan(project, maps) do
    {:ok, needle} = Fake.start(script: Enum.map(maps, &answer/1))
    {Planner.plan("Plan it.", project, needle: needle), needle}
  end

  defp feedback(needle) do
    [_first, second] = Fake.seen(needle)
    second.messages |> List.last() |> Map.fetch!(:content)
  end

  describe "the plan review" do
    test "a criterion that needs an absent management file goes back once, naming it",
         %{project: project} do
      {result, needle} = plan(project, [plan_citing(gates_criterion()), plan_citing(nil)])

      assert {:ok, %{tasks: tasks, width_left: 0}} = result
      assert length(tasks) == 8

      text = feedback(needle)
      assert text =~ "criterion 2 of task 5 needs `#{@gates}`"
      assert text =~ "which no task writes and the factory only writes later"
      assert text =~ "prove it with an example file inside the areas of task 5"
    end

    test "the second time the plan goes on as it came", %{project: project} do
      same = plan_citing(gates_criterion())
      {result, needle} = plan(project, [same, same])

      assert {:ok, %{tasks: tasks, width_left: 1}} = result
      assert length(tasks) == 8
      assert length(Fake.seen(needle)) == 2
    end

    test "the same plan with the file present costs one call", %{project: project, root: root} do
      File.mkdir_p!(Path.join(root, "_management/conception"))
      File.write!(Path.join(root, @gates), "{}")

      {result, needle} = plan(project, [plan_citing(gates_criterion())])

      assert {:ok, %{width_left: 0}} = result
      assert [_] = Fake.seen(needle)
    end

    test "a plan that cites a present DESIGN.md costs one call", %{project: project, root: root} do
      File.mkdir_p!(Path.join(root, "_management"))
      File.write!(Path.join(root, "_management/DESIGN.md"), "# design")
      design = %{"text" => "the screen follows _management/DESIGN.md."}

      {result, needle} = plan(project, [plan_citing(design)])

      assert {:ok, %{width_left: 0}} = result
      assert [_] = Fake.seen(needle)
    end

    test "with another finding of the review it is ONE extra answer carrying both",
         %{project: project} do
      chained = plan_citing(gates_criterion(), chain: true)
      {result, needle} = plan(project, [chained, chained])

      assert {:ok, %{tasks: [_, _, _, _, _, _, _, _]}} = result
      assert length(Fake.seen(needle)) == 2

      text = feedback(needle)
      assert text =~ "NARROW"
      assert text =~ "criterion 2 of task 5 needs `#{@gates}`"
    end
  end

  describe "ManagementFiles.unwritten/3" do
    test "an absent management file is a finding with the task and the criterion number",
         %{root: root} do
      tasks = [task_json(1, criteria: [gates_criterion()])]

      assert ManagementFiles.unwritten(tasks, tasks, root) == [
               %{task: 1, criterion: 2, path: @gates}
             ]
    end

    test "a file some task writes, the one the factory installs before the build, or a bare " <>
           "`_management/` is no finding",
         %{root: root} do
      ci = %{"text" => "the stage is in _management/ci.json", "command" => "node check.mjs"}

      replay = %{
        "text" => "replays U1",
        "command" => "node _management/simulated_users/driver.mjs replay 1-U1"
      }

      terminal = %{
        "text" => "replays U2 in a console",
        "command" => "uv run --script _management/simulated_users/terminal.py replay 1-U2"
      }

      bare = %{"text" => "formatters ignore `_management/`."}
      owner = task_json(1, areas: ["_management/ci.json"])
      tasks = [owner, task_json(2, criteria: [ci, replay, terminal, bare])]

      assert ManagementFiles.unwritten(tasks, tasks, root) == []
    end

    test "a live task of the project that writes the file counts too", %{root: root} do
      tasks = [task_json(1, criteria: [gates_criterion()])]
      live = %{"id" => "T-004", "areas" => [@gates], "reads" => [], "dependencies" => []}

      assert ManagementFiles.unwritten(tasks, tasks ++ [live], root) == []
    end

    test "without a tree to look at, nothing is a finding" do
      tasks = [task_json(1, criteria: [gates_criterion()])]
      assert ManagementFiles.unwritten(tasks, tasks, nil) == []
    end
  end

  # R-U41: the replay drivers are put back by the factory before every replay, so a task that
  # owns one has its work undone at the milestone (T-012a of the R-U34 measurement).
  describe "an installed driver in the areas" do
    @driver "_management/simulated_users/driver.mjs"

    defp plan_owning(area, criterion \\ nil) do
      %{"tasks" => tasks} = plan_citing(criterion)
      %{"tasks" => List.update_at(tasks, 4, &%{&1 | "areas" => &1["areas"] ++ [area]})}
    end

    defp installs_line(task, path),
      do:
        "task #{task}: the factory installs `#{path}` and writes it again before every replay: " <>
          "no task owns it. What the driver cannot do is not fixed in the project: write the " <>
          "entry with the actions the driver knows, or leave the task blocked with that reason."

    test "a: refuses the plan, naming the task and the file", %{project: project} do
      bad = plan_owning(@driver)
      {result, needle} = plan(project, [bad, bad])

      assert {:error, {:installed_area, [%{task: 5, path: @driver}]}} = result
      assert feedback(needle) =~ installs_line(5, @driver)
    end

    test "b: refuses a replanning of two tasks, one owning the driver", %{project: project} do
      original =
        %Task{}
        |> Task.changeset(%{
          project_id: project.id,
          code: "T-012",
          title: "too big",
          status: :blocked,
          attempts: 3
        })
        |> Repo.insert!()

      owner =
        task_json("T-012a", areas: ["lib/part_T-012a.js", "test/part_T-012a.test.js", @driver])

      other = task_json("T-012b", dependencies: ["T-012a"])
      bad = %{"tasks" => [owner, other]}
      {:ok, needle} = Fake.start(script: [answer(bad), answer(bad)])

      assert {:error, {:installed_area, [%{task: "T-012a", path: @driver}]}} =
               Planner.replan(original, "stuck", needle: needle)

      assert feedback(needle) =~ installs_line("T-012a", @driver)
    end

    test "c: the directory of the drivers is refused, the usage script is not",
         %{project: project} do
      dir = plan_owning("_management/simulated_users")
      assert {{:error, {:installed_area, [_, _, _]}}, _} = plan(project, [dir, dir])

      script = plan_owning("_management/simulated_users/tasks.json")
      assert {{:ok, %{width_left: 0}}, needle} = plan(project, [script])
      assert [_] = Fake.seen(needle)
    end

    test "d: every driver the factory installs is refused, terminal.py and window.py too",
         %{project: project} do
      assert "_management/simulated_users/terminal.py" in ManagementFiles.installed()
      assert "_management/simulated_users/window.py" in ManagementFiles.installed()

      for path <- ManagementFiles.installed() do
        bad = plan_owning(path)

        assert {{:error, {:installed_area, [%{task: 5, path: ^path}]}}, _} =
                 plan(project, [bad, bad])
      end

      assert length(ManagementFiles.installed()) ==
               length(
                 for d <- [:page, :terminal, :window], do: SimulatedUsers.replay_command("", d)
               )
    end

    test "e: with a refused command it is one answer carrying both", %{project: project} do
      refused = %{"text" => "runs both", "command" => "npm test && npm run lint"}
      bad = plan_owning(@driver, refused)
      {result, needle} = plan(project, [bad, bad])

      assert {:error, {:several, [{:criteria_refused, _}, {:installed_area, _}]}} = result

      text = feedback(needle)
      assert text =~ "for 2 reasons"
      assert text =~ installs_line(5, @driver)
      assert text =~ "`npm test && npm run lint` refused"
    end
  end

  test "the planner doctrine says a criterion never depends on a management file not there yet" do
    text = [:code.priv_dir(:factory), "doctrine", "planner.md"] |> Path.join() |> File.read!()
    assert text =~ "never depends on a `_management/` file that does not exist yet"
  end
end
