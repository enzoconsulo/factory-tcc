defmodule Factory.Tasks.HistoryTest do
  use Factory.DataCase, async: true

  alias Factory.Projects.Project
  alias Factory.Queue.Worker
  alias Factory.Tasks.Cycle
  alias Factory.Tasks.Dispatch
  alias Factory.Tasks.History
  alias Factory.Tasks.Task, as: TaskSchema
  alias Factory.Tasks.Usage

  defp insert!(module, attrs), do: Repo.insert!(module.changeset(struct(module), attrs))

  defp task!(project \\ nil, code \\ "T-001") do
    n = System.unique_integer([:positive])
    project = project || insert!(Project, %{name: "Project #{n}", path: "projects/p#{n}"})
    insert!(TaskSchema, %{project_id: project.id, code: code, title: "Task #{code}"})
  end

  defp dispatch!(task, role, number, outcome, minute, cost) do
    cycle = insert!(Cycle, %{task_id: task.id, number: number, role: role, outcome: outcome})
    started_at = minute && DateTime.add(~U[2026-12-01 10:00:00Z], minute, :minute)

    dispatch =
      insert!(Dispatch, %{
        cycle_id: cycle.id,
        provider: "fake",
        model: "sonnet-5",
        outcome: outcome,
        started_at: started_at,
        finished_at: started_at && DateTime.add(started_at, 60, :second)
      })

    insert!(Usage, %{dispatch_id: dispatch.id, turn: 1, cost_usd: cost})
    insert!(Usage, %{dispatch_id: dispatch.id, turn: 2, cost_usd: cost})
  end

  defp executing!(task, role) do
    task.id
    |> Worker.new_job(role)
    |> Ecto.Changeset.change(state: "executing", attempted_at: DateTime.utc_now())
    |> Repo.insert!()
  end

  test "recent/2: oldest first, limited, with the cost of every turn and whether it passed" do
    task = task!()
    dispatch!(task, "plan", 1, nil, nil, "0.10")
    dispatch!(task, "builder", 1, "end_turn", 0, "0.25")
    dispatch!(task, "verifier", 1, "criterion_failed", 1, "0")
    dispatch!(task, "reviewer", 1, "approved", 2, "0.50")
    dispatch!(task!(), "builder", 1, "end_turn", 3, "9")

    assert [plan, built, failed, approved] = History.recent(task.project_id)
    assert %{role: "plan", passed?: nil, started_at: nil} = plan
    assert Decimal.equal?(plan.cost_usd, "0.20")
    assert %{role: "builder", passed?: true, code: "T-001", model: "sonnet-5"} = built
    assert Decimal.equal?(built.cost_usd, "0.50")
    assert %{role: "verifier", passed?: false} = failed
    assert %{role: "reviewer", passed?: true, finished_at: %DateTime{}} = approved

    assert [^failed, ^approved] = History.recent(task.project_id, 2)
  end

  test "in_flight/1: only the executing worker jobs of the project" do
    task = task!()
    other = task!(Repo.get!(Project, task.project_id), "T-002")
    executing!(task, :builder)
    executing!(task!(), :reviewer)
    Repo.insert!(Worker.new_job(other.id, :verifier))

    assert [%{task_id: id, role: "builder", finished_at: nil, started_at: %DateTime{}}] =
             History.in_flight(task.project_id)

    assert id == task.id
  end

  test "attempts/1: passed and sent back per role, zeros included" do
    task = task!()
    dispatch!(task, "builder", 1, "end_turn", 0, "1")
    dispatch!(task, "verifier", 1, "criterion_failed", 1, "0")
    dispatch!(task, "builder", 2, "end_turn", 2, "1")
    dispatch!(task, "verifier", 2, "approved", 3, "0")
    dispatch!(task, "planner", 2, nil, nil, "1")

    assert History.attempts(task.project_id) == %{
             "builder" => %{passed: 2, failed: 0},
             "verifier" => %{passed: 1, failed: 1},
             "reviewer" => %{passed: 0, failed: 0}
           }
  end

  test "running/0: the roles at work in each project, from the queue" do
    task = task!()
    executing!(task, :builder)
    executing!(task, :verifier)
    other = task!()
    Repo.insert!(Worker.new_job(other.id, :reviewer))

    running = History.running()
    assert Enum.sort(running[task.project_id]) == ["builder", "verifier"]
    refute Map.has_key?(running, other.project_id)
  end

  test "costs/1 and activity/1: per project, oldest first; only finished work of a role" do
    task = task!()
    dispatch!(task, "builder", 1, "end_turn", 0, "0.25")
    dispatch!(task, "reviewer", 1, "approved", 2, "0.50")
    dispatch!(task, "plan", 1, nil, nil, "0.10")

    assert [0.5, 1.0, 0.2] == History.costs()[task.project_id]

    assert [%{role: "builder", passed?: true}, %{role: "reviewer", passed?: true}] =
             Enum.filter(History.activity(), &(&1.started_at.year == 2026))
  end
end
