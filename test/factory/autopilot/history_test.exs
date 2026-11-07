defmodule Factory.Autopilot.HistoryTest do
  @moduledoc """
  The numbers `Factory.Budget` needs, read from the recorded usages: per-task cost of the
  `done` tasks and the redispatch check of a task against its own cap.
  """

  use Factory.DataCase, async: false

  alias Factory.Autopilot.History
  alias Factory.Autopilot.Server
  alias Factory.Projects.Project
  alias Factory.Tasks.Cycle
  alias Factory.Tasks.Dispatch
  alias Factory.Tasks.Task
  alias Factory.Tasks.Usage

  setup do
    project =
      %Project{}
      |> Project.changeset(%{
        name: "hist-#{System.unique_integer([:positive])}",
        path: "C:/tmp/h"
      })
      |> Repo.insert!()

    %{project: project}
  end

  defp task!(project, status, costs) do
    task =
      %Task{}
      |> Task.changeset(%{
        project_id: project.id,
        code: "T-#{System.unique_integer([:positive])}",
        title: "t",
        status: status
      })
      |> Repo.insert!()

    cycle =
      Repo.insert!(%Cycle{task_id: task.id, number: 1, role: "builder"})

    dispatch = Repo.insert!(%Dispatch{cycle_id: cycle.id, provider: "p", model: "m"})

    costs
    |> Enum.with_index(1)
    |> Enum.each(fn {cost, turn} ->
      Repo.insert!(%Usage{
        dispatch_id: dispatch.id,
        turn: turn,
        cost_usd: Decimal.from_float(cost)
      })
    end)

    task
  end

  defp planned!(task, cost) do
    cycle = Repo.insert!(%Cycle{task_id: task.id, number: 1, role: "plan"})
    dispatch = Repo.insert!(%Dispatch{cycle_id: cycle.id, provider: "p", model: "m"})

    Repo.insert!(%Usage{dispatch_id: dispatch.id, turn: 1, cost_usd: Decimal.from_float(cost)})
  end

  test "planning_spent sums the plan cycles and stays out of the task's own cost (FAB-407.8)",
       %{project: p} do
    first = task!(p, :done, [0.10])
    planned!(first, 0.40)

    assert_in_delta History.planning_spent(p.id), 0.40, 1.0e-9
    assert_in_delta History.task_spent(first.id), 0.10, 1.0e-9
    assert_in_delta hd(History.done_task_costs(p.id)), 0.10, 1.0e-9
    assert History.planning_spent(-1) == 0.0
  end

  test "done_task_costs sums the usages per done task and ignores the others", %{project: p} do
    task!(p, :done, [0.10, 0.20])
    task!(p, :done, [0.05])
    task!(p, :in_progress, [9.0])

    assert p.id |> History.done_task_costs() |> Enum.sort() |> Enum.map(&Float.round(&1, 2)) ==
             [0.05, 0.3]
  end

  test "task_spent is everything the task cost", %{project: p} do
    task = task!(p, :in_progress, [1.0, 2.5])

    assert History.task_spent(task.id) == 3.5
  end

  test "done_costs_of keeps only tasks that are done now", %{project: p} do
    done = task!(p, :done, [0.4])
    open = task!(p, :in_progress, [0.4])

    assert History.done_costs_of([{done.id, 0.4}, {open.id, 0.4}]) == [0.4]
  end

  describe "check_redispatch/1" do
    setup %{project: p} do
      dir = Path.join(System.tmp_dir!(), "hist-#{System.unique_integer([:positive])}")
      on_exit(fn -> File.rm_rf!(dir) end)

      {:ok, pid} = Server.start_link(project_id: p.id, dir: dir, name: Server.name(p.id))
      # Cap 100, no ready task: the autopilot stops itself on enable, so enable by hand state.
      :sys.replace_state(pid, fn st -> %{st | enabled?: true, spend_cap: 100.0, max_rounds: 5} end)

      %{pid: pid}
    end

    test "a task that already spent 10x the project's mean is not redispatched", %{project: p} do
      task!(p, :done, [0.33])
      heavy = task!(p, :in_progress, [3.4])

      assert History.check_redispatch(heavy) == {:stop, :task_budget}
    end

    test "redispatch_cap/1 is the cap the check uses: min(fraction, 10x mean)", %{project: p} do
      task = task!(p, :in_progress, [1.0])
      assert History.redispatch_cap(task) == 30.0

      task!(p, :done, [0.33])
      assert_in_delta History.redispatch_cap(task), 3.3, 0.0001
    end

    test "a task below 10x the mean may go again", %{project: p} do
      task!(p, :done, [0.33])
      light = task!(p, :in_progress, [1.0])

      assert History.check_redispatch(light) == :ok
    end

    test "without history, only the fraction of the cap applies", %{project: p} do
      assert p |> task!(:in_progress, [29.0]) |> History.check_redispatch() == :ok

      assert p |> task!(:in_progress, [31.0]) |> History.check_redispatch() ==
               {:stop, :task_budget}
    end
  end

  test "without an enabled autopilot nothing is checked", %{project: p} do
    assert p |> task!(:in_progress, [500.0]) |> History.check_redispatch() == :ok
  end
end
