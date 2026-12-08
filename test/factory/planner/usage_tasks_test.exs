defmodule Factory.Planner.UsageTasksTest do
  @moduledoc """
  FAB-705.4 (R-E4d): with `usage_tasks: true` (simulated users on, an interface phase) the plan
  of the phase carries ONE task that writes `_management/simulated_users/tasks.json` with 3 to 5
  replay criteria, reading the screens and cited by a milestone; otherwise it is refused, once
  back to the planner and then for good. The replay criteria are marked `needs_app`.
  """

  use Factory.DataCase, async: true

  import Ecto.Query, only: [from: 2]

  alias Factory.Planner
  alias Factory.Projects.Project
  alias Factory.Provider.Fake
  alias Factory.SimulatedUsers
  alias Factory.Tasks.Criterion
  alias Factory.Tasks.Task

  @tasks_file "_management/simulated_users/tasks.json"

  setup do
    root = Path.join(System.tmp_dir!(), "usage-#{System.unique_integer([:positive])}")
    File.mkdir_p!(root)
    File.mkdir_p!(Path.join(root, "_management"))
    File.write!(Path.join(root, "_management/ci.json"), "{}")
    on_exit(fn -> File.rm_rf(root) end)

    project =
      %Project{}
      |> Project.changeset(%{name: "usage-#{System.unique_integer([:positive])}", path: root})
      |> Repo.insert!()

    %{project: project}
  end

  defp task_json(id) do
    %{
      "id" => id,
      "title" => "task #{id}",
      "goal" => "screen #{id} exists",
      "context" => "c",
      "areas" => ["lib/screen_#{id}.ex", "test/screen_#{id}_test.exs"],
      "criteria" => [%{"text" => "works", "command" => "mix test test/screen_#{id}_test.exs"}],
      "dependencies" => [],
      "reads" => []
    }
  end

  defp usage_task(opts \\ []) do
    ids = Keyword.get(opts, :ids, ["P1-U1", "P1-U2", "P1-U3"])

    %{
      "id" => Keyword.get(opts, :id, 9),
      "title" => "usage tasks of P1",
      "goal" => "the reference paths of P1 exist",
      "context" => "format of tasks.json",
      "areas" => [@tasks_file],
      "criteria" =>
        Enum.map(
          ids,
          &%{
            "text" => "#{&1} replays",
            "command" => SimulatedUsers.replay_command(&1, Keyword.get(opts, :driver, :page))
          }
        ),
      "dependencies" => Keyword.get(opts, :dependencies, [1]),
      "reads" => Keyword.get(opts, :reads, ["lib/screen_1.ex"])
    }
  end

  defp plan(extra, milestone_tasks \\ [1, 9]) do
    tasks = Enum.map(1..8, &task_json/1) ++ extra

    %{
      "tasks" => tasks,
      "phases" => [
        %{
          "version" => "P1",
          "title" => "phase P1",
          "milestones" => Enum.map(milestone_tasks, &%{"title" => "m #{&1}", "task" => &1})
        }
      ]
    }
  end

  defp answer(map) do
    Fake.response(blocks: [%{type: :text, text: "```json\n#{Jason.encode!(map)}\n```"}])
  end

  defp script(maps) do
    {:ok, needle} = Fake.start(script: Enum.map(maps, &answer/1))
    needle
  end

  defp plan_phase(project, maps, opts \\ [usage_tasks: true]) do
    needle = script(maps)

    result =
      Planner.plan("Plan phase P1.", project, [needle: needle, require_phase: "P1"] ++ opts)

    {result, needle}
  end

  defp count_tasks(project),
    do: Repo.aggregate(from(t in Task, where: t.project_id == ^project.id), :count)

  # Refused on both answers: the reason, with nothing written.
  defp refused(project, extra, milestone_tasks \\ [1, 9]) do
    {result, _needle} =
      plan_phase(project, [plan(extra, milestone_tasks), plan(extra, milestone_tasks)])

    assert count_tasks(project) == 0
    {:error, {:usage_tasks_invalid, "P1", reason}} = result
    reason
  end

  test "a plan without the usage task goes back once with the reason, then is refused",
       %{project: project} do
    {result, needle} = plan_phase(project, [plan([], [1]), plan([], [1])])

    assert {:error, {:usage_tasks_invalid, "P1", :missing}} = result
    assert Planner.refusal?(elem(result, 1))
    assert count_tasks(project) == 0

    [_first, second] = Fake.seen(needle)
    retry = second.messages |> List.last() |> Map.fetch!(:content)
    assert retry =~ @tasks_file
    assert retry =~ "driver.mjs replay"
  end

  test "a plan with the usage task is written and its replays need the app",
       %{project: project} do
    {result, _needle} = plan_phase(project, [plan([usage_task()])])

    assert {:ok, _} = result

    replays =
      Repo.all(
        from(c in Criterion,
          join: t in Task,
          on: t.id == c.task_id,
          where: t.project_id == ^project.id and like(c.command, "%driver.mjs replay%")
        )
      )

    assert length(replays) == 3
    assert Enum.all?(replays, & &1.needs_app)

    others =
      Repo.all(
        from(c in Criterion,
          join: t in Task,
          on: t.id == c.task_id,
          where: t.project_id == ^project.id and like(c.command, "mix test%")
        )
      )

    refute Enum.any?(others, & &1.needs_app)
  end

  test "2 replays are too few", %{project: project} do
    assert refused(project, [usage_task(ids: ["P1-U1", "P1-U2"])]) == {:count, 2}
  end

  test "6 replays are too many", %{project: project} do
    ids = Enum.map(1..6, &"P1-U#{&1}")
    assert refused(project, [usage_task(ids: ids)]) == {:count, 6}
  end

  test "an id without the version prefix", %{project: project} do
    assert refused(project, [usage_task(ids: ["U1", "P1-U2", "P1-U3"])]) == {:id, "U1"}
  end

  test "a repeated id", %{project: project} do
    ids = ["P1-U1", "P1-U2", "P1-U1"]
    assert refused(project, [usage_task(ids: ids)]) == {:duplicate_id, "P1-U1"}
  end

  test "a usage task that reads nothing and depends on nothing", %{project: project} do
    assert refused(project, [usage_task(dependencies: [], reads: [])]) == :reads_nothing
  end

  test "a usage task no milestone cites", %{project: project} do
    assert refused(project, [usage_task()], [1]) == :not_a_milestone
  end

  test "two tasks with the tasks.json area", %{project: project} do
    second = usage_task(id: 10, dependencies: [9], reads: [])
    assert refused(project, [usage_task(), second]) == :several
  end

  describe "a terminal program (FAB-705.9)" do
    @terminal [usage_tasks: true, surface: :terminal]

    test "its replays are the terminal driver's, accepted without the app", %{project: project} do
      {result, _needle} = plan_phase(project, [plan([usage_task(driver: :terminal)])], @terminal)

      assert {:ok, _} = result

      replays =
        Repo.all(
          from(c in Criterion,
            join: t in Task,
            on: t.id == c.task_id,
            where: t.project_id == ^project.id and like(c.command, "%terminal.py replay%")
          )
        )

      assert length(replays) == 3
      refute Enum.any?(replays, & &1.needs_app)
    end

    test "a page replay in a terminal plan is refused, naming the driver", %{project: project} do
      {result, needle} =
        plan_phase(project, [plan([usage_task()]), plan([usage_task()])], @terminal)

      assert {:error, {:usage_tasks_invalid, "P1", {:driver, "P1-U1", :terminal}}} = result
      assert count_tasks(project) == 0

      [_first, second] = Fake.seen(needle)
      retry = second.messages |> List.last() |> Map.fetch!(:content)
      assert retry =~ "terminal driver"
      assert retry =~ SimulatedUsers.replay_command("P1-U<n>", :terminal)
    end

    test "a terminal replay in a page plan is refused", %{project: project} do
      assert refused(project, [usage_task(driver: :terminal)]) == {:driver, "P1-U1", :page}
    end

    # FAB-705.10: the real window takes the keyboard; it runs at the milestone, never in a task.
    test "a real-window replay in a terminal plan is refused: it only runs at the milestone",
         %{project: project} do
      window = SimulatedUsers.replay_command(["P1-U1", "P1-U2"], :window)

      task =
        Map.update!(
          usage_task(driver: :terminal),
          "criteria",
          &(&1 ++ [%{"text" => "in a real window", "command" => window}])
        )

      {result, needle} = plan_phase(project, [plan([task]), plan([task])], @terminal)

      assert {:error, {:usage_tasks_invalid, "P1", {:driver, ^window, :terminal}}} = result
      assert count_tasks(project) == 0

      [_first, second] = Fake.seen(needle)
      retry = second.messages |> List.last() |> Map.fetch!(:content)
      assert retry =~ "only runs at the milestone"
    end
  end

  test "without usage_tasks a plan without the usage task is written", %{project: project} do
    {result, _needle} = plan_phase(project, [plan([], [1])], [])

    assert {:ok, _} = result
    assert count_tasks(project) == 8
  end
end
