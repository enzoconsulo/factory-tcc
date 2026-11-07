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

  Also covers `execute/2`, the glue between the queue and a real agent.
  """

  # async: false: the crash-recovery test starts a REAL Oban whose processes need the test's
  # sandboxed connection in shared mode, which is global to the Repo.
  use Factory.DataCase, async: false
  use Oban.Testing, repo: Factory.Repo

  alias Factory.Agents.Supervisor, as: AgentSupervisor
  alias Factory.Gates.Reviewer
  alias Factory.Projects.Project
  alias Factory.Provider.Fake
  alias Factory.Queue.Worker
  alias Factory.Quota
  alias Factory.Tasks.Cycle
  alias Factory.Tasks.Dispatch
  alias Factory.Tasks.Scheduler
  alias Factory.Tasks.Task, as: TaskSchema
  alias Factory.Tasks.Transition
  alias Factory.Tasks.Usage
  alias Factory.Tools.ReportResult

  # Test provider: runs INSIDE the agent process, so it snapshots the Registry before
  # answering — or hangs, when the test wants to kill it in flight. Delegates response
  # building to `Factory.Provider.Fake` for its deterministic usage.
  defmodule TestProvider do
    @moduledoc false
    @behaviour Factory.Provider

    alias Factory.Agents.Supervisor, as: AgentSupervisor
    alias Factory.Provider.Fake

    @impl Factory.Provider
    def chat(request, opts) do
      if owner = Application.get_env(:factory, :test_controller) do
        send(owner, {:in_flight, AgentSupervisor.list()})
        send(owner, {:requested, request})
      end

      case Application.get_env(:factory, :test_needle) do
        nil ->
          case Application.get_env(:factory, :test_mode, :respond) do
            :hang -> Process.sleep(:infinity)
            :respond -> {:ok, Fake.response()}
            # The two WALL signals (neither is a work error); the loop records no usage.
            :quota_wall -> {:error, {:quota, Application.get_env(:factory, :test_reopens_at)}}
            :sandbox_unavailable -> {:error, :sandbox_unavailable}
            # Counter-example: an error that IS the work's, so it must not become a wall.
            :timeout -> {:error, :timeout}
          end

        # When the model must REQUEST a tool, follow the `Fake.start/1` script instead.
        needle ->
          via_needle(request, opts, needle)
      end
    end

    # "Death in flight AFTER report_result" needs the agent process alive and waiting when
    # the test kills the supervisor — not an error that would end the loop on its own.
    defp via_needle(request, opts, needle) do
      case Fake.chat(request, Keyword.put(opts, :needle, needle)) do
        {:error, :script_exhausted} -> hang_or_exhaust()
        other -> other
      end
    end

    defp hang_or_exhaust do
      if Application.get_env(:factory, :hang_after_needle, false) do
        Process.sleep(:infinity)
      else
        {:error, :script_exhausted}
      end
    end
  end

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

  defp task!(project, attrs) do
    defaults = %{
      project_id: project.id,
      code: "T-#{100 + System.unique_integer([:positive])}",
      title: "a task"
    }

    %TaskSchema{}
    |> TaskSchema.changeset(Map.merge(defaults, attrs))
    |> Repo.insert!()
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

    test "builder: starts an agent visible via list/0 and moves ready -> in_testing",
         %{project: project} do
      Application.put_env(:factory, :test_mode, :respond)
      task = task!(project, %{status: :ready})

      assert :ok = Worker.execute(task.id, :builder)

      # The provider ran INSIDE the agent process and snapshotted the Registry: a REAL agent.
      assert_receive {:in_flight, in_flight}, 2_000
      assert Enum.any?(in_flight, &(&1.task_id == task.id and &1.role == :builder))

      # The builder is not judged; the task moves on and the verifier is enqueued.
      assert Repo.get!(TaskSchema, task.id).status == :in_testing
      assert_enqueued(worker: Worker, args: %{task_id: task.id, role: "verifier"})
    end

    @tag :capture_log
    test "killing the agent in flight returns the task to the queue with a reason, no usage lost",
         %{project: project} do
      Application.put_env(:factory, :test_mode, :hang)
      task = task!(project, %{status: :ready})

      # `execute/2` blocks until the agent finishes or dies, so it runs in its own process.
      async = Task.async(fn -> Worker.execute(task.id, :builder) end)

      assert_receive {:in_flight, in_flight}, 2_000
      assert Enum.any?(in_flight, &(&1.task_id == task.id))

      assert :ok = AgentSupervisor.stop_agent(task.id)
      assert :ok = Task.await(async)

      # `in_progress` is already dispatchable as :builder — no new transition needed.
      task_after = Repo.get!(TaskSchema, task.id)
      assert task_after.status == :in_progress
      assert Scheduler.role_by_status()[task_after.status] == :builder

      # The agent died BEFORE reporting: nothing half-written.
      assert count_usages(task.id) == 0
    end

    test "report_result called mid-loop is attached to the SAME cycle the transition creates",
         %{project: project} do
      {:ok, needle} =
        Fake.start(
          script: [
            Fake.response(
              blocks: [
                %{
                  type: :tool_use,
                  id: "1",
                  name: "report_result",
                  arguments: %{"summary" => "created module X"}
                }
              ],
              stop_reason: :tool_use
            ),
            Fake.response()
          ]
        )

      Application.put_env(:factory, :test_needle, needle)
      task = task!(project, %{status: :ready})

      assert :ok = Worker.execute(task.id, :builder)

      cycles = Repo.all(from(c in Cycle, where: c.task_id == ^task.id))
      assert [cycle] = cycles
      assert cycle.report =~ "created module X"
    end

    @tag :capture_log
    test "death in flight AFTER report_result leaves no half-written report",
         %{project: project} do
      {:ok, needle} =
        Fake.start(
          script: [
            Fake.response(
              blocks: [
                %{
                  type: :tool_use,
                  id: "1",
                  name: "report_result",
                  arguments: %{"summary" => "partial work, the agent is about to die"}
                }
              ],
              stop_reason: :tool_use
            )
          ]
        )

      Application.put_env(:factory, :test_needle, needle)
      Application.put_env(:factory, :hang_after_needle, true)
      task = task!(project, %{status: :ready})

      async = Task.async(fn -> Worker.execute(task.id, :builder) end)

      # Turn 1 requests the tool; turn 2 finds the script exhausted and hangs — by then the
      # turn-1 report_result has already run.
      assert_receive {:in_flight, _}, 2_000
      assert_receive {:in_flight, in_flight}, 2_000
      assert Enum.any?(in_flight, &(&1.task_id == task.id))

      assert :ok = AgentSupervisor.stop_agent(task.id)
      assert :ok = Task.await(async)

      assert Repo.get!(TaskSchema, task.id).status == :in_progress
      assert Repo.all(from(c in Cycle, where: c.task_id == ^task.id)) == []
      assert count_usages(task.id) == 0
    end

    test "the reviewer really fails when the agent declares nonconformance",
         %{project: project} do
      {:ok, needle} =
        Fake.start(
          script: [
            Fake.response(
              blocks: [
                %{
                  type: :tool_use,
                  id: "1",
                  name: "report_result",
                  arguments: %{
                    "summary" =>
                      "[conformance] nonconforming — implemented search, the task asked for sorting"
                  }
                }
              ],
              stop_reason: :tool_use
            ),
            Fake.response()
          ]
        )

      Application.put_env(:factory, :test_needle, needle)
      task = task!(project, %{status: :in_review})

      assert :ok = Worker.execute(task.id, :reviewer)

      assert Repo.get!(TaskSchema, task.id).status == :in_progress
    end

    test "the reviewer approves when the agent declares conforming and there are no findings",
         %{project: project} do
      {:ok, needle} =
        Fake.start(
          script: [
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
        )

      Application.put_env(:factory, :test_needle, needle)
      task = task!(project, %{status: :in_review})

      assert :ok = Worker.execute(task.id, :reviewer)

      assert Repo.get!(TaskSchema, task.id).status == :done
    end

    @finding "[critical] lib/factory/account.ex:42 — division without a zero guard"

    test "the reviewer fails on a finding written ONLY in the report_result summary",
         %{project: project} do
      only_in_summary = review!(project, [report("[conformance] conforming\n" <> @finding)])

      assert only_in_summary == {:in_progress, "defects"}

      # Same destination and recorded reason as the same finding written in the text...
      assert only_in_summary ==
               review!(project, [text(@finding), report("[conformance] conforming")])

      # ...and the same field-by-field reading through the reports path.
      assert [%{severity: :critical, file: "lib/factory/account.ex", line: 42}] =
               Reviewer.parse_findings(ReportResult.format_reports([%{summary: @finding}]))

      assert Reviewer.parse_findings(ReportResult.format_reports([%{summary: @finding}])) ==
               Reviewer.parse_findings(@finding)
    end

    test "a finding written only in the message TEXT still fails the task",
         %{project: project} do
      assert review!(project, [text(@finding), report("[conformance] conforming")]) ==
               {:in_progress, "defects"}

      # Counter-proof: with no finding anywhere, the same script approves.
      assert review!(project, [
               text("reviewed the diff, nothing to point out"),
               report("[conformance] conforming")
             ]) == {:done, "approved"}
    end

    test "a finding repeated in the text AND the summary does not change the verdict",
         %{project: project} do
      in_both =
        review!(project, [text(@finding), report("[conformance] conforming\n" <> @finding)])

      assert in_both == {:in_progress, "defects"}

      assert in_both ==
               review!(project, [text(@finding), report("[conformance] conforming")])

      assert in_both == review!(project, [report("[conformance] conforming\n" <> @finding)])
    end

    @tag :capture_log
    test "if the transition became illegal in flight, the whole transaction rolls back",
         %{project: project} do
      # The task was blocked while the builder was in flight; `blocked -> in_testing` is
      # illegal and the whole transaction rolls back.
      Application.put_env(:factory, :test_mode, :respond)
      task = task!(project, %{status: :blocked})

      assert :ok = Worker.execute(task.id, :builder)

      assert Repo.get!(TaskSchema, task.id).status == :blocked
      assert count_usages(task.id) == 0
    end

    @tag :capture_log
    test "an exception BEFORE the agent answers releases the task and re-raises",
         %{project: project} do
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
    end

    for {role, status, attempts, expected, enqueued?} <- [
          {:verifier, :in_testing, 3, :blocked, false},
          {:verifier, :in_testing, 2, :in_progress, true},
          {:reviewer, :in_review, 3, :blocked, false},
          {:reviewer, :in_review, 2, :in_progress, true}
        ] do
      @exception_role role
      @exception_status status
      @exception_attempts attempts
      @exception_expected expected
      @exception_enqueued enqueued?

      @tag :capture_log
      test "exception in the #{role} with attempts: #{attempts} -> #{expected}#{if enqueued?, do: ", builder enqueued", else: ", no new builder enqueued"}",
           %{project: project} do
        task = task!(project, %{status: @exception_status, attempts: @exception_attempts})

        {:ok, _ghost} =
          AgentSupervisor.start_agent(task.id, :ghost, fn -> Process.sleep(:infinity) end)

        on_exit(fn -> AgentSupervisor.stop_agent(task.id) end)

        assert_raise MatchError, fn -> Worker.execute(task.id, @exception_role) end

        assert Repo.get!(TaskSchema, task.id).status == @exception_expected

        args = %{task_id: task.id, role: "builder"}

        if @exception_enqueued,
          do: assert_enqueued(worker: Worker, args: args),
          else: refute_enqueued(worker: Worker, args: args)
      end
    end

    test "a REVIEWER failing on conformance with attempts: 3 -> blocked, no new builder enqueued",
         %{project: project} do
      {:ok, needle} =
        Fake.start(
          script: [
            Fake.response(
              blocks: [
                report("[conformance] nonconforming — built search, the task asked for sorting")
              ],
              stop_reason: :tool_use
            ),
            Fake.response()
          ]
        )

      Application.put_env(:factory, :test_needle, needle)
      task = task!(project, %{status: :in_review, attempts: 3})

      assert :ok = Worker.execute(task.id, :reviewer)

      assert Repo.get!(TaskSchema, task.id).status == :blocked
      refute_enqueued(worker: Worker, args: %{task_id: task.id, role: "builder"})
    end

    test "BUILDER hitting a quota wall: not moved to in_testing, attempts unchanged, redispatchable",
         %{project: project} do
      reopens_at = DateTime.add(DateTime.utc_now(), 120, :second)
      Application.put_env(:factory, :test_mode, :quota_wall)
      Application.put_env(:factory, :test_reopens_at, reopens_at)
      task = task!(project, %{status: :ready})

      assert {:wall, seconds} = Worker.execute(task.id, :builder)
      assert is_integer(seconds) and seconds > 0

      # `ready -> in_progress` (and the attempt) happened BEFORE the agent started; the wall
      # prevents any further transition or increment.
      task_after = Repo.get!(TaskSchema, task.id)
      assert task_after.status == :in_progress
      assert task_after.attempts == 1
      assert Scheduler.role_by_status()[task_after.status] == :builder

      # Not judged: no cycle, no usage.
      assert Repo.all(from(c in Cycle, where: c.task_id == ^task.id)) == []
      assert count_usages(task.id) == 0
    end

    test "VERIFIER hitting a quota wall: neither moves to in_review nor fails back",
         %{project: project} do
      Application.put_env(:factory, :test_mode, :quota_wall)
      Application.put_env(:factory, :test_reopens_at, nil)
      task = task!(project, %{status: :in_testing, attempts: 1})

      assert {:wall, seconds} = Worker.execute(task.id, :verifier)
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

        assert {:wall, seconds} = Worker.execute(task.id, @role)
        assert is_integer(seconds) and seconds > 0

        task_after = Repo.get!(TaskSchema, task.id)
        assert task_after.status == @expected_status_after
        assert Repo.all(from(c in Cycle, where: c.task_id == ^task.id)) == []
      end
    end

    test "an error that IS the work's (:timeout) is not a wall: it is judged as usual",
         %{project: project} do
      Application.put_env(:factory, :test_mode, :timeout)
      task = task!(project, %{status: :in_review, attempts: 1})

      assert :ok = Worker.execute(task.id, :reviewer)

      # Unlike the wall: the gate really judged and recorded a cycle.
      assert [_cycle] = Repo.all(from(c in Cycle, where: c.task_id == ^task.id))
    end
  end

  describe "execute/3 — the rework ladder reaches the dispatch" do
    setup do
      provider_before = Application.get_env(:factory, :provider)
      Application.put_env(:factory, :provider, TestProvider)
      Application.put_env(:factory, :test_controller, self())
      Application.put_env(:factory, :test_mode, :respond)

      on_exit(fn ->
        if provider_before,
          do: Application.put_env(:factory, :provider, provider_before),
          else: Application.delete_env(:factory, :provider)

        Application.delete_env(:factory, :test_controller)
        Application.delete_env(:factory, :test_mode)
      end)

      :ok
    end

    # A task that already failed `failures` times: back in `in_progress`, with the failed gate's
    # cycle recorded the way `finish/4` records it. `attempts` counts builder hand-offs and
    # already includes the run about to start (the rejection that sent the task back spent it).
    defp failed_task!(project, failures, report, attrs \\ %{}) do
      attempts = failures + 1
      task = task!(project, Map.merge(%{status: :in_progress, attempts: attempts}, attrs))

      Repo.insert!(%Cycle{
        task_id: task.id,
        number: failures,
        role: "reviewer",
        outcome: "failed",
        report: report
      })

      task
    end

    defp builder_models(task_id) do
      Repo.all(
        from(d in Dispatch,
          join: c in Cycle,
          on: c.id == d.cycle_id,
          where: c.task_id == ^task_id and c.role == "builder",
          order_by: d.id,
          select: d.model
        )
      )
    end

    test "the 1st dispatch uses the base model and the 2nd the reinforced one", %{
      project: project
    } do
      first = task!(project, %{status: :ready})
      assert :ok = Worker.execute(first.id, :builder)
      assert_receive {:requested, %{model: "sonnet-5", max_turns: 30}}, 2_000
      assert builder_models(first.id) == ["sonnet-5"]

      second = failed_task!(project, 1, "[high] lib/a.ex:1 — x")
      assert :ok = Worker.execute(second.id, :builder)
      assert_receive {:requested, %{model: "opus-5"}}, 2_000
      assert builder_models(second.id) == ["opus-5"]
    end

    test "the verifier and the reviewer keep their own model in a rework", %{project: project} do
      task = failed_task!(project, 1, "x", %{status: :in_review})
      assert :ok = Worker.execute(task.id, :reviewer)
      assert_receive {:requested, %{model: "sonnet-5"}}, 2_000
    end

    test "the 3rd dispatch under the same specialist drops it for the generic builder", %{
      project: project
    } do
      {:ok, specialist} =
        Factory.Team.define(project.id, %{identifier: "front", name: "Front", prompt: "ui"})

      keep = failed_task!(project, 1, "x", %{specialist_id: specialist.id})
      assert :ok = Worker.execute(keep.id, :builder)
      assert_receive {:requested, %{model: "opus-5"}}, 2_000
      assert last_report(keep.id, "builder") =~ "escalate_model"
      assert last_report(keep.id, "builder") =~ "Specialist: front"

      switch = failed_task!(project, 2, "x", %{specialist_id: specialist.id})
      assert :ok = Worker.execute(switch.id, :builder)
      assert_receive {:requested, %{model: "opus-5"}}, 2_000
      assert last_report(switch.id, "builder") =~ "switch_specialist"
      assert last_report(switch.id, "builder") =~ "Specialist: none (generic builder)"
    end

    test "a low-severity finding with file and line gives an 8-turn rework focused on that file",
         %{
           project: project
         } do
      task = failed_task!(project, 1, "[low] lib/a.ex:42 — missing guard")
      assert :ok = Worker.execute(task.id, :builder)

      assert_receive {:requested, request}, 2_000
      assert request.max_turns == 8
      [%{content: message}] = request.messages
      assert String.starts_with?(message, "<rework>")
      assert message =~ "ONLY these files: lib/a.ex"
      assert message =~ "[low] lib/a.ex:42"
    end

    test "a functional failure without findings gets the medium cap and the whole task", %{
      project: project
    } do
      task = failed_task!(project, 1, "Role verifier: loop ended")
      assert :ok = Worker.execute(task.id, :builder)

      assert_receive {:requested, request}, 2_000
      assert request.max_turns == 18
      [%{content: message}] = request.messages
      assert message =~ "Scope: the whole task"
    end

    test "round cap: the task leaves the round with no transition and no dispatch", %{
      project: project
    } do
      task = failed_task!(project, 1, "x")

      assert :ok = Worker.execute(task.id, :builder, dispatches_in_round: 12)

      refute_received {:requested, _}
      after_task = Repo.get!(TaskSchema, task.id)
      assert after_task.status == :in_progress
      assert after_task.attempts == 2
      assert builder_models(task.id) == []
    end

    defp record_dispatches!(task, count, inserted_at) do
      for n <- 1..count do
        cycle =
          Repo.insert!(%Cycle{task_id: task.id, number: 100 + n, role: "verifier", outcome: "x"})

        Repo.insert!(%Dispatch{
          cycle_id: cycle.id,
          provider: "p",
          model: "m",
          inserted_at: inserted_at
        })
      end
    end

    test "perform/1 counts the task's recent dispatches itself: 12 stop the builder", %{
      project: project
    } do
      task = failed_task!(project, 1, "x")
      record_dispatches!(task, 12, DateTime.utc_now())

      assert :ok = Worker.perform(%Oban.Job{args: %{"task_id" => task.id, "role" => "builder"}})

      refute_received {:requested, _}
      assert Repo.get!(TaskSchema, task.id).status == :in_progress
      assert builder_models(task.id) == []
    end

    test "dispatches older than the round window do not count (no permanent trap)", %{
      project: project
    } do
      task = failed_task!(project, 1, "x")
      old = DateTime.add(DateTime.utc_now(), -24 * 3600, :second)
      record_dispatches!(task, 12, old)

      assert :ok = Worker.perform(%Oban.Job{args: %{"task_id" => task.id, "role" => "builder"}})
      assert_receive {:requested, %{model: "opus-5"}}, 2_000
    end

    test "the 2nd cycle of a real flow escalates the model; the 3rd is still a rework", %{
      project: project
    } do
      # Real counters: ready -> in_progress (1), 1st rejection -> in_progress (2), 2nd -> (3).
      task = failed_task!(project, 1, "x")
      assert Repo.get!(TaskSchema, task.id).attempts == 2
      assert :ok = Worker.execute(task.id, :builder)
      assert_receive {:requested, %{model: "opus-5"}}, 2_000
      assert last_report(task.id, "builder") =~ "escalate_model"

      third = failed_task!(project, 2, "x")
      assert Repo.get!(TaskSchema, third.id).attempts == 3
      assert :ok = Worker.execute(third.id, :builder)
      assert_receive {:requested, %{model: "opus-5"}}, 2_000
      assert builder_models(third.id) == ["opus-5"]
    end

    defp last_report(task_id, role) do
      Repo.one(
        from(c in Cycle,
          where: c.task_id == ^task_id and c.role == ^role,
          order_by: [desc: c.id],
          limit: 1,
          select: c.report
        )
      )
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

    defp plan_response(count) do
      tasks =
        for id <- 1..count do
          %{
            "id" => id,
            "title" => "slice #{id}",
            "goal" => "slice #{id} exists",
            "areas" => ["lib/slice_#{id}.ex"],
            "criteria" => [%{"text" => "slice #{id} works", "command" => "mix test"}],
            "dependencies" => if(id == 1, do: [], else: [id - 1])
          }
        end

      Fake.response(blocks: [text("```json\n" <> Jason.encode!(%{"tasks" => tasks}) <> "\n```")])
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
      assert Enum.all?(substitutes, &(&1.status == :backlog))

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

  describe "queue config (verifier 1-wide, builder 2 by default)" do
    test "by default the queues start with builder: 2, verifier: 1, reviewer: 1" do
      queues = Application.fetch_env!(:factory, Oban)[:queues]

      assert queues[:verifier] == 1
      assert queues[:builder] == 2
      assert queues[:reviewer] == 1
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
      {:ok, _oban2} =
        start_supervised(
          {Oban,
           name: :"#{name}_new",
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
    end
  end

  # Runs the real reviewer and returns `{target status, cycle outcome}`. The blocks go in the
  # turn that REQUESTS a tool, so the text reaches `summary.messages`.
  defp review!(project, blocks) do
    {:ok, needle} =
      Fake.start(
        script: [
          Fake.response(blocks: blocks, stop_reason: :tool_use),
          Fake.response()
        ]
      )

    Application.put_env(:factory, :test_needle, needle)
    task = task!(project, %{status: :in_review})

    assert :ok = Worker.execute(task.id, :reviewer)

    [cycle] = Repo.all(from(c in Cycle, where: c.task_id == ^task.id))
    {Repo.get!(TaskSchema, task.id).status, cycle.outcome}
  end

  defp report(summary) do
    %{
      type: :tool_use,
      id: "1",
      name: "report_result",
      arguments: %{"summary" => summary}
    }
  end

  defp text(content), do: %{type: :text, text: content}

  # Counts a task's `usages` rows via dispatch -> cycle.
  defp count_usages(task_id) do
    Usage
    |> join(:inner, [u], d in Dispatch, on: d.id == u.dispatch_id)
    |> join(:inner, [u, d], c in Cycle, on: c.id == d.cycle_id)
    |> where([u, d, c], c.task_id == ^task_id)
    |> Repo.aggregate(:count)
  end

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
end
