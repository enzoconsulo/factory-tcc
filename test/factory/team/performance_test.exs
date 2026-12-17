defmodule Factory.Team.PerformanceTest do
  @moduledoc """
  The numbers per specialist version - the question `Factory.Team` versions but nobody
  answered (FAB-707.7).
  """

  use Factory.DataCase, async: true

  alias Factory.Projects.Project
  alias Factory.Projects.Specialist
  alias Factory.Tasks.Cycle
  alias Factory.Tasks.Task, as: TaskSchema
  alias Factory.Team.Performance

  setup do
    project =
      %Project{}
      |> Project.changeset(%{
        name: "project-#{System.unique_integer([:positive])}",
        path: "C:/tmp/p"
      })
      |> Repo.insert!()

    %{project: project}
  end

  defp specialist!(project, attrs) do
    number = System.unique_integer([:positive])

    base = %{
      project_id: project.id,
      identifier: "builder",
      name: "Builder #{number}",
      prompt: "do the work"
    }

    %Specialist{}
    |> Specialist.changeset(Map.merge(base, attrs))
    |> Repo.insert!()
  end

  defp task!(project, attrs) do
    number = System.unique_integer([:positive])

    base = %{
      project_id: project.id,
      code: "T-#{String.pad_leading(to_string(number), 3, "0")}",
      title: "Task #{number}",
      status: :backlog,
      attempts: 0
    }

    %TaskSchema{}
    |> TaskSchema.changeset(Map.merge(base, attrs))
    |> Repo.insert!()
  end

  defp cycle!(task, number, outcome) do
    Repo.insert!(
      Cycle.changeset(%Cycle{}, %{
        task_id: task.id,
        number: number,
        role: "verifier",
        outcome: outcome
      })
    )
  end

  describe "by_version/1" do
    test "aggregates done tasks, first-attempt percentage and average cycles per version",
         %{project: project} do
      v1 = specialist!(project, %{active: false})
      v2 = specialist!(project, %{active: true})

      # v1: 2 done - one on the first attempt, the other with 2 cycles (rejected once).
      task!(project, %{status: :done, attempts: 1, specialist_id: v1.id})
      reworked = task!(project, %{status: :done, attempts: 2, specialist_id: v1.id})

      cycle!(reworked, 1, "criteria_failed")
      cycle!(reworked, 2, "approved")

      # v2: 1 done on the first attempt.
      task!(project, %{status: :done, attempts: 1, specialist_id: v2.id})

      [row_v1, row_v2] = Performance.by_version(project.id)

      assert row_v1.identifier == "builder"
      assert row_v1.version == 1
      assert row_v1.active == false
      assert row_v1.tasks_done == 2
      assert row_v1.first_attempt_percent == 50.0
      assert row_v1.average_cycles == 1.5
      assert row_v1.top_rejection == "criteria_failed"

      assert row_v2.identifier == "builder"
      assert row_v2.version == 2
      assert row_v2.active == true
      assert row_v2.tasks_done == 1
      assert row_v2.first_attempt_percent == 100.0
      assert row_v2.average_cycles == 1.0
      assert row_v2.top_rejection == nil
    end

    test "end_turn is the builder ending normally, not a rejection", %{project: project} do
      version = specialist!(project, %{})
      task = task!(project, %{status: :done, attempts: 1, specialist_id: version.id})
      cycle!(task, 1, "end_turn")
      cycle!(task, 2, "approved")

      assert [%{top_rejection: nil}] = Performance.by_version(project.id)

      cycle!(task, 3, "criteria_failed")
      assert [%{top_rejection: "criteria_failed"}] = Performance.by_version(project.id)
    end

    test "carries the origin and base of the specialist row", %{project: project} do
      specialist!(project, %{origin: :catalog, base: "elixir-phoenix@1"})

      [row] = Performance.by_version(project.id)

      assert row.origin == :catalog
      assert row.base == "elixir-phoenix@1"
    end

    test "a version with no done task does not divide by zero", %{project: project} do
      specialist!(project, %{})

      [row] = Performance.by_version(project.id)

      assert row.tasks_done == 0
      assert row.first_attempt_percent == 0.0
      assert row.average_cycles == nil
      assert row.top_rejection == nil
    end

    test "a project with no specialist returns an empty list", %{project: project} do
      assert Performance.by_version(project.id) == []
    end

    test "numbers versions by history order, 1 = oldest, per identifier", %{project: project} do
      a1 = specialist!(project, %{identifier: "reviewer", active: false})
      _a2 = specialist!(project, %{identifier: "reviewer", active: true})
      _b1 = specialist!(project, %{identifier: "builder", active: true})

      rows = Performance.by_version(project.id)

      reviewer_versions =
        rows |> Enum.filter(&(&1.identifier == "reviewer")) |> Enum.map(& &1.version)

      assert reviewer_versions == [1, 2]
      assert Enum.find(rows, &(&1.identifier == "builder")).version == 1
      assert a1.active == false
    end
  end
end
