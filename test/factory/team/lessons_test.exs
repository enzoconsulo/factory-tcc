defmodule Factory.Team.LessonsTest do
  @moduledoc """
  Locks the FAB-707.8 promise: a finding becomes a proposal; the SAME proposal on TWO
  different tasks of the same specialist promotes on its own, without waiting for anyone to
  look at the screen - and a lone finding never creates a new version.
  """

  use Factory.DataCase, async: true

  alias Factory.Projects.Project
  alias Factory.Tasks.Cycle
  alias Factory.Tasks.Task, as: TaskSchema
  alias Factory.Tasks.Transition
  alias Factory.Team
  alias Factory.Team.Lesson
  alias Factory.Team.Lessons

  setup do
    project =
      %Project{}
      |> Project.changeset(%{
        name: "project-#{System.unique_integer([:positive])}",
        path: "C:/tmp/p"
      })
      |> Repo.insert!()

    {:ok, specialist} =
      Team.define(project.id, %{
        identifier: "builder",
        name: "Builder",
        prompt: "do the work"
      })

    %{project: project, specialist: specialist}
  end

  defp task_in_review!(project, specialist) do
    %TaskSchema{}
    |> TaskSchema.changeset(%{
      project_id: project.id,
      code: "T-#{100 + System.unique_integer([:positive])}",
      title: "a task",
      status: :in_review,
      specialist_id: specialist.id
    })
    |> Repo.insert!()
  end

  defp rejected_cycle!(task, report, attrs \\ %{}) do
    base = %{
      task_id: task.id,
      number: 1,
      role: "reviewer",
      outcome: "defects",
      report: report
    }

    %Cycle{}
    |> Cycle.changeset(Map.merge(base, attrs))
    |> Repo.insert!()
  end

  describe "propose/2, called by the Transition on completion" do
    test "one task, one finding: stays proposed, no new version", %{
      project: project,
      specialist: specialist
    } do
      task = task_in_review!(project, specialist)
      rejected_cycle!(task, "[high] lib/a.ex:10 — does not handle nil")

      assert {:ok, _} = Transition.apply(task, :done)

      [lesson] = Repo.all(Lesson)
      assert lesson.text == "does not handle nil"
      assert lesson.state == :proposed
      assert lesson.identifier == "builder"

      assert Team.history(project.id, "builder") |> length() == 1
    end

    test "two tasks, the same finding: promotes on its own, previous prompt + the lesson",
         %{project: project, specialist: specialist} do
      task1 = task_in_review!(project, specialist)
      rejected_cycle!(task1, "[high] lib/a.ex:10 — does not handle nil")
      assert {:ok, _} = Transition.apply(task1, :done)

      task2 = task_in_review!(project, specialist)
      rejected_cycle!(task2, "[high] lib/b.ex:20 — does not handle nil")
      assert {:ok, _} = Transition.apply(task2, :done)

      history = Team.history(project.id, "builder")
      assert length(history) == 2

      [new, previous] = history
      assert new.active
      refute previous.active
      assert previous.prompt == "do the work"
      assert new.prompt == "do the work\n\n## Lessons\n- does not handle nil"

      assert Repo.all(Lesson) |> Enum.all?(&(&1.state == :promoted))
    end

    test "different findings do not add up to a promotion", %{
      project: project,
      specialist: specialist
    } do
      task1 = task_in_review!(project, specialist)
      rejected_cycle!(task1, "[high] lib/a.ex:10 — does not handle nil")
      assert {:ok, _} = Transition.apply(task1, :done)

      task2 = task_in_review!(project, specialist)
      rejected_cycle!(task2, "[medium] lib/b.ex:20 — missing edge-case test")
      assert {:ok, _} = Transition.apply(task2, :done)

      assert Team.history(project.id, "builder") |> length() == 1
      assert Repo.all(Lesson) |> Enum.map(& &1.state) |> Enum.uniq() == [:proposed]
    end

    test "a task without a specialist proposes nothing", %{project: project} do
      task =
        %TaskSchema{}
        |> TaskSchema.changeset(%{
          project_id: project.id,
          code: "T-#{100 + System.unique_integer([:positive])}",
          title: "a task",
          status: :in_review
        })
        |> Repo.insert!()

      rejected_cycle!(task, "[high] lib/a.ex:10 — does not handle nil")

      assert {:ok, _} = Transition.apply(task, :done)
      assert Repo.all(Lesson) == []
    end

    test "an approved cycle proposes nothing", %{project: project, specialist: specialist} do
      task = task_in_review!(project, specialist)
      rejected_cycle!(task, "", %{outcome: "approved"})

      assert {:ok, _} = Transition.apply(task, :done)
      assert Repo.all(Lesson) == []
    end
  end

  describe "promote/1 and reject/1 - the human decision" do
    test "promote/1 creates a new version even with a single proposal", %{
      project: project,
      specialist: specialist
    } do
      task = task_in_review!(project, specialist)
      rejected_cycle!(task, "[low] lib/a.ex:5 — confusing variable name")
      {:ok, _} = Transition.apply(task, :done)

      [lesson] = Repo.all(Lesson)
      assert lesson.state == :proposed

      assert {:ok, new} = Lessons.promote(lesson.id)
      assert new.prompt == "do the work\n\n## Lessons\n- confusing variable name"
      assert Team.history(project.id, "builder") |> length() == 2
      assert Repo.get!(Lesson, lesson.id).state == :promoted
    end

    test "a second lesson is appended to the existing section", %{
      project: project,
      specialist: specialist
    } do
      task = task_in_review!(project, specialist)

      rejected_cycle!(
        task,
        "[low] lib/a.ex:5 — confusing variable name\n[low] lib/a.ex:9 — dead code"
      )

      {:ok, _} = Transition.apply(task, :done)

      for lesson <- Repo.all(Lesson), do: {:ok, _} = Lessons.promote(lesson.id)

      active = Team.active(project.id, "builder")
      assert active.prompt =~ "do the work\n\n## Lessons\n- "
      assert active.prompt =~ "- confusing variable name"
      assert active.prompt =~ "- dead code"
      assert length(String.split(active.prompt, "## Lessons")) == 2
    end

    test "reject/1 changes the state and creates no version", %{
      project: project,
      specialist: specialist
    } do
      task = task_in_review!(project, specialist)
      rejected_cycle!(task, "[low] lib/a.ex:5 — confusing variable name")
      {:ok, _} = Transition.apply(task, :done)

      [lesson] = Repo.all(Lesson)

      assert {:ok, rejected} = Lessons.reject(lesson.id)
      assert rejected.state == :rejected
      assert Team.history(project.id, "builder") |> length() == 1
    end
  end
end
