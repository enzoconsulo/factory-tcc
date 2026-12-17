defmodule Factory.Queue.Worker.WallsTest do
  @moduledoc """
  The walls (`Factory.Queue.Worker.Walls`): quota, unreadable output, the environment, a gate
  that raised, a session with no report and git failing on the integration, each with its cap.
  """

  # async: false: the sandboxed connection is shared with the processes the dispatch starts
  # (and, in `Factory.Queue.WorkerTest`, with a REAL Oban), which is global to the Repo.
  use Factory.QueueWorkerCase, async: false

  alias Ecto.Adapters.SQL
  alias Factory.Agents.Supervisor, as: AgentSupervisor
  alias Factory.Events
  alias Factory.Provider.Fake
  alias Factory.Queue.Worker
  alias Factory.Quota
  alias Factory.Tasks.Cycle
  alias Factory.Tasks.Scheduler
  alias Factory.Tasks.Task, as: TaskSchema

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

    for {role, status} <- [{:verifier, :in_testing}, {:reviewer, :in_review}] do
      @exception_role role
      @exception_status status

      @tag :capture_log
      test "an exception in the #{role} is a counted wall: two walls, the third blocks, nothing is rejected",
           %{project: project} do
        task = task!(project, %{status: @exception_status, attempts: 1})

        {:ok, _ghost} =
          AgentSupervisor.start_agent(task.id, :ghost, fn -> Process.sleep(:infinity) end)

        on_exit(fn ->
          AgentSupervisor.stop_agent(task.id)
          :persistent_term.erase({Worker, :exception_walls, task.id, @exception_role})
        end)

        :ok = Events.subscribe()

        for _wall <- 1..2 do
          assert {:wall, 60} = Worker.execute(task.id, @exception_role, verifier_agent: :always)

          reloaded = Repo.get!(TaskSchema, task.id)
          assert reloaded.status == @exception_status
          assert reloaded.attempts == 1
          assert Repo.all(from(c in Cycle, where: c.task_id == ^task.id)) == []

          assert_receive {:factory, [:factory, :dispatch, :stop], _m,
                          %{outcome: {:wall, :error}}},
                         2_000
        end

        refute_enqueued(worker: Worker, args: %{task_id: task.id, role: "builder"})

        assert :ok = Worker.execute(task.id, @exception_role, verifier_agent: :always)

        blocked = Repo.get!(TaskSchema, task.id)
        assert blocked.status == :blocked
        assert blocked.attempts == 1

        assert [ladder] = Repo.all(from(c in Cycle, where: c.task_id == ^task.id))
        assert ladder.role == "ladder"
        assert ladder.report =~ "the #{@exception_role} raised"
        refute_enqueued(worker: Worker, args: %{task_id: task.id, role: "builder"})
      end
    end

    test "VERIFIER: a settled round erases the exception streak, so the next exception is the 1st" do
      root = python_like_root!("git rev-parse --git-dir")
      task = task!(project_at!(root), %{status: :in_testing, attempts: 0})
      criterion_with_command!(task, "the repo exists", "git rev-parse --git-dir")
      key = {Worker, :exception_walls, task.id, :verifier}
      :persistent_term.put(key, 2)
      on_exit(fn -> :persistent_term.erase(key) end)

      {:ok, needle} = Fake.start(script: [Fake.response()])
      Application.put_env(:factory, :test_needle, needle)

      assert :ok = Worker.execute(task.id, :verifier)

      assert Repo.get!(TaskSchema, task.id).status == :in_review
      assert :persistent_term.get(key, :gone) == :gone
    end

    # R-N2: the seam is the database itself. A trigger refuses the verifier's cycle row, so the
    # `INSERT` of the closing transaction raises a `Postgrex.Error` inside `settle/7`, exactly
    # where the measured failure was born. The DDL lives in the test's sandboxed transaction.
    defp refuse_verifier_cycles! do
      SQL.query!(Repo, """
      CREATE FUNCTION rn2_refuse_cycle() RETURNS trigger AS $$
      BEGIN
        RAISE EXCEPTION 'the cycle row was refused';
      END;
      $$ LANGUAGE plpgsql
      """)

      SQL.query!(Repo, """
      CREATE TRIGGER rn2_refuse_cycle BEFORE INSERT ON cycles
      FOR EACH ROW WHEN (NEW.role = 'verifier') EXECUTE FUNCTION rn2_refuse_cycle()
      """)
    end

    defp verifier_cycles(switch) when switch in ["ENABLE", "DISABLE"],
      do: SQL.query!(Repo, "ALTER TABLE cycles #{switch} TRIGGER rn2_refuse_cycle")

    defp closing_task! do
      root = python_like_root!("git rev-parse --git-dir")
      task = task!(project_at!(root), %{status: :in_testing, attempts: 1})
      criterion_with_command!(task, "the repo exists", "git rev-parse --git-dir")
      on_exit(fn -> :persistent_term.erase({Worker, :exception_walls, task.id, :verifier}) end)

      {:ok, needle} = Fake.start(script: List.duplicate(Fake.response(), 6))
      Application.put_env(:factory, :test_needle, needle)
      task
    end

    defp wall_while_closing!(task) do
      assert {:wall, 60} = Worker.execute(task.id, :verifier)

      reloaded = Repo.get!(TaskSchema, task.id)
      assert reloaded.status == :in_testing
      assert reloaded.attempts == 1
      assert Repo.all(from(c in Cycle, where: c.task_id == ^task.id)) == []
    end

    @tag :capture_log
    test "VERIFIER: an exception while the verdict is recorded is a counted wall: two walls, the third blocks" do
      task = closing_task!()
      refuse_verifier_cycles!()
      :ok = Events.subscribe()

      for _wall <- 1..2 do
        wall_while_closing!(task)

        assert_receive {:factory, [:factory, :dispatch, :stop], _m, %{outcome: {:wall, :error}}},
                       2_000
      end

      assert :ok = Worker.execute(task.id, :verifier)

      blocked = Repo.get!(TaskSchema, task.id)
      assert blocked.status == :blocked
      assert blocked.attempts == 1
      assert [ladder] = Repo.all(from(c in Cycle, where: c.task_id == ^task.id))
      assert ladder.role == "ladder"
      assert ladder.report =~ "the verifier raised: "
      assert ladder.report =~ "the cycle row was refused"

      assert_receive {:factory, [:factory, :dispatch, :stop], _m, %{outcome: :error}}, 2_000
      refute_enqueued(worker: Worker, args: %{task_id: task.id, role: "builder"})
    end

    # C6/B2 (FAB-405.5): the third exception blocked the task and `perform/1` had no clause for
    # what came back, so Oban discarded the job with a `CaseClauseError`.
    @tag :capture_log
    test "perform/1: three exceptions of a verifier in a row block the task and the job completes" do
      task = closing_task!()
      refuse_verifier_cycles!()
      args = %{task_id: task.id, role: "verifier"}

      for _wall <- 1..2, do: assert({:snooze, 60} = perform_job(Worker, args))

      assert :ok = perform_job(Worker, args)
      assert Repo.get!(TaskSchema, task.id).status == :blocked
    end

    # 4b (FAB-405.5): a tool call whose answer the CLI never received is the transport's, not the
    # work's: the dispatch runs again with no transition and no attempt, under the cap of the
    # environment retries, and then blocks, straight, with the spend of each session still out.
    @tag :capture_log
    test "BUILDER whose tool call the CLI abandoned: an environment wall; the 3rd in a row blocks without the planner",
         %{project: project} do
      task = task!(project, %{status: :ready})
      on_exit(fn -> :persistent_term.erase({Worker, :environment_walls, task.id, :builder}) end)

      transport =
        {:error,
         {:with_usage, {:tool_transport, "read: The operation timed out."}, Fake.response().usage}}

      needle = script!([transport, transport, transport, plan_response(2)])
      :ok = Events.subscribe()

      for _wall <- 1..2 do
        assert {:wall, seconds} = Worker.execute(task.id, :builder)
        assert seconds > 0

        reloaded = Repo.get!(TaskSchema, task.id)
        assert reloaded.status == :in_progress
        assert reloaded.attempts == 1
        assert Repo.all(from(c in Cycle, where: c.task_id == ^task.id)) == []

        assert_receive {:factory, [:factory, :dispatch, :stop], _m,
                        %{outcome: {:wall, :environment}, spent_usd: spent}},
                       2_000

        assert spent > 0, "the measured spend of the session still goes out"
      end

      assert :ok = Worker.execute(task.id, :builder)

      blocked = Repo.get!(TaskSchema, task.id)
      assert blocked.status == :blocked
      assert blocked.attempts == 1
      assert [ladder] = Repo.all(from(c in Cycle, where: c.task_id == ^task.id))
      assert ladder.role == "ladder"
      assert String.starts_with?(ladder.report, "environment: ")
      assert ladder.report =~ "The operation timed out."
      assert length(Fake.seen(needle)) == 3, "the planner was never asked"
      assert Repo.all(from(t in TaskSchema, where: t.replanned_from_id == ^task.id)) == []
    end

    # FAB-503.7: the machine's free memory is read through `:machine_free_memory`.
    defp with_free_memory(free) do
      previous = Application.get_env(:factory, :machine_free_memory)
      Application.put_env(:factory, :machine_free_memory, fn -> free end)
      on_exit(fn -> Application.put_env(:factory, :machine_free_memory, previous) end)
    end

    test "BUILDER whose session was cut by time with the memory below the floor: an environment wall, no attempt",
         %{project: project} do
      task = task!(project, %{status: :ready})
      on_exit(fn -> :persistent_term.erase({Worker, :environment_walls, task.id, :builder}) end)
      with_free_memory(600)
      _needle = script!([{:error, :timeout}, plan_response(2)])
      :ok = Events.subscribe()

      assert {:wall, _seconds} = Worker.execute(task.id, :builder)

      reloaded = Repo.get!(TaskSchema, task.id)
      assert reloaded.status == :in_progress
      assert reloaded.attempts == 1
      assert Repo.all(from(c in Cycle, where: c.task_id == ^task.id)) == []

      assert_receive {:factory, [:factory, :dispatch, :stop], _m,
                      %{outcome: {:wall, :environment}}},
                     2_000
    end

    test "the same session cut by time with the machine at ease is still the task's, not a wall",
         %{project: project} do
      task = task!(project, %{status: :ready})
      on_exit(fn -> :persistent_term.erase({Worker, :environment_walls, task.id, :builder}) end)
      with_free_memory(20_000)
      _needle = script!([{:error, :timeout}, plan_response(2)])
      :ok = Events.subscribe()

      refute match?({:wall, _}, Worker.execute(task.id, :builder))

      refute_received {:factory, [:factory, :dispatch, :stop], _m,
                       %{outcome: {:wall, :environment}}}
    end

    @tag :capture_log
    test "VERIFIER: a verdict recorded without raising zeroes the streak of exceptions while closing" do
      task = closing_task!()
      refuse_verifier_cycles!()

      for _wall <- 1..2, do: wall_while_closing!(task)

      verifier_cycles("DISABLE")
      assert :ok = Worker.execute(task.id, :verifier)
      assert Repo.get!(TaskSchema, task.id).status == :in_review

      # Back to the verifier's door, as a rework that was built again would be.
      Repo.delete_all(from(c in Cycle, where: c.task_id == ^task.id))
      Repo.update_all(from(t in TaskSchema, where: t.id == ^task.id), set: [status: :in_testing])
      verifier_cycles("ENABLE")

      for _wall <- 1..2, do: wall_while_closing!(task)
      assert Repo.get!(TaskSchema, task.id).status == :in_testing
    end

    test "VERIFIER (software): a session that hit the turn cap with no report is a wall, never an approval; the 3rd in a row blocks" do
      {task, _root} = verifier_task!([{"it runs", "node ok.js"}, {"it reads well", nil}])

      needle =
        script!([
          Fake.response(stop_reason: :max_turns),
          Fake.response(stop_reason: :max_turns),
          Fake.response(stop_reason: :max_turns)
        ])

      for _ <- 1..2 do
        assert {:wall, seconds} = Worker.execute(task.id, :verifier)
        assert seconds > 0
        reloaded = Repo.get!(TaskSchema, task.id)
        assert reloaded.status == :in_testing
        assert reloaded.attempts == 0
        assert Repo.all(from(c in Cycle, where: c.task_id == ^task.id)) == []
      end

      assert :ok = Worker.execute(task.id, :verifier)

      blocked = Repo.get!(TaskSchema, task.id)
      assert blocked.status == :blocked
      assert blocked.attempts == 0
      assert [ladder] = Repo.all(from(c in Cycle, where: c.task_id == ^task.id))
      assert ladder.report =~ "the verifier produced no report"
      assert length(Fake.seen(needle)) == 3, "the planner was never asked"
    end

    test "VERIFIER (software): a session that ended its turn with no report at all is also a wall" do
      {task, _root} = verifier_task!([{"it runs", "node ok.js"}, {"it reads well", nil}])
      script!([Fake.response()])

      assert {:wall, _} = Worker.execute(task.id, :verifier)
      assert Repo.get!(TaskSchema, task.id).status == :in_testing
    end

    test "VERIFIER (generic): a session with no report is a wall, not a missing_label cycle" do
      {task, _root} =
        verifier_task!([{"it runs", "node ok.js"}, {"it looks right", nil}],
          domain: "presentation"
        )

      script!([Fake.response(stop_reason: :max_turns)])

      assert {:wall, _} = Worker.execute(task.id, :verifier)

      reloaded = Repo.get!(TaskSchema, task.id)
      assert reloaded.status == :in_testing
      assert reloaded.attempts == 0
      assert Repo.all(from(c in Cycle, where: c.task_id == ^task.id)) == []
    end

    test "BUILDER hitting a quota wall: not moved to in_testing, attempts unchanged, redispatchable",
         %{project: project} do
      reopens_at = DateTime.add(DateTime.utc_now(), 120, :second)
      Application.put_env(:factory, :test_mode, :quota_wall)
      Application.put_env(:factory, :test_reopens_at, reopens_at)
      :ok = Events.subscribe()
      task = task!(project, %{status: :ready})

      assert {:wall, seconds} = Worker.execute(task.id, :builder)
      assert is_integer(seconds) and seconds > 0

      # `ready -> in_progress` (and the attempt) happened BEFORE the agent started; the wall
      # prevents any further transition or increment.
      task_after = Repo.get!(TaskSchema, task.id)
      assert task_after.status == :in_progress
      assert task_after.attempts == 1
      assert Scheduler.role_by_status()[task_after.status] == :builder

      # The stop event carries the spend (zero here: the wall hit before any usage).
      assert_receive {:factory, [:factory, :dispatch, :stop], _measurements, meta}, 2_000
      assert meta.task_id == task.id
      assert match?({:wall, {:quota, _}}, meta.outcome)
      assert meta.spent_usd == 0.0

      # Not judged: no cycle, no usage.
      assert Repo.all(from(c in Cycle, where: c.task_id == ^task.id)) == []
      assert count_usages(task.id) == 0
    end

    test "VERIFIER hitting a quota wall: neither moves to in_review nor fails back",
         %{project: project} do
      Application.put_env(:factory, :test_mode, :quota_wall)
      Application.put_env(:factory, :test_reopens_at, nil)
      task = task!(project, %{status: :in_testing, attempts: 1})

      assert {:wall, seconds} = Worker.execute(task.id, :verifier, verifier_agent: :always)
      assert is_integer(seconds) and seconds > 0

      task_after = Repo.get!(TaskSchema, task.id)
      assert task_after.status == :in_testing
      assert task_after.attempts == 1
      assert Repo.all(from(c in Cycle, where: c.task_id == ^task.id)) == []
    end

    test "REVIEWER hitting a quota wall: neither moves to done nor back to in_progress",
         %{project: project} do
      Application.put_env(:factory, :test_mode, :quota_wall)
      Application.put_env(:factory, :test_reopens_at, nil)
      task = task!(project, %{status: :in_review, attempts: 1})

      assert {:wall, seconds} = Worker.execute(task.id, :reviewer)
      assert is_integer(seconds) and seconds > 0

      task_after = Repo.get!(TaskSchema, task.id)
      assert task_after.status == :in_review
      assert task_after.attempts == 1
      assert Repo.all(from(c in Cycle, where: c.task_id == ^task.id)) == []
    end

    for {role, status_before, expected_status_after} <- [
          {:builder, :ready, :in_progress},
          {:verifier, :in_testing, :in_testing},
          {:reviewer, :in_review, :in_review}
        ] do
      @role role
      @status_before status_before
      @expected_status_after expected_status_after

      test "#{role}: an unavailable sandbox behaves like a wall, without judgement",
           %{project: project} do
        Application.put_env(:factory, :test_mode, :sandbox_unavailable)
        task = task!(project, %{status: @status_before})

        assert {:wall, seconds} = Worker.execute(task.id, @role, verifier_agent: :always)
        assert is_integer(seconds) and seconds > 0

        task_after = Repo.get!(TaskSchema, task.id)
        assert task_after.status == @expected_status_after
        assert Repo.all(from(c in Cycle, where: c.task_id == ^task.id)) == []
      end
    end

    test "VERIFIER whose provider hit unreadable output: neither goes to in_review nor fails back, and returns a wall",
         %{project: project} do
      Application.put_env(:factory, :test_mode, :unreadable_output)
      :ok = Events.subscribe()
      task = task!(project, %{status: :in_testing, attempts: 1})

      assert {:wall, seconds} = Worker.execute(task.id, :verifier, verifier_agent: :always)
      assert is_integer(seconds) and seconds > 0

      task_after = Repo.get!(TaskSchema, task.id)
      assert task_after.status == :in_testing
      assert task_after.attempts == 1
      assert Repo.all(from(c in Cycle, where: c.task_id == ^task.id)) == []

      assert_receive {:factory, [:factory, :dispatch, :stop], _measurements, meta}, 2_000
      assert meta.task_id == task.id
      assert match?({:wall, :unreadable_output}, meta.outcome)
    end

    @tag :capture_log
    test "repeated unreadable output on the SAME job stops being a wall after the limit and is judged",
         %{project: project} do
      Application.put_env(:factory, :test_mode, :unreadable_output)
      task = task!(project, %{status: :in_testing, attempts: 1})

      # The streak counter is keyed by `{task_id, role}`, so three `execute/2` calls in series
      # on the same task reproduce what one job would see, with no real job and no forged meta.
      assert {:wall, _} = Worker.execute(task.id, :verifier, verifier_agent: :always)
      assert Repo.get!(TaskSchema, task.id).status == :in_testing

      assert {:wall, _} = Worker.execute(task.id, :verifier, verifier_agent: :always)
      assert Repo.get!(TaskSchema, task.id).status == :in_testing
      assert Repo.all(from(c in Cycle, where: c.task_id == ^task.id)) == []

      # The 3rd consecutive wall for the same reason is no longer a wall: it judges (a task with
      # no criteria approves vacuously; what matters is that it recorded a cycle and moved on).
      assert :ok = Worker.execute(task.id, :verifier, verifier_agent: :always)
      assert [_cycle] = Repo.all(from(c in Cycle, where: c.task_id == ^task.id))
      assert Repo.get!(TaskSchema, task.id).status == :in_review
    end

    @tag :capture_log
    test "a wall of ANOTHER reason (quota) before unreadable output does NOT count towards its limit",
         %{project: project} do
      task = task!(project, %{status: :in_testing, attempts: 1})

      # Two quota walls on the same job: legitimate and uncapped. They must not count as
      # unreadable-output walls.
      Application.put_env(:factory, :test_mode, :quota_wall)
      Application.put_env(:factory, :test_reopens_at, nil)
      assert {:wall, _} = Worker.execute(task.id, :verifier, verifier_agent: :always)
      assert {:wall, _} = Worker.execute(task.id, :verifier, verifier_agent: :always)

      # Only NOW the first unreadable output: the next two are walls, not judgement.
      Application.put_env(:factory, :test_mode, :unreadable_output)
      assert {:wall, _} = Worker.execute(task.id, :verifier, verifier_agent: :always)
      assert {:wall, _} = Worker.execute(task.id, :verifier, verifier_agent: :always)

      assert Repo.get!(TaskSchema, task.id).status == :in_testing
      assert Repo.all(from(c in Cycle, where: c.task_id == ^task.id)) == []

      # The 3rd CONSECUTIVE one falls into judgement.
      assert :ok = Worker.execute(task.id, :verifier, verifier_agent: :always)
      assert [_cycle] = Repo.all(from(c in Cycle, where: c.task_id == ^task.id))
      assert Repo.get!(TaskSchema, task.id).status == :in_review
    end

    @tag :capture_log
    test "a reviewer that hits an error with no report is a wall, not an approval; the 3rd in a row blocks",
         %{project: project} do
      Application.put_env(:factory, :test_mode, :timeout)
      task = task!(project, %{status: :in_review, attempts: 1})

      for _ <- 1..2 do
        assert {:wall, seconds} = Worker.execute(task.id, :reviewer)
        assert seconds > 0
        reloaded = Repo.get!(TaskSchema, task.id)
        assert reloaded.status == :in_review
        assert reloaded.attempts == 1
        assert Repo.all(from(c in Cycle, where: c.task_id == ^task.id)) == []
      end

      assert :ok = Worker.execute(task.id, :reviewer)

      blocked = Repo.get!(TaskSchema, task.id)
      assert blocked.status == :blocked
      assert blocked.attempts == 1
      assert [ladder] = Repo.all(from(c in Cycle, where: c.task_id == ^task.id))
      assert ladder.report == "the reviewer produced no report"
      refute_enqueued(worker: Worker, args: %{task_id: task.id, role: "builder"})
    end

    @tag :capture_log
    test "a reviewer that ends its turn with prose and no conformance line is also a wall",
         %{project: project} do
      {:ok, needle} = Fake.start(script: [Fake.response()])
      Application.put_env(:factory, :test_needle, needle)
      task = task!(project, %{status: :in_review, attempts: 1})

      assert {:wall, _} = Worker.execute(task.id, :reviewer)
      assert Repo.get!(TaskSchema, task.id).status == :in_review
    end

    @tag :capture_log
    test "a declared review in the middle resets the streak of reviews with no report",
         %{project: project} do
      Application.put_env(:factory, :test_mode, :timeout)
      task = task!(project, %{status: :in_review, attempts: 1})
      assert {:wall, _} = Worker.execute(task.id, :reviewer)
      assert {:wall, _} = Worker.execute(task.id, :reviewer)

      {:ok, needle} = Fake.start(script: reviewer_script([conformance_report()], "all good"))
      Application.put_env(:factory, :test_needle, needle)
      assert :ok = Worker.execute(task.id, :reviewer)
      assert Repo.get!(TaskSchema, task.id).status == :done

      Application.delete_env(:factory, :test_needle)
      Repo.update_all(from(t in TaskSchema, where: t.id == ^task.id), set: [status: :in_review])
      assert {:wall, _} = Worker.execute(task.id, :reviewer)
      assert {:wall, _} = Worker.execute(task.id, :reviewer)
      assert Repo.get!(TaskSchema, task.id).status == :in_review
    end
  end

  describe "FAB-405.5 — the rework reads why it was rejected; a verdict that is not the delivery's fault spends no attempt" do
    setup do
      provider_before = Application.get_env(:factory, :provider)
      Application.put_env(:factory, :provider, TestProvider)
      Application.put_env(:factory, :test_controller, self())
      Application.put_env(:factory, :test_mode, :respond)

      on_exit(fn ->
        case provider_before do
          nil -> Application.delete_env(:factory, :provider)
          module -> Application.put_env(:factory, :provider, module)
        end

        Application.delete_env(:factory, :test_controller)
        Application.delete_env(:factory, :test_mode)
        Application.delete_env(:factory, :test_needle)
      end)

      :ok
    end

    test "an environment-inconclusive command is retried as a wall, with no cycle and no attempt" do
      {task, root} = verifier_task!([{"it runs", "node env.js"}])
      write(root, "env.js", "console.error('EBUSY: resource busy'); process.exit(1)")

      for _ <- 1..2 do
        assert {:wall, seconds} = Worker.execute(task.id, :verifier)
        assert seconds > 0
        reloaded = Repo.get!(TaskSchema, task.id)
        assert reloaded.status == :in_testing
        assert reloaded.attempts == 0
        assert cycles_of(task) == []
      end

      assert :ok = Worker.execute(task.id, :verifier)

      blocked = Repo.get!(TaskSchema, task.id)
      assert blocked.status == :blocked
      assert blocked.attempts == 0
      assert [ladder] = cycles_of(task)
      assert ladder.role == "ladder"
      assert ladder.report =~ "node env.js"
      assert ladder.report =~ "environment"
      assert ladder.report =~ "NOT a defect of the delivery"
      refute_enqueued(worker: Worker, args: %{task_id: task.id, role: "builder"})
    end

    test "a normal outcome in the middle resets the environment streak" do
      {task, root} = verifier_task!([{"it runs", "node env.js"}])
      write(root, "env.js", "console.error('EBUSY'); process.exit(1)")

      assert {:wall, _} = Worker.execute(task.id, :verifier)

      write(root, "env.js", "process.exit(0)")
      assert :ok = Worker.execute(task.id, :verifier)
      assert Repo.get!(TaskSchema, task.id).status == :in_review

      write(root, "env.js", "console.error('EBUSY'); process.exit(1)")
      Repo.update_all(from(t in TaskSchema, where: t.id == ^task.id), set: [status: :in_testing])

      # without the reset the streak would be at 2 and this would already block
      assert {:wall, _} = Worker.execute(task.id, :verifier)
      assert {:wall, _} = Worker.execute(task.id, :verifier)
      assert Repo.get!(TaskSchema, task.id).status == :in_testing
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

    # Last resort, measured (R-CI3): eight voltas is the floor of the claim (six failures in a row,
    # plus one wall and a good volta for the reset) and each volta is ~16 git spawns of `lib/`,
    # ~3 s on Windows. 27 s isolated, 36 s with another suite beside it (60 s ceiling, which the
    # full suite overran): 120 s keeps the loaded run under a third of the ceiling.
    @tag timeout: 120_000
    test "the sixth git failure in a row blocks the task with git's reason; a good run zeroes the count",
         %{root: root, project: project, opts: opts} do
      task =
        wt_task!(
          project,
          %{status: :in_testing, code: "T-521", title: "add a"},
          "lib/a.ex",
          "ls lib/missing.ex"
        )

      tree = built!(project, task, opts, "lib/a.ex", "code")
      main_moves!(root)
      lock = plant_lock!(tree)

      # ONE wall before the good volta is enough to prove the reset: had the good volta kept the
      # count, the fifth wall after it would be the sixth in a row and block. Five here (the
      # original) only repeated what the second streak already proves, at ~3 s of git spawns per
      # volta: 12 voltas took 46 s of the 60 s ceiling isolated and overran it under load.
      assert {:wall, _} = Worker.execute(task.id, :verifier, opts)

      # A good volta in the middle (the criterion fails, but git works): the count starts again.
      File.rm!(lock)
      quiet_verifier()
      assert :ok = Worker.execute(task.id, :verifier, opts)
      assert Repo.get!(TaskSchema, task.id).status == :in_progress

      TaskSchema
      |> Repo.get!(task.id)
      |> Ecto.Changeset.change(status: :in_testing)
      |> Repo.update!()

      main_moves!(root)
      plant_lock!(tree)
      attempts = Repo.get!(TaskSchema, task.id).attempts

      for _ <- 1..5, do: assert({:wall, _} = Worker.execute(task.id, :verifier, opts))
      assert Repo.get!(TaskSchema, task.id).status == :in_testing

      assert :ok = Worker.execute(task.id, :verifier, opts)

      blocked = Repo.get!(TaskSchema, task.id)
      assert blocked.status == :blocked
      assert blocked.attempts == attempts

      assert %Cycle{report: report} =
               Repo.one!(from(c in Cycle, where: c.task_id == ^task.id and c.role == "ladder"))

      assert report =~ "git"
    end

    test "a fast-forward that keeps failing after good rebases blocks on the sixth volta",
         %{root: root, project: project, opts: opts} do
      counter = Path.join(System.tmp_dir!(), "suite-runs-#{System.unique_integer([:positive])}")
      on_exit(fn -> File.rm(counter) end)

      write(
        root,
        "tools/count.js",
        "require('fs').appendFileSync(#{Jason.encode!(counter)}, 'run\\n');\n"
      )

      {:ok, _} = git(root, ["add", "-A"])
      {:ok, %{code: 0}} = git(root, ["commit", "-m", "the counter"])

      task =
        wt_task!(
          project,
          %{status: :in_testing, code: "T-524", title: "add a"},
          "lib/a.ex",
          "node tools/count.js"
        )

      built!(project, task, opts, "lib/a.ex", "code")
      quiet_verifier()
      plant_lock!(root)
      attempts = Repo.get!(TaskSchema, task.id).attempts

      for _ <- 1..5, do: assert({:wall, _} = Worker.execute(task.id, :verifier, opts))
      assert Repo.get!(TaskSchema, task.id).status == :in_testing

      assert :ok = Worker.execute(task.id, :verifier, opts)

      blocked = Repo.get!(TaskSchema, task.id)
      assert blocked.status == :blocked
      assert blocked.attempts == attempts

      assert %Cycle{report: report} =
               Repo.one!(from(c in Cycle, where: c.task_id == ^task.id and c.role == "ladder"))

      assert report =~ "integration"
      assert report =~ "index.lock"
      assert counter |> File.read!() |> String.split("\n", trim: true) |> length() == 6
    end
  end
end
