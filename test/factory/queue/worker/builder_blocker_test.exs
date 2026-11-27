defmodule Factory.Queue.Worker.BuilderBlockerTest do
  @moduledoc """
  The `blocker` the BUILDER declares (FAB-405.5): a cycle the gates refuse after it goes to the
  planner at once, through the same exit as the exhausted cycles, with the blocker as the reason.
  A cycle the gates approve, and a refusal with no blocker, stay as they were.
  """

  # async: false: the sandboxed connection is shared with the processes the dispatch starts
  # (and, in `Factory.Queue.WorkerTest`, with a REAL Oban), which is global to the Repo.
  use Factory.QueueWorkerCase, async: false

  alias Factory.Provider.Fake
  alias Factory.Queue.Worker
  alias Factory.Queue.Worker.Judge
  alias Factory.Tasks.Cycle
  alias Factory.Tasks.Dispatch
  alias Factory.Tasks.Task, as: TaskSchema

  @blocker "needs web/api.ts, outside the areas"
  @reason_head "the builder declared a blocker: " <> @blocker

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

  defp blocker_report(id \\ "1", blocker \\ @blocker) do
    %{
      type: :tool_use,
      id: id,
      name: "report_result",
      arguments: %{"summary" => "did what the areas allow", "blocker" => blocker}
    }
  end

  # The builder's whole cycle: it reports (with or without the blocker) and ends the turn.
  defp build!(task, blocks, opts \\ []) do
    script!([Fake.response(blocks: blocks, stop_reason: :tool_use), Fake.response()])
    assert :ok = Worker.execute(task.id, :builder, opts)
    assert Repo.get!(TaskSchema, task.id).status == :in_testing
  end

  # A task about to be built, in a real repository, whose criteria are `criteria`.
  defp ready_task!(criteria, attrs \\ %{}) do
    {task, root} = verifier_task!(criteria)
    {:ok, _} = git(root, ["add", "-A"])
    {:ok, %{code: 0}} = git(root, ["commit", "-m", "initial"])

    task =
      task |> Ecto.Changeset.change(Map.merge(%{status: :ready}, attrs)) |> Repo.update!()

    {task, root}
  end

  defp builder_dispatches(task) do
    Repo.aggregate(
      from(d in Dispatch,
        join: c in Cycle,
        on: c.id == d.cycle_id,
        where: c.task_id == ^task.id and c.role == "builder"
      ),
      :count
    )
  end

  defp substitutes(task),
    do: Repo.all(from(t in TaskSchema, where: t.replanned_from_id == ^task.id))

  defp ladder_report(task) do
    Repo.one(
      from(c in Cycle, where: c.task_id == ^task.id and c.role == "ladder", select: c.report)
    )
  end

  defp planner_cycles(task),
    do: Repo.all(from(c in Cycle, where: c.task_id == ^task.id and c.role == "planner"))

  describe "a cycle the gates refuse after the builder declared a blocker" do
    test "1. the verifier refuses, first of its lineage: replanned after ONE cycle, the blocker is the reason" do
      {task, _root} = ready_task!([{"it runs", "node bad.js"}])
      build!(task, [blocker_report()])

      needle = script!([plan_response(2)])
      assert :ok = Worker.execute(task.id, :verifier)

      assert Repo.get!(TaskSchema, task.id).status == :cancelled
      assert length(substitutes(task)) == 2
      assert builder_dispatches(task) == 1
      refute_enqueued(worker: Worker, args: %{task_id: task.id, role: "builder"})

      planner_request = List.last(Fake.seen(needle))
      message = inspect(planner_request.messages)
      assert message =~ @reason_head
      refute message =~ "exhausted the"
    end

    test "2. already the result of a replan: blocked, the ladder cycle carries the blocker" do
      origin_project = generic_project!("software")
      origin = task!(origin_project, %{status: :cancelled})
      {task, _root} = ready_task!([{"it runs", "node bad.js"}], %{replanned_from_id: origin.id})
      build!(task, [blocker_report()])

      needle = script!([plan_response(2)])
      assert :ok = Worker.execute(task.id, :verifier)

      assert Repo.get!(TaskSchema, task.id).status == :blocked
      report = ladder_report(task)
      assert String.starts_with?(report, @reason_head)
      assert report =~ "once per lineage"
      refute report =~ "exhausted the"
      assert builder_dispatches(task) == 1
      assert substitutes(task) == []
      assert Fake.seen(needle) == []
      refute_enqueued(worker: Worker, args: %{task_id: task.id, role: "builder"})
    end

    test "3. the reviewer refuses (verifier approved): the same exit" do
      {task, _root} = ready_task!([{"it runs", "node ok.js"}])
      build!(task, [blocker_report()])

      quiet_verifier()
      assert :ok = Worker.execute(task.id, :verifier)
      assert Repo.get!(TaskSchema, task.id).status == :in_review

      needle = script!(refusing_reviewer() ++ [plan_response(2)])
      assert :ok = Worker.execute(task.id, :reviewer)

      assert Repo.get!(TaskSchema, task.id).status == :cancelled
      assert length(substitutes(task)) == 2
      assert builder_dispatches(task) == 1
      assert inspect(List.last(Fake.seen(needle)).messages) =~ @reason_head
    end

    test "4. a cycle the gates APPROVE with a blocker declared: done, no planner" do
      {task, _root} = ready_task!([{"it runs", "node ok.js"}])
      build!(task, [blocker_report()])

      quiet_verifier()
      assert :ok = Worker.execute(task.id, :verifier)

      needle = script!(approving_reviewer() ++ [plan_response(2)])
      assert :ok = Worker.execute(task.id, :reviewer)

      assert Repo.get!(TaskSchema, task.id).status == :done
      assert length(Fake.seen(needle)) == 2
      assert planner_cycles(task) == []
      assert substitutes(task) == []
    end

    test "5. a refusal with NO blocker goes back to the builder, with the attempt counted" do
      {task, _root} = ready_task!([{"it runs", "node bad.js"}])
      build!(task, [report("did it")])

      needle = script!([plan_response(2)])
      assert :ok = Worker.execute(task.id, :verifier)

      after_refusal = Repo.get!(TaskSchema, task.id)
      assert after_refusal.status == :in_progress
      assert after_refusal.attempts == 2
      assert Fake.seen(needle) == []
      assert_enqueued(worker: Worker, args: %{task_id: task.id, role: "builder"})
    end
  end

  describe "a blocker of the ENVIRONMENT (FAB-405.5, R-Z28): once to the planner, then a human" do
    defp ladder_cycles(task),
      do: Repo.all(from(c in Cycle, where: c.task_id == ^task.id and c.role == "ladder"))

    @env_text "npm install times out on the shared disk"
    @env_blocker "kind: environment\n" <> @env_text

    defp refused_with_blocker!(blocker, attrs \\ %{}, planner \\ [plan_response(2)]) do
      {task, _root} = ready_task!([{"it runs", "node bad.js"}], attrs)
      build!(task, [blocker_report("1", blocker)])

      needle = script!(planner)
      assert :ok = Worker.execute(task.id, :verifier)
      {task, needle}
    end

    defp assert_replanned_by_environment!(task, needle, text) do
      assert Repo.get!(TaskSchema, task.id).status == :cancelled
      assert [_, _] = substitutes(task), "the substitutes are born with replanned_from"
      assert builder_dispatches(task) == 1

      message = inspect(List.last(Fake.seen(needle)).messages)
      # the builder's report (cycle reports) still carries its `kind:` line; the reason does not
      assert message =~ "Reason: environment: " <> text
      refute_enqueued(worker: Worker, args: %{task_id: task.id, role: "builder"})
    end

    defp assert_blocked_by_environment!(task, text) do
      blocked = Repo.get!(TaskSchema, task.id)
      assert blocked.status == :blocked
      assert blocked.attempts == 1, "only the entry in in_progress counted an attempt"

      assert [ladder] = ladder_cycles(task)
      assert String.starts_with?(ladder.report, "environment: ")
      assert ladder.report =~ text
      refute ladder.report =~ "kind:"

      assert substitutes(task) == []
      refute_enqueued(worker: Worker, args: %{task_id: task.id, role: "builder"})
      ladder.report
    end

    test "a. `kind: environment`, first of its lineage: the planner replans with the motive" do
      {task, needle} = refused_with_blocker!(@env_blocker)
      assert_replanned_by_environment!(task, needle, @env_text)
    end

    test "a2. no `kind:` line and a text the machine wrote (EBUSY): the environment, replanned" do
      {task, needle} = refused_with_blocker!("npm error code EBUSY")
      assert_replanned_by_environment!(task, needle, "npm error code EBUSY")
    end

    test "b. already the result of a replan: blocked, the planner is never asked" do
      origin = task!(generic_project!("software"), %{status: :cancelled})

      {task, needle} = refused_with_blocker!(@env_blocker, %{replanned_from_id: origin.id})

      report = assert_blocked_by_environment!(task, @env_text)
      assert report =~ "once per lineage"
      assert planner_cycles(task) == []
      assert Fake.seen(needle) == [], "the planner was never asked"
    end

    test "c. the planner refuses (invalid JSON): blocked, the motive opens with `environment: `" do
      {task, _needle} =
        refused_with_blocker!(@env_blocker, %{}, [
          Fake.response(blocks: [text("I would rather not.")])
        ])

      report = assert_blocked_by_environment!(task, @env_text)
      assert report =~ "replanning refused"
    end

    # d. `kind: scope` + `files:` keeps its area grant: `area_grant_test.exs`, tests 2 to 3d.

    test "2b. no `kind:` line and a file outside the areas: scope, the planner splits it" do
      {task, needle} = refused_with_blocker!("the fix needs src/api.ts, outside my areas")

      assert Repo.get!(TaskSchema, task.id).status == :cancelled
      assert length(substitutes(task)) == 2
      assert inspect(List.last(Fake.seen(needle)).messages) =~ "the fix needs src/api.ts"
    end

    test "2c. `kind: scope` with words the machine also writes: still the planner's" do
      {task, _needle} = refused_with_blocker!("kind: scope\nEBUSY is in the spec of src/api.ts")

      assert Repo.get!(TaskSchema, task.id).status == :cancelled
      assert length(substitutes(task)) == 2
    end
  end

  describe "in :worktree, with the task already integrated" do
    setup do
      base = Path.join(System.tmp_dir!(), "worker-wt-#{System.unique_integer([:positive])}")
      File.mkdir_p!(base)
      on_exit(fn -> File.rm_rf(base) end)

      root = git_root!()
      write(root, "lib/config.txt", "fine")
      {:ok, _} = git(root, ["add", "-A"])
      {:ok, %{code: 0}} = git(root, ["commit", "-m", "initial"])

      opts = [
        isolation: :worktree,
        worktree_base: base,
        free_mb: fn _ -> {:ok, 100_000} end,
        gate_attempts: 1,
        gate_sleep_ms: 1
      ]

      %{root: root, project: project_at!(root), opts: opts}
    end

    # Three dispatches and the revert's battery, each with its own git calls: slow on Windows.
    @tag timeout: 240_000
    test "3. the reviewer refuses: the main is reverted and the task is replanned",
         %{root: root, project: project, opts: opts} do
      task =
        wt_task!(
          project,
          %{status: :ready, code: "T-741", title: "add a"},
          "lib/a.ex",
          "ls lib/a.ex"
        )

      write_a = %{
        type: :tool_use,
        id: "1",
        name: "write",
        arguments: %{"path" => "lib/a.ex", "content" => "built"}
      }

      build!(task, [write_a, blocker_report("2")], opts)

      quiet_verifier()
      assert :ok = Worker.execute(task.id, :verifier, opts)
      assert Repo.get!(TaskSchema, task.id).status == :in_review
      assert tracked?(root, "HEAD", "lib/a.ex")

      needle = script!(refusing_reviewer() ++ [plan_response(2)])
      assert :ok = Worker.execute(task.id, :reviewer, opts)

      refute tracked?(root, "HEAD", "lib/a.ex")
      assert hd(commit_subjects(root, "HEAD")) == "Revert T-741: the reviewer refused it"
      assert Repo.get!(TaskSchema, task.id).status == :cancelled
      assert length(substitutes(task)) == 2
      assert builder_dispatches(task) == 1
      assert inspect(List.last(Fake.seen(needle)).messages) =~ @reason_head
    end
  end

  describe "stop_reason/4" do
    test "a declared blocker opens the reason, whole, and the gate's motive follows" do
      reason = Judge.stop_reason(:no_proof, "report", false, "needs x.ts\nand y.ts")

      assert String.starts_with?(reason, "the builder declared a blocker: needs x.ts\nand y.ts")
      assert reason =~ "no_proof"
      refute reason =~ "exhausted the"
    end

    test "no blocker: the exhausted cycles; a defect of the plan: the gate's report" do
      assert Judge.stop_reason(:failed, "report", false, nil) == Judge.exhaustion_reason()
      assert Judge.stop_reason(:no_proof, "report", true, "a blocker") == "report"
    end
  end
end
