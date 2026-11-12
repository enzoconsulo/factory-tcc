defmodule Factory.Conception.UsageTasksPlanTest do
  @moduledoc """
  FAB-705.4 (R-E4d): with the simulated users on, planning an interface phase asks for the task
  that writes the usage tasks (`<usage-tasks>`, with the roadmap's `quality.flows`), requires it
  in the plan and installs `driver.mjs` in the project. Off, or a phase without interface: the
  request, the options and the disk are those of before.

  `async: false`: the test changes the application env.
  """

  use Factory.DataCase, async: false

  alias Factory.Conception
  alias Factory.Conception.Phases
  alias Factory.Projects.Project
  alias Factory.Provider.Fake
  alias Factory.SimulatedUsers

  @tasks_file "_management/simulated_users/tasks.json"

  setup do
    previous = Application.get_env(:factory, :simulated_users)

    on_exit(fn ->
      if previous,
        do: Application.put_env(:factory, :simulated_users, previous),
        else: Application.delete_env(:factory, :simulated_users)
    end)

    root = Path.join(System.tmp_dir!(), "usageplan-#{System.unique_integer([:positive])}")
    File.mkdir_p!(root)
    on_exit(fn -> File.rm_rf(root) end)
    %{root: root}
  end

  defp project!(root, interface?) do
    project =
      %Project{}
      |> Project.changeset(%{
        name: "usageplan-#{System.unique_integer([:positive])}",
        path: root,
        conception_state: "awaiting_approval"
      })
      |> Repo.insert!()

    dir = Conception.directory(project)
    File.mkdir_p!(dir)

    phase = %{
      "id" => "P1",
      "title" => "phase P1",
      "objective" => "the board works",
      "deliverables" => ["board"],
      "milestone" => %{"criterion" => "P1 works", "command" => "mix test test/x_test.exs"},
      "planned_tasks" => Enum.map(1..8, &"task #{&1}"),
      "depends_on" => []
    }

    phase = if interface?, do: Map.put(phase, "interface", true), else: phase

    roadmap = %{
      "phases" => [phase],
      "quality" => %{
        "performance" => %{"metric" => "lcp_ms", "limit" => 2500},
        "flows" => ["FLOW-ONE: create a board", "FLOW-TWO: move a card"]
      }
    }

    File.write!(Path.join(dir, "roadmap.json"), Jason.encode!(roadmap))
    {:ok, approved} = Conception.approve(project)
    approved
  end

  defp task_json(id) do
    %{
      "id" => id,
      "title" => "task #{id}",
      "goal" => "part #{id}",
      "context" => "c",
      "areas" => ["lib/p1_#{id}.ex", "test/x_#{id}_test.exs"],
      "criteria" => [%{"text" => "ok", "command" => "mix test test/x_#{id}_test.exs"}],
      "dependencies" => [],
      "reads" => []
    }
  end

  defp usage_task do
    %{
      "id" => 9,
      "title" => "usage tasks",
      "goal" => "the reference paths exist",
      "context" => "c",
      "areas" => [@tasks_file],
      "criteria" =>
        for(
          n <- 1..3,
          do: %{"text" => "U#{n}", "command" => SimulatedUsers.replay_command("P1-U#{n}")}
        ),
      "dependencies" => [1],
      "reads" => ["lib/p1_1.ex"]
    }
  end

  defp answer(extra, milestones) do
    plan = %{
      "tasks" => Enum.map(1..8, &task_json/1) ++ extra,
      "phases" => [
        %{
          "version" => "P1",
          "title" => "phase P1",
          "milestones" => Enum.map(milestones, &%{"title" => "m", "task" => &1})
        }
      ]
    }

    Fake.response(blocks: [%{type: :text, text: "```json\n#{Jason.encode!(plan)}\n```"}])
  end

  defp script(list) do
    {:ok, needle} = Fake.start(script: list)
    needle
  end

  defp first_message(needle) do
    [first | _] = Fake.seen(needle)
    first.messages |> List.first() |> Map.fetch!(:content)
  end

  defp driver(root), do: Path.join([root, "_management", "simulated_users", "driver.mjs"])

  test "on, an interface phase asks for the usage task and installs the driver", %{root: root} do
    Application.put_env(:factory, :simulated_users, %{enabled: true})
    project = project!(root, true)
    needle = script([answer([usage_task()], [1, 9])])

    assert {:ok, %{phase: "P1"}} = Phases.plan_phase(project, "P1", needle: needle)

    message = first_message(needle)
    assert message =~ "<usage-tasks>"
    assert message =~ "FLOW-ONE: create a board"
    assert message =~ "FLOW-TWO: move a card"
    assert message =~ "node _management/simulated_users/driver.mjs replay P1-U"
    assert File.regular?(driver(root))
  end

  test "on, an interface plan without the usage task is refused", %{root: root} do
    Application.put_env(:factory, :simulated_users, %{enabled: true})
    project = project!(root, true)
    needle = script([answer([], [1]), answer([], [1])])

    assert {:error, {:usage_tasks_invalid, "P1", :missing}} =
             Phases.plan_phase(project, "P1", needle: needle)

    refute File.exists?(driver(root))
  end

  test "off, the request has no usage tasks and the plan without one is written",
       %{root: root} do
    Application.put_env(:factory, :simulated_users, %{enabled: false})
    project = project!(root, true)
    needle = script([answer([], [1])])

    assert {:ok, %{phase: "P1"}} = Phases.plan_phase(project, "P1", needle: needle)
    refute first_message(needle) =~ "<usage-tasks>"
    refute File.exists?(driver(root))
  end

  test "on, a phase without interface is planned as before", %{root: root} do
    Application.put_env(:factory, :simulated_users, %{enabled: true})
    project = project!(root, false)
    needle = script([answer([], [1])])

    assert {:ok, %{phase: "P1"}} = Phases.plan_phase(project, "P1", needle: needle)
    refute first_message(needle) =~ "<usage-tasks>"
    refute File.exists?(driver(root))
  end
end
