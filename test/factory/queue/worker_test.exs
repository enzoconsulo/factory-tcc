defmodule Factory.Queue.WorkerTest do
  @moduledoc """
  The durable queue's guarantees:

  1. `dispatch/3` changes the state and enqueues the job in the SAME transaction — the happy
     path writes both, and a failure at ANY point (even after both steps ran inside the Multi)
     undoes both.
  2. A job stuck in `executing` because the node died becomes `available` again on restart,
     without intervention (`Factory.Queue.Rescue`).
  3. Jobs are unique per `{task_id, role}`.
  4. Queue widths are visible in the application config.

  Also covers `execute/2`, the glue between the queue and a real agent, and its routing by
  track: `doctrine_for/2` and the verifier's judgement follow the project's domain (software is
  unchanged; any other domain gets the generic doctrines and `Verifier.judge_generic/3`).
  """

  # async: false: the sandboxed connection is shared with the processes the dispatch starts
  # (and, in `Factory.Queue.WorkerTest`, with a REAL Oban), which is global to the Repo.
  use Factory.QueueWorkerCase, async: false

  alias Factory.Agents.Supervisor, as: AgentSupervisor
  alias Factory.Events
  alias Factory.Provider.Fake
  alias Factory.Publishing.Worktree
  alias Factory.Queue.ProjectGate
  alias Factory.Queue.Worker
  alias Factory.Quota
  alias Factory.Tasks.Cycle
  alias Factory.Tasks.Task, as: TaskSchema
  alias Factory.Tasks.Transition

  defp wait_for_state(job_id, state, attempts \\ 100)

  defp wait_for_state(_job_id, state, 0) do
    flunk("job did not reach state #{inspect(state)} in time")
  end

  defp wait_for_state(job_id, state, attempts) do
    case Repo.get!(Oban.Job, job_id).state do
      ^state ->
        :ok

      _other ->
        Process.sleep(50)
        wait_for_state(job_id, state, attempts - 1)
    end
  end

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

    @tag :capture_log
    test "an exception BEFORE the agent answers releases the task, emits the stop with an error and re-raises",
         %{project: project} do
      :ok = Events.subscribe()
      task = task!(project, %{status: :in_progress, attempts: 1})

      # A ghost agent is already registered under the SAME task id, so the Registry
      # (`keys: :unique`) refuses the second registration and the `{:ok, _pid} = ...` match in
      # `run_agent/2` — in the job process, not the monitored one — raises.
      {:ok, _ghost} =
        AgentSupervisor.start_agent(task.id, :ghost, fn -> Process.sleep(:infinity) end)

      on_exit(fn -> AgentSupervisor.stop_agent(task.id) end)

      assert_raise MatchError, fn -> Worker.execute(task.id, :builder) end

      # It left `in_progress` through the SAME destination a builder always uses (it never
      # judges, only hands over to the verifier), and the next step is already enqueued.
      assert Repo.get!(TaskSchema, task.id).status == :in_testing
      assert_enqueued(worker: Worker, args: %{task_id: task.id, role: "verifier"})

      assert [cycle] = Repo.all(from(c in Cycle, where: c.task_id == ^task.id))
      assert cycle.outcome == "error"

      # The stop event is what the autopilot waits for.
      assert_receive {:factory, [:factory, :dispatch, :stop], _measurements, meta}, 2_000
      assert meta.task_id == task.id
      assert meta.outcome == :error
      assert meta.spent_usd == 0.0
    end
  end

  describe "execute/3 — the project gate" do
    # Same provider double and cleanup as the glue tests above.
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

    defp gate_empty?(project_id) do
      match?(%{writer: nil, readers: [], writer_waiting?: false}, ProjectGate.state(project_id))
    end

    test "a builder is refused while an outside writer holds the project: wall, no attempt, no request",
         %{project: project} do
      {:ok, needle} = Fake.start(script: [Fake.response()])
      Application.put_env(:factory, :test_needle, needle)
      task = task!(project, %{status: :ready})
      hold_gate!(project.id, :exclusive)

      assert {:wall, seconds} = Worker.execute(task.id, :builder)
      assert seconds > 0

      reloaded = Repo.get!(TaskSchema, task.id)
      assert reloaded.status == :ready
      assert reloaded.attempts == 0
      assert Fake.seen(needle) == []
    end

    test "the verifier is refused while an outside reader holds the project: wall, no cycle",
         %{project: project} do
      {:ok, needle} = Fake.start(script: [Fake.response()])
      Application.put_env(:factory, :test_needle, needle)
      task = task!(project, %{status: :in_testing})
      hold_gate!(project.id, :shared)

      assert {:wall, _} = Worker.execute(task.id, :verifier)

      assert Repo.get!(TaskSchema, task.id).status == :in_testing
      assert Repo.aggregate(Cycle, :count) == 0
      assert Fake.seen(needle) == []
    end

    test "the reviewer runs even with the gate taken", %{project: project} do
      approve = [
        Fake.response(
          blocks: [
            %{
              type: :tool_use,
              id: "1",
              name: "report_result",
              arguments: %{"summary" => "[conformance] conforming"}
            }
          ],
          stop_reason: :tool_use
        ),
        Fake.response()
      ]

      {:ok, needle} = Fake.start(script: approve)
      Application.put_env(:factory, :test_needle, needle)
      task = task!(project, %{status: :in_review})
      hold_gate!(project.id, :exclusive)

      assert :ok = Worker.execute(task.id, :reviewer)
      assert Fake.seen(needle) != []
    end

    test "the gate is empty after execute/3 — on success and on an exception", %{project: project} do
      Application.put_env(:factory, :test_mode, :respond)
      task = task!(project, %{status: :ready})

      assert :ok = Worker.execute(task.id, :builder)
      assert gate_empty?(project.id)

      ghost = task!(project, %{status: :ready})

      {:ok, _ghost} =
        AgentSupervisor.start_agent(ghost.id, :ghost, fn -> Process.sleep(:infinity) end)

      on_exit(fn -> AgentSupervisor.stop_agent(ghost.id) end)

      assert_raise MatchError, fn -> Worker.execute(ghost.id, :builder) end
      assert gate_empty?(project.id)
    end

    test "the gate is empty after a quota wall", %{project: project} do
      Application.put_env(:factory, :test_mode, :quota_wall)
      Application.put_env(:factory, :test_reopens_at, nil)
      task = task!(project, %{status: :ready})

      assert {:wall, _} = Worker.execute(task.id, :builder)
      assert gate_empty?(project.id)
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

    # R-W3: the replan cancels the original; its work stays on its branch, and the substitute's
    # builder starts from it and is told so.
    test "a replanned task's builder starts from the original's work and its message says so",
         %{project: project, opts: opts, base: base} do
      origin =
        wt_task!(project, %{status: :in_progress, code: "T-551", title: "page"}, "lib/a.ex", nil)

      built!(project, origin, opts, "lib/a.ex", "the original page")
      :ok = Worktree.remove(project.path, project.id, "T-551", base: base)
      origin |> Ecto.Changeset.change(status: :cancelled) |> Repo.update!()

      substitute =
        wt_task!(
          project,
          %{status: :ready, code: "T-551a", title: "page, checked", replanned_from_id: origin.id},
          "lib/a.ex",
          nil
        )

      {:ok, needle} = Fake.start(script: [Fake.response()])
      Application.put_env(:factory, :test_needle, needle)

      assert :ok = Worker.execute(substitute.id, :builder, opts)

      tree = Worktree.path(project.id, "T-551a", base: base)
      assert File.read!(Path.join(tree, "lib/a.ex")) == "the original page"
      assert [request | _] = Fake.seen(needle)
      [initial_message | _] = request.messages
      assert initial_message.content =~ "starts from the work T-551 left on `task/T-551`"
      assert initial_message.content =~ "lib/a.ex"
    end

    # FAB-503.9 (R-Z11): in `:worktree` the message is built ONCE per dispatch, in the task's tree
    # (the plan no longer builds a copy at the main root that `plan_in/4` throws away).
    test "the builder's message is built once, in the task's tree: first run and rework",
         %{project: project, opts: opts} do
      first = wt_task!(project, %{status: :ready, code: "T-561", title: "first"}, "lib/a.ex", nil)

      rework =
        wt_task!(
          project,
          %{status: :in_progress, attempts: 2, code: "T-562", title: "again"},
          "lib/b.ex",
          nil
        )

      Repo.insert!(%Cycle{
        task_id: rework.id,
        number: 1,
        role: "reviewer",
        outcome: "failed",
        report: "[high] lib/b.ex:1 — x"
      })

      for {task, file} <- [
            {first, "lib/only_in_t561_tree.ex"},
            {rework, "lib/only_in_t562_tree.ex"}
          ] do
        tree = built!(project, task, opts, file, "defmodule OnlyInTree do\n  def x, do: 1\nend\n")
        refute File.exists?(Path.join(project.path, file))

        {:ok, needle} = Fake.start(script: [Fake.response()])
        Application.put_env(:factory, :test_needle, needle)
        test_pid = self()
        counted = [message_built: &send(test_pid, {:message_built, &1}), dispatches_in_round: 0]

        assert :ok = Worker.execute(task.id, :builder, opts ++ counted)

        assert_received {:message_built, ^tree}
        refute_received {:message_built, _}
        assert [request | _] = Fake.seen(needle)
        [initial_message | _] = request.messages
        assert initial_message.content =~ file
      end
    end

    test "a message that cannot be rebuilt in the task's tree is recovered like any exception",
         %{project: project, opts: opts} do
      task = wt_task!(project, %{status: :ready, code: "T-523", title: "add a"}, "lib/a.ex", nil)
      test_pid = self()
      handler = "msg-raises-#{System.unique_integer([:positive])}"

      :telemetry.attach(
        handler,
        [:factory, :dispatch, :stop],
        fn _event, _measurements, metadata, _config -> send(test_pid, {:stopped, metadata}) end,
        nil
      )

      on_exit(fn -> :telemetry.detach(handler) end)
      broken = Keyword.put(opts, :message_for, fn _work -> raise "cannot build the message" end)

      assert_raise RuntimeError, "cannot build the message", fn ->
        Worker.execute(task.id, :builder, broken)
      end

      assert_receive {:stopped, %{task_id: task_id, outcome: :error}}
      assert task_id == task.id
    end
  end

  describe "dispatch/3 — enqueue and transition in the same transaction" do
    test "a transition to a state with a role writes the task AND the job together", %{
      project: project
    } do
      task = task!(project, %{status: :backlog})

      assert {:ok, moved} = Worker.dispatch(task.id, :ready)
      assert moved.status == :ready
      assert Repo.get!(TaskSchema, task.id).status == :ready

      assert_enqueued(worker: Worker, args: %{task_id: task.id, role: "builder"})
    end

    test "a transition to a state without a role (blocked) only writes the task", %{
      project: project
    } do
      task = task!(project, %{status: :in_progress})

      assert {:ok, moved} = Worker.dispatch(task.id, :blocked)
      assert moved.status == :blocked

      refute_enqueued(worker: Worker, args: %{task_id: task.id})
    end

    test "an illegal transition neither writes the task nor enqueues anything", %{
      project: project
    } do
      task = task!(project, %{status: :backlog})

      assert {:error, {:invalid_transition, :backlog, :in_testing}} =
               Worker.dispatch(task.id, :in_testing)

      assert Repo.get!(TaskSchema, task.id).status == :backlog
      refute_enqueued(worker: Worker, args: %{task_id: task.id})
    end

    test "an error AFTER both steps undoes both, and the Multi proves both had happened",
         %{project: project} do
      task = task!(project, %{status: :backlog})

      result =
        task.id
        |> Worker.build(:ready)
        |> Ecto.Multi.run(:explode, fn _repo, _done -> {:error, :boom} end)
        |> Repo.transaction()

      assert {:error, :explode, :boom, done} = result
      # Both the task and the job were already applied in the Multi before :explode failed.
      assert %{task: %TaskSchema{status: :ready}, job: %Oban.Job{}} = done

      assert Repo.get!(TaskSchema, task.id).status == :backlog
      refute_enqueued(worker: Worker, args: %{task_id: task.id})
    end
  end

  describe "unique per {task_id, role}" do
    test "enqueueing the same step of the same task twice does not duplicate it", %{
      project: project
    } do
      task = task!(project, %{status: :backlog})

      {:ok, _} = Worker.dispatch(task.id, :ready)

      # The first job is still incomplete (available), so no second job is created.
      assert {:ok, job} =
               Oban.insert(Worker.new_job(task.id, :builder))

      assert [found] = all_enqueued(worker: Worker, args: %{task_id: task.id})
      assert found.id == job.id
    end

    test "different roles of the same task do NOT collide", %{project: project} do
      task = task!(project, %{status: :backlog})

      assert {:ok, _} = Oban.insert(Worker.new_job(task.id, :builder))
      assert {:ok, _} = Oban.insert(Worker.new_job(task.id, :verifier))

      assert length(all_enqueued(worker: Worker, args: %{task_id: task.id})) == 2
    end

    test "the same step can be enqueued again after the previous one finished (rework)",
         %{project: project} do
      task = task!(project, %{status: :backlog})

      assert {:ok, first} = Oban.insert(Worker.new_job(task.id, :builder))
      Ecto.Changeset.change(first, state: "completed") |> Repo.update!()

      assert {:ok, second} = Oban.insert(Worker.new_job(task.id, :builder))
      assert second.id != first.id
    end
  end

  describe "max_attempts: 1 — no generic automatic retry" do
    test "the job leaves no room for Oban to retry on its own", %{project: project} do
      task = task!(project, %{status: :backlog})

      changeset = Worker.new_job(task.id, :builder)
      assert Ecto.Changeset.get_field(changeset, :max_attempts) == 1
    end
  end

  describe "queue config (verifier 1-wide, builder and reviewer boot with the 8 GB plan)" do
    test "the queues start with the boot plan; Factory.Capacity scales builder and reviewer later" do
      queues = Application.fetch_env!(:factory, Oban)[:queues]
      plan = Factory.Capacity.boot_plan()

      assert queues[:verifier] == 1
      assert queues[:builder] == plan.builders
      assert queues[:reviewer] == plan.reviewers
    end
  end

  describe "recovery after a crash — without intervention" do
    test "a job stuck in executing because the node died becomes dispatchable on restart",
         %{project: project} do
      task = task!(project, %{status: :backlog})

      name = :"oban_test_#{System.unique_integer([:positive])}"

      {:ok, _} =
        Transition.apply(task, :ready)

      pending_job = Worker.new_job(task.id, :builder)

      {:ok, _oban1} =
        start_supervised(
          {
            Oban,
            # The job frozen in `Process.sleep(:infinity)` never finishes on its own: without
            # this, `stop_supervised/1` below would wait the default 15 s grace period for a
            # polite shutdown the scenario ("the node crashed") does not want to prove.
            name: name,
            repo: Repo,
            testing: :disabled,
            notifier: Oban.Notifiers.PG,
            peer: Oban.Peers.Global,
            plugins: [],
            shutdown_grace_period: 0,
            queues: [builder: 1]
          },
          restart: :temporary
        )

      # Freeze the executing process exactly when Oban marks the job "executing" and fires
      # `[:oban, :job, :start]` (before `perform/1`), then kill the tree: an execution that
      # started and never finished.
      test_pid = self()
      handler_id = {:worker_test_freeze, make_ref()}

      :telemetry.attach(
        handler_id,
        [:oban, :job, :start],
        fn _event, _measurements, %{id: id}, _config ->
          send(test_pid, {:job_started, id})
          Process.sleep(:infinity)
        end,
        nil
      )

      {:ok, job} = Oban.insert(name, pending_job)
      job_id = job.id

      assert_receive {:job_started, ^job_id}, 2_000
      :telemetry.detach(handler_id)

      # Stop Oban ungracefully — the equivalent of a crash. `stop_supervised/1` takes the
      # child id, which `Oban.child_spec/1` derives from `:name`.
      :ok = stop_supervised(name)

      assert Repo.get!(Oban.Job, job_id).state == "executing"

      # Restart under another name, with Rescue configured to act almost immediately.
      new_name = :"#{name}_new"

      {:ok, _oban2} =
        start_supervised(
          {Oban,
           name: new_name,
           repo: Repo,
           testing: :disabled,
           notifier: Oban.Notifiers.PG,
           peer: Oban.Peers.Global,
           plugins: [{Factory.Queue.Rescue, interval: 50, rescue_after: 50}],
           shutdown_grace_period: 0,
           queues: false},
          restart: :temporary
        )

      wait_for_state(job_id, "available")

      # Stop it explicitly: the second Oban would otherwise outlive this test, polling Rescue
      # every 50ms on the same sandboxed connection, and touch jobs of a later test.
      :ok = stop_supervised(new_name)
    end
  end
end
