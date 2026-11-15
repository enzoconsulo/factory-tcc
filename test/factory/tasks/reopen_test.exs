defmodule Factory.Tasks.ReopenTest do
  @moduledoc """
  The human's two doors out of `blocked` (FAB-405.5, C1): a clone of the task with a fresh
  count ("Reopen") and a replan the human asks for, with a note ("Replan with a note"). The
  state machine does not change: the original is cancelled, a substitute takes its place.
  """

  # async: false: the planner runs through the configured provider, which is global.
  use Factory.QueueWorkerCase, async: false

  alias Factory.Planner
  alias Factory.Provider.Fake
  alias Factory.Tasks.Cycle
  alias Factory.Tasks.Dependency
  alias Factory.Tasks.Reopen
  alias Factory.Tasks.Task, as: TaskSchema

  setup do
    provider_before = Application.get_env(:factory, :provider)
    Application.put_env(:factory, :provider, TestProvider)

    on_exit(fn ->
      case provider_before do
        nil -> Application.delete_env(:factory, :provider)
        module -> Application.put_env(:factory, :provider, module)
      end

      Application.delete_env(:factory, :test_needle)
    end)

    :ok
  end

  defp depends!(task, on) do
    Repo.insert!(Dependency.changeset(%Dependency{}, %{task_id: task.id, depends_on_id: on.id}))
  end

  defp deps_of(task),
    do: Repo.all(from(d in Dependency, where: d.task_id == ^task.id, select: d.depends_on_id))

  defp cycles(task, role),
    do: Repo.all(from(c in Cycle, where: c.task_id == ^task.id and c.role == ^role))

  defp ladder!(task, motive) do
    Repo.insert!(
      Cycle.changeset(%Cycle{}, %{
        task_id: task.id,
        number: max(task.attempts, 1),
        role: "ladder",
        outcome: "blocked",
        report: motive
      })
    )
  end

  defp blocked_task!(project, attrs \\ %{}) do
    task =
      task!(
        project,
        Map.merge(
          %{
            status: :blocked,
            attempts: 3,
            code: "T-#{500 + System.unique_integer([:positive])}",
            title: "the shop's cart",
            goal: "the cart adds items",
            context: "see the spec",
            priority: :high
          },
          attrs
        )
      )

    area!(task, "web/cart.ts")
    area!(task, "web/cart.test.ts")
    criterion_with_command!(task, "the cart test passes", "npx vitest run web/cart.test.ts")
    ladder!(task, "environment: npm install times out")
    task
  end

  describe "clone/1" do
    test "a substitute with a fresh count, the same work, the dependents rewired; the original cancelled",
         %{project: project} do
      done_dep = task!(project, %{status: :done})
      original = blocked_task!(project)
      depends!(original, done_dep)
      dependent = task!(project, %{status: :backlog})
      depends!(dependent, original)

      assert {:ok, clone} = Reopen.clone(original)
      clone = Repo.preload(clone, [:areas, :criteria], force: true)

      assert clone.code == Planner.substitute_code(original.code, 0)
      assert clone.attempts == 0
      assert clone.status == :ready
      assert clone.replanned_from_id == original.id

      assert {clone.title, clone.goal, clone.context, clone.priority} ==
               {original.title, original.goal, original.context, original.priority}

      assert Enum.sort(Enum.map(clone.areas, & &1.path)) == ["web/cart.test.ts", "web/cart.ts"]

      assert [%{text: "the cart test passes", command: "npx vitest run web/cart.test.ts"}] =
               clone.criteria

      assert deps_of(clone) == [done_dep.id]
      assert deps_of(dependent) == [clone.id]

      assert Repo.get!(TaskSchema, original.id).status == :cancelled
      assert [human] = cycles(original, "human")
      assert human.outcome == "reopened"
      assert human.report =~ clone.code
      assert cycles(original, "planner") == []
    end

    test "a dependency still open: the clone waits in backlog", %{project: project} do
      open_dep = task!(project, %{status: :in_progress})
      original = blocked_task!(project)
      depends!(original, open_dep)

      assert {:ok, clone} = Reopen.clone(original)
      assert clone.status == :backlog
      assert deps_of(clone) == [open_dep.id]
    end

    test "a task that is not blocked: {:error, :not_blocked}, nothing written",
         %{project: project} do
      task = task!(project, %{status: :in_progress, attempts: 1})

      assert {:error, :not_blocked} = Reopen.clone(task)
      assert Repo.get!(TaskSchema, task.id).status == :in_progress
      assert Repo.all(from(t in TaskSchema, where: t.replanned_from_id == ^task.id)) == []
      assert cycles(task, "human") == []
    end
  end

  describe "replan/3" do
    test "the planner splits it with the note as the reason, even when it already was a substitute",
         %{project: project} do
      origin = task!(project, %{status: :cancelled})
      original = blocked_task!(project, %{replanned_from_id: origin.id})
      needle = script!([plan_response(2)])
      note = "the disk was full; split the cart from the checkout"

      assert {:ok, {:ok, substitutes}} =
               Reopen.replan(original, note, runner: fn work -> {:ok, work.()} end)

      assert length(substitutes) == 2
      assert Enum.all?(substitutes, &(&1.replanned_from_id == original.id))
      assert Repo.get!(TaskSchema, original.id).status == :cancelled
      assert inspect(List.last(Fake.seen(needle)).messages) =~ note

      assert [human] = cycles(original, "human")
      assert human.outcome == "replan_requested"
      assert human.report =~ note
    end

    test "the planner refuses: the task stays blocked and the refusal is recorded for the card",
         %{project: project} do
      original = blocked_task!(project)
      script!([{:error, :boom}])

      assert {:ok, {:error, _reason}} =
               Reopen.replan(original, "try again", runner: fn work -> {:ok, work.()} end)

      assert Repo.get!(TaskSchema, original.id).status == :blocked
      assert %{outcome: "replan_refused", report: report} = Reopen.last_human_action(original.id)
      assert report =~ "boom"
    end

    test "an empty note, or a task that is not blocked, asks nobody", %{project: project} do
      original = blocked_task!(project)
      busy = task!(project, %{status: :in_review, attempts: 1})
      runner = fn _work -> flunk("the planner must not run") end

      assert {:error, :empty_note} = Reopen.replan(original, "   ", runner: runner)
      assert {:error, :not_blocked} = Reopen.replan(busy, "a note", runner: runner)
      assert cycles(original, "human") == []
    end
  end
end
