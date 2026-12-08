defmodule Factory.Queue.Worker.SettleTest do
  @moduledoc """
  Closing a verdict (`Factory.Queue.Worker.Settle`): what the dispatch records, what follows a
  completion, and the decision for a task that cannot go on (`exhausted/3`).
  """

  # async: false: the sandboxed connection is shared with the processes the dispatch starts
  # (and, in `Factory.Queue.WorkerTest`, with a REAL Oban), which is global to the Repo.
  use Factory.QueueWorkerCase, async: false

  alias Factory.Autopilot.Server
  alias Factory.Events
  alias Factory.Projects.Project
  alias Factory.Provider.Fake
  alias Factory.Publishing.Worktree
  alias Factory.Queue.Worker
  alias Factory.Quota
  alias Factory.Tasks.Cycle
  alias Factory.Tasks.Dependency
  alias Factory.Tasks.Dispatch
  alias Factory.Tasks.Task, as: TaskSchema
  alias Factory.Tasks.Usage

  describe "execute/2 — the glue between the queue and the real agent" do
    # Swaps the configured provider for the local double and points `test_controller` at this
    # process. Restores everything afterwards so global env does not leak.
    setup do
      provider_before = Application.get_env(:factory, :provider)
      Application.put_env(:factory, :provider, TestProvider)
      Application.put_env(:factory, :test_controller, self())

      on_exit(fn ->
        # The quota-wall modes mark the GLOBAL `Factory.Quota` as hit and pause the Oban
        # queues; rearm so the wall does not leak into later test files. No-op when not hit.
        if Process.whereis(Factory.Quota), do: :ok = Quota.rearm(Factory.Quota)

        case provider_before do
          nil -> Application.delete_env(:factory, :provider)
          module -> Application.put_env(:factory, :provider, module)
        end

        Application.delete_env(:factory, :test_controller)
        Application.delete_env(:factory, :test_mode)
        Application.delete_env(:factory, :test_needle)
        Application.delete_env(:factory, :hang_after_needle)
        Application.delete_env(:factory, :test_reopens_at)
      end)

      :ok
    end

    test "on finish, emits [:factory, :dispatch, :stop] with task_id, outcome and spent_usd",
         %{project: project} do
      Application.put_env(:factory, :test_mode, :respond)
      :ok = Events.subscribe()
      task = task!(project, %{status: :ready})

      assert :ok = Worker.execute(task.id, :builder)

      assert_receive {:factory, [:factory, :dispatch, :stop], _measurements, meta}, 2_000
      assert meta.task_id == task.id
      assert meta.outcome == :end_turn
      assert is_float(meta.spent_usd)
    end

    test "a finished dispatch records its outcome (same as the cycle's) and its start and end times",
         %{project: project} do
      Application.put_env(:factory, :test_mode, :respond)
      task = task!(project, %{status: :ready})

      before = DateTime.utc_now()
      assert :ok = Worker.execute(task.id, :builder)
      after_run = DateTime.utc_now()

      assert [cycle] = Repo.all(from(c in Cycle, where: c.task_id == ^task.id))
      assert dispatch = Repo.get_by(Dispatch, cycle_id: cycle.id)

      assert dispatch.outcome == cycle.outcome
      refute is_nil(dispatch.outcome)
      refute is_nil(dispatch.started_at)
      refute is_nil(dispatch.finished_at)
      assert DateTime.compare(dispatch.started_at, before) in [:gt, :eq]
      assert DateTime.compare(dispatch.finished_at, dispatch.started_at) in [:gt, :eq]
      assert DateTime.compare(dispatch.finished_at, after_run) in [:lt, :eq]
    end

    test "a finished dispatch records the catalog entries it injected", %{project: project} do
      Application.put_env(:factory, :test_mode, :respond)
      project = project |> Project.changeset(%{stack: ["elixir"]}) |> Repo.update!()
      task = task!(project, %{status: :ready})

      assert :ok = Worker.execute(task.id, :builder)

      assert [cycle] = Repo.all(from(c in Cycle, where: c.task_id == ^task.id))
      assert dispatch = Repo.get_by(Dispatch, cycle_id: cycle.id)

      assert dispatch.injected_entries == [
               "elixir-phoenix",
               "legacy-change-safety",
               "smallest-change"
             ]
    end

    test "a finished dispatch records apart the entries the AGENT asked for", %{project: project} do
      task = task!(project, %{status: :ready})

      {:ok, needle} =
        Fake.start(
          script: [
            Fake.response(
              blocks: [
                %{type: :tool_use, id: "1", name: "catalog", arguments: %{"id" => "node-core"}},
                %{type: :tool_use, id: "2", name: "catalog", arguments: %{"id" => "no-such"}}
              ],
              stop_reason: :tool_use
            ),
            Fake.response()
          ]
        )

      Application.put_env(:factory, :test_needle, needle)

      assert :ok = Worker.execute(task.id, :builder)

      assert [cycle] = Repo.all(from(c in Cycle, where: c.task_id == ^task.id))
      assert dispatch = Repo.get_by(Dispatch, cycle_id: cycle.id)
      assert dispatch.requested_entries == ["node-core"]
      # Nothing matches by stack or area; the builder still gets its `role-builder` entries.
      assert dispatch.injected_entries == ["legacy-change-safety", "smallest-change"]
    end

    test "a finished dispatch records the model turns the provider reported (FAB-305.9)",
         %{project: project} do
      task = task!(project, %{status: :ready})
      {:ok, needle} = Fake.start(script: [%{Fake.response() | turns: 7}])
      Application.put_env(:factory, :test_needle, needle)

      assert :ok = Worker.execute(task.id, :builder)

      assert [cycle] = Repo.all(from(c in Cycle, where: c.task_id == ^task.id))
      assert %Dispatch{turns: 7} = Repo.get_by(Dispatch, cycle_id: cycle.id)
    end

    @tag :capture_log
    test "if the transition became illegal in flight, the stop event still carries the spend",
         %{project: project} do
      # The task was blocked while the builder was in flight; `blocked -> in_testing` is
      # illegal and the whole transaction rolls back.
      Application.put_env(:factory, :test_mode, :respond)
      :ok = Events.subscribe()
      task = task!(project, %{status: :blocked})

      assert :ok = Worker.execute(task.id, :builder)

      assert_receive {:factory, [:factory, :dispatch, :stop], _measurements, meta}, 2_000
      assert meta.task_id == task.id
      assert meta.outcome == :error
      assert is_float(meta.spent_usd)

      assert Repo.get!(TaskSchema, task.id).status == :blocked
      assert count_usages(task.id) == 0
    end
  end

  describe "execute/2 — completion promotes dependents of the same project" do
    # Same scaffold as the glue describe: swaps the configured provider for the local double so
    # the script declared here is what decides the reviewer's verdict.
    setup do
      provider_before = Application.get_env(:factory, :provider)
      Application.put_env(:factory, :provider, TestProvider)
      Application.put_env(:factory, :test_controller, self())

      on_exit(fn ->
        case provider_before do
          nil -> Application.delete_env(:factory, :provider)
          module -> Application.put_env(:factory, :provider, module)
        end

        Application.delete_env(:factory, :test_controller)
        Application.delete_env(:factory, :test_needle)
      end)

      :ok
    end

    defp dependency!(task, depends_on) do
      %Dependency{}
      |> Dependency.changeset(%{task_id: task.id, depends_on_id: depends_on.id})
      |> Repo.insert!()
    end

    test "B (depends only on A) becomes ready BEFORE the stop event; C (depends on A and an open one) stays backlog; another project's task is untouched",
         %{project: project} do
      other_project = generic_project!()

      task_a = task!(project, %{status: :in_review})
      open_task = task!(project, %{status: :backlog})
      task_b = task!(project, %{status: :backlog})
      task_c = task!(project, %{status: :backlog})
      other_project_task = task!(other_project, %{status: :backlog})

      dependency!(task_b, task_a)
      dependency!(task_c, task_a)
      dependency!(task_c, open_task)

      {:ok, needle} =
        Fake.start(
          script: [
            Fake.response(
              blocks: [report("[conformance] conforming")],
              stop_reason: :tool_use
            ),
            Fake.response()
          ]
        )

      Application.put_env(:factory, :test_needle, needle)

      test_pid = self()
      handler_id = {:promotion_before_stop, make_ref()}

      # Attached to the SAME event name the worker emits: `:telemetry.execute/3` runs handlers
      # synchronously in the emitting process, so the status read here is the status at the
      # EXACT moment the stop event fired.
      :telemetry.attach(
        handler_id,
        [:factory, :dispatch, :stop],
        fn _event, _measurements, _metadata, _config ->
          send(test_pid, {:status_of_b_at_stop, Repo.get!(TaskSchema, task_b.id).status})
        end,
        nil
      )

      on_exit(fn -> :telemetry.detach(handler_id) end)

      assert :ok = Worker.execute(task_a.id, :reviewer)

      assert_receive {:status_of_b_at_stop, :ready}, 2_000

      assert Repo.get!(TaskSchema, task_a.id).status == :done
      assert Repo.get!(TaskSchema, task_b.id).status == :ready
      assert Repo.get!(TaskSchema, task_c.id).status == :backlog
      assert Repo.get!(TaskSchema, other_project_task.id).status == :backlog
    end
  end

  describe "execute/2 — the planner's phases fire the security audit" do
    setup do
      provider_before = Application.get_env(:factory, :provider)

      on_exit(fn ->
        case provider_before do
          nil -> Application.delete_env(:factory, :provider)
          module -> Application.put_env(:factory, :provider, module)
        end

        Application.delete_env(:factory, :test_needle)
      end)

      :ok
    end

    test "a plan with 1 phase citing 2 tasks: both reach done through the worker, exactly 1 audit job",
         %{project: project} do
      tasks =
        for id <- 1..8 do
          %{
            "id" => id,
            "title" => "task #{id}",
            "goal" => "part #{id} exists",
            "areas" => ["lib/part_#{id}.ex" | if(id == 1, do: ["_management/ci.json"], else: [])],
            "criteria" => [%{"text" => "part #{id} works"}]
          }
        end

      phases = [
        %{
          "version" => "v1",
          "title" => "core",
          "milestones" => [
            %{"title" => "one", "task" => 1},
            %{"title" => "two", "task" => 2}
          ]
        }
      ]

      plan = Jason.encode!(%{"tasks" => tasks, "phases" => phases})

      {:ok, plan_needle} =
        Fake.start(script: [Fake.response(blocks: [text("```json
" <> plan <> "
```")])])

      assert {:ok, %{tasks: [first, second | _]}} =
               Factory.Planner.plan("phased", project, needle: plan_needle)

      Application.put_env(:factory, :provider, TestProvider)

      for task <- [first, second] do
        task |> TaskSchema.changeset(%{status: :in_review}) |> Repo.update!()

        {:ok, needle} =
          Fake.start(
            script: [
              Fake.response(
                blocks: [report("[conformance] conforming")],
                stop_reason: :tool_use
              ),
              Fake.response()
            ]
          )

        Application.put_env(:factory, :test_needle, needle)
        assert :ok = Worker.execute(task.id, :reviewer)
        assert Repo.get!(TaskSchema, task.id).status == :done
      end

      assert [_one] = all_enqueued(worker: Factory.Security.Audit.Worker)
    end
  end

  describe "exhausted/3 — replan once per lineage when the cycles run out" do
    setup do
      provider_before = Application.get_env(:factory, :provider)
      Application.put_env(:factory, :provider, TestProvider)
      Application.put_env(:factory, :test_mode, :respond)

      on_exit(fn ->
        case provider_before do
          nil -> Application.delete_env(:factory, :provider)
          module -> Application.put_env(:factory, :provider, module)
        end

        Application.delete_env(:factory, :test_mode)
        Application.delete_env(:factory, :test_needle)
      end)

      :ok
    end

    # The reviewer rejects on conformance (two responses: the report, then the closing text);
    # the next response in the script, if any, is the planner's.
    defp reviewer_script(extra) do
      {:ok, needle} =
        Fake.start(
          script:
            [
              Fake.response(
                blocks: [report("[conformance] nonconforming — built search, asked for sorting")],
                stop_reason: :tool_use
              ),
              Fake.response()
            ] ++ extra
        )

      Application.put_env(:factory, :test_needle, needle)
      needle
    end

    defp tasks_of(project),
      do: Repo.all(from(t in TaskSchema, where: t.project_id == ^project.id))

    defp ladder_report(task_id) do
      Repo.one(
        from(c in Cycle, where: c.task_id == ^task_id and c.role == "ladder", select: c.report)
      )
    end

    test "3 cycles without origin: the planner splits it, the original is cancelled", %{
      project: project
    } do
      reviewer_script([plan_response(3)])
      task = task!(project, %{code: "T-050", status: :in_review, attempts: 3})
      dependent = task!(project, %{code: "T-051"})
      Repo.insert!(%Factory.Tasks.Dependency{task_id: dependent.id, depends_on_id: task.id})

      assert :ok = Worker.execute(task.id, :reviewer)

      assert Repo.get!(TaskSchema, task.id).status == :cancelled

      substitutes =
        Repo.all(from(t in TaskSchema, where: t.replanned_from_id == ^task.id, order_by: t.code))

      assert Enum.map(substitutes, & &1.code) == ["T-050a", "T-050b", "T-050c"]
      # the one that starts the chain is dispatchable at once; the others wait for it
      assert Enum.map(substitutes, & &1.status) == [:ready, :backlog, :backlog]

      # whoever waited for the original now waits for every substitute
      waited =
        Repo.all(
          from(d in Factory.Tasks.Dependency,
            where: d.task_id == ^dependent.id,
            select: d.depends_on_id
          )
        )

      assert Enum.sort(waited) == Enum.sort(Enum.map(substitutes, & &1.id))
      refute_enqueued(worker: Worker, args: %{task_id: task.id, role: "builder"})
    end

    test "the planner's run counts in the spend of the original task", %{project: project} do
      reviewer_script([plan_response(2)])
      task = task!(project, %{status: :in_review, attempts: 3})

      Worker.execute(task.id, :reviewer)

      planner_usages =
        Repo.aggregate(
          from(u in Usage,
            join: d in Dispatch,
            on: d.id == u.dispatch_id,
            join: c in Cycle,
            on: c.id == d.cycle_id,
            where: c.task_id == ^task.id and c.role == "planner"
          ),
          :count
        )

      assert planner_usages == 1
    end

    test "an unrunnable criterion in a task without origin is REPLANNED once, with the motive", %{
      project: project
    } do
      task = task!(project, %{code: "T-060", status: :in_testing, attempts: 0})
      criterion_with_command!(task, "it checks", "python -c \"a; b\"")

      # FAB-404.4: the refused command is decided by the machine, so the verifier opens no
      # session and the first (only) request is the planner's.
      {:ok, needle} = Fake.start(script: [plan_response(2)])
      Application.put_env(:factory, :test_needle, needle)

      assert :ok = Worker.execute(task.id, :verifier)

      assert Repo.get!(TaskSchema, task.id).status == :cancelled

      assert ["T-060a", "T-060b"] =
               Repo.all(
                 from(t in TaskSchema,
                   where: t.replanned_from_id == ^task.id,
                   order_by: t.code,
                   select: t.code
                 )
               )

      # the planner received the motive of the refused command
      [planner_request] = Fake.seen(needle)
      assert inspect(planner_request.messages) =~ "criterion command could not run"
    end

    test "a task that is already the result of a replan is blocked, planner not called", %{
      project: project
    } do
      origin = task!(project, %{status: :cancelled})
      needle = reviewer_script([plan_response(3)])
      task = task!(project, %{status: :in_review, attempts: 3, replanned_from_id: origin.id})

      assert :ok = Worker.execute(task.id, :reviewer)

      assert Repo.get!(TaskSchema, task.id).status == :blocked
      assert ladder_report(task.id) =~ "already the result of a replan"
      # only the reviewer's two calls: the planner was never asked
      assert length(Fake.seen(needle)) == 2
      assert length(tasks_of(project)) == 2
    end

    test "invalid JSON from the planner: blocked with the motive and nothing else written", %{
      project: project
    } do
      reviewer_script([Fake.response(blocks: [text("I would rather not.")])])
      task = task!(project, %{status: :in_review, attempts: 3})

      assert :ok = Worker.execute(task.id, :reviewer)

      assert Repo.get!(TaskSchema, task.id).status == :blocked
      assert ladder_report(task.id) =~ "replanning refused"
      assert length(tasks_of(project)) == 1
    end

    test "a plan outside 2..4 tasks is refused: blocked, no substitutes", %{project: project} do
      reviewer_script([plan_response(5)])
      task = task!(project, %{status: :in_review, attempts: 3})

      assert :ok = Worker.execute(task.id, :reviewer)

      assert Repo.get!(TaskSchema, task.id).status == :blocked
      assert ladder_report(task.id) =~ "task_count_out_of_range"
      assert length(tasks_of(project)) == 1
    end

    test "the original's uncommitted work in its areas is committed before the cancel" do
      root = git_root!()
      write(root, "README.md", "base")
      {:ok, _} = git(root, ["add", "-A"])
      {:ok, _} = git(root, ["commit", "-m", "init"])
      project = project_at!(root)

      {:ok, needle} = Fake.start(script: [plan_response(2)])
      Application.put_env(:factory, :test_needle, needle)
      task = task!(project, %{code: "T-080", status: :in_progress, attempts: 3})
      area!(task, "lib/partial.ex")
      write(root, "lib/partial.ex", "defmodule Partial, do: nil")

      assert {:replanned, _} = Worker.exhausted(task, "too big")

      assert last_commit_subject(root) == "T-080: partial work kept before the replan"
      {:ok, %{stdout: status}} = git(root, ["status", "--porcelain", "--", "lib/partial.ex"])
      assert String.trim(status) == ""
    end

    test "exhausted/3 is the single decision, callable on any task", %{project: project} do
      {:ok, needle} = Fake.start(script: [plan_response(2)])
      Application.put_env(:factory, :test_needle, needle)
      task = task!(project, %{code: "T-070", status: :in_progress, attempts: 1})

      assert {:replanned, [%{code: "T-070a"}, %{code: "T-070b"}]} =
               Worker.exhausted(task, "spent US$ 9, above the redispatch cap 5")

      assert Repo.get!(TaskSchema, task.id).status == :cancelled
      [request] = Fake.seen(needle)
      assert inspect(request.messages) =~ "spent US$ 9, above the redispatch cap 5"
    end
  end

  describe "the redispatch cap goes through the same decision as the exhausted cycles" do
    setup %{project: project} do
      provider_before = Application.get_env(:factory, :provider)
      Application.put_env(:factory, :provider, TestProvider)
      Application.put_env(:factory, :test_mode, :respond)

      dir = Path.join(System.tmp_dir!(), "worker-pilot-#{System.unique_integer([:positive])}")

      {:ok, pid} =
        Server.start_link(project_id: project.id, dir: dir, name: Server.name(project.id))

      # A declared cap of 100 makes the per-task cap 30 (no `done` task yet: fraction only).
      :sys.replace_state(pid, fn st -> %{st | enabled?: true, spend_cap: 100.0, max_rounds: 5} end)

      on_exit(fn ->
        case provider_before do
          nil -> Application.delete_env(:factory, :provider)
          module -> Application.put_env(:factory, :provider, module)
        end

        Application.delete_env(:factory, :test_mode)
        Application.delete_env(:factory, :test_needle)
        File.rm_rf(dir)
      end)

      %{pilot: pid}
    end

    defp spent!(task, cost) do
      cycle =
        Repo.insert!(%Cycle{task_id: task.id, number: 1, role: "builder", outcome: "end_turn"})

      dispatch = Repo.insert!(%Dispatch{cycle_id: cycle.id, provider: "p", model: "m"})
      Repo.insert!(%Usage{dispatch_id: dispatch.id, turn: 1, cost_usd: Decimal.from_float(cost)})
    end

    test "above the cap and never replanned: split into substitutes, original cancelled", %{
      project: project
    } do
      {:ok, needle} = Fake.start(script: [plan_response(2)])
      Application.put_env(:factory, :test_needle, needle)
      task = task!(project, %{code: "T-080", status: :in_progress, attempts: 2})
      spent!(task, 31.0)

      assert :ok = Worker.execute(task.id, :builder)

      assert Repo.get!(TaskSchema, task.id).status == :cancelled

      assert ["T-080a", "T-080b"] ==
               Repo.all(
                 from(t in TaskSchema,
                   where: t.replanned_from_id == ^task.id,
                   order_by: t.code,
                   select: t.code
                 )
               )

      [request] = Fake.seen(needle)
      assert inspect(request.messages) =~ "spent US$ 31.00, above the redispatch cap 30.00"
    end

    test "above the cap and already a replan: blocked with the motive, planner not asked", %{
      project: project
    } do
      origin = task!(project, %{status: :cancelled})
      {:ok, needle} = Fake.start(script: [plan_response(2)])
      Application.put_env(:factory, :test_needle, needle)

      task =
        task!(project, %{status: :in_progress, attempts: 2, replanned_from_id: origin.id})

      spent!(task, 31.0)

      assert :ok = Worker.execute(task.id, :builder)

      assert Repo.get!(TaskSchema, task.id).status == :blocked
      assert ladder_report(task.id) =~ "spent US$ 31.00, above the redispatch cap 30.00"
      assert Fake.seen(needle) == []
    end

    test "the pilot waits while the task is split by spend and takes the substitutes after (FAB-405.4)",
         %{project: project, pilot: pilot} do
      {:ok, needle} = Fake.start(script: [plan_response(2)])
      Application.put_env(:factory, :test_needle, needle)
      task = task!(project, %{status: :in_progress, attempts: 2})
      spent!(task, 31.0)

      Worker.execute(task.id, :builder)

      # No intervention: the brake of the planner lifts with its `:done` event and the first
      # substitute (ready, promoted by the replan) becomes the next round, same cap and rounds.
      first = Repo.get_by!(TaskSchema, code: "#{task.code}a")

      Enum.find(1..80, fn _ ->
        Process.sleep(25)
        Repo.get!(TaskSchema, first.id).status == :in_progress
      end)

      assert Repo.get!(TaskSchema, first.id).status == :in_progress
      state = Server.state(pilot)
      assert state.enabled?
      assert state.stop_reason == nil
      assert state.spend_cap == 100.0
    end
  end

  describe "execute/3 — isolation: :worktree" do
    setup do
      provider_before = Application.get_env(:factory, :provider)
      Application.put_env(:factory, :provider, TestProvider)
      Application.put_env(:factory, :test_controller, self())

      on_exit(fn ->
        case provider_before do
          nil -> Application.delete_env(:factory, :provider)
          module -> Application.put_env(:factory, :provider, module)
        end

        Application.delete_env(:factory, :test_controller)
        Application.delete_env(:factory, :test_needle)
      end)

      base = Path.join(System.tmp_dir!(), "worker-wt-#{System.unique_integer([:positive])}")
      File.mkdir_p!(base)
      on_exit(fn -> File.rm_rf(base) end)

      root = git_root!()
      write(root, "lib/config.txt", "fine")
      write(root, "tools/touch.js", "")
      {:ok, _} = git(root, ["add", "-A"])
      {:ok, %{code: 0}} = git(root, ["commit", "-m", "initial"])
      project = project_at!(root)

      opts = [
        isolation: :worktree,
        worktree_base: base,
        free_mb: fn _ -> {:ok, 100_000} end,
        gate_attempts: 1,
        gate_sleep_ms: 1
      ]

      %{root: root, project: project, opts: opts, base: base}
    end

    test "when the task completes its worktree is swept; a stopped task's is too",
         %{root: root, project: project, opts: opts, base: base} do
      done =
        wt_task!(project, %{status: :in_review, code: "T-510", title: "add a"}, "lib/a.ex", nil)

      stopped =
        wt_task!(project, %{status: :in_progress, code: "T-511", title: "add b"}, "lib/b.ex", nil)

      built!(project, done, opts, "lib/a.ex", "code")
      stopped_tree = built!(project, stopped, opts, "lib/b.ex", "code")
      write(stopped_tree, "lib/b.ex", "half done")
      Repo.update!(Ecto.Changeset.change(stopped, status: :cancelled))
      {:ok, needle} = Fake.start(script: approving_reviewer())
      Application.put_env(:factory, :test_needle, needle)

      assert :ok = Worker.execute(done.id, :reviewer, opts)

      assert Repo.get!(TaskSchema, done.id).status == :done
      refute File.dir?(Worktree.path(project.id, "T-510", base: base))
      refute File.dir?(stopped_tree)
      assert {:ok, %{code: 0, stdout: branches}} = git(root, ["branch", "--list", "task/*"])
      # Done but never integrated into the main here: the branch is kept (the sweep deletes only
      # a branch the main already has; see `Factory.Queue.SweepTest`).
      assert branches =~ "T-510"
      assert branches =~ "T-511"
    end
  end
end
