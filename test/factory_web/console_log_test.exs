defmodule FactoryWeb.ConsoleLogTest do
  use Factory.DataCase, async: true

  alias Factory.Projects.Project
  alias Factory.Repo
  alias Factory.Tasks.Cycle
  alias Factory.Tasks.Dispatch
  alias Factory.Tasks.Task, as: TaskSchema
  alias Factory.Tasks.Usage
  alias FactoryWeb.ConsoleLog

  defp task do
    n = System.unique_integer([:positive])

    project =
      Repo.insert!(Project.changeset(%Project{}, %{name: "P #{n}", path: "C:/projects/p#{n}"}))

    Repo.insert!(
      TaskSchema.changeset(%TaskSchema{}, %{
        project_id: project.id,
        code: "T-#{n}",
        title: "t",
        status: :in_progress,
        attempts: 0
      })
    )
  end

  defp cycle(task, number, role, outcome) do
    Repo.insert!(
      Cycle.changeset(%Cycle{}, %{task_id: task.id, number: number, role: role, outcome: outcome})
    )
  end

  test "a database without cycles gives an empty log" do
    assert ConsoleLog.recent(20) == []
  end

  test "newest first, bounded, with outcome, model and cost" do
    task = task()
    first = cycle(task, 1, "builder", "end_turn")
    cycle(task, 2, "verifier", "criterion_failed")
    cycle(task, 3, "reviewer", nil)

    dispatch =
      Repo.insert!(
        Dispatch.changeset(%Dispatch{}, %{cycle_id: first.id, provider: "p", model: "sonnet"})
      )

    Repo.insert!(Usage.changeset(%Usage{}, %{dispatch_id: dispatch.id, turn: 1, cost_usd: 0.5}))

    # ids break the tie of equal timestamps: the latest inserted comes first
    assert [%{text: reviewer} = latest, %{result: "criterion failed", tone: "tone-bad"}] =
             ConsoleLog.recent(2)

    assert reviewer =~ "reviewer"
    assert %{result: "running", tone: "tone-ok"} = latest

    assert [_, _, %{result: "finished", tone: nil, text: text}] = ConsoleLog.recent(20)
    assert text =~ "builder sonnet, US$ 0.50"
  end
end
