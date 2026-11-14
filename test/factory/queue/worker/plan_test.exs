defmodule Factory.Queue.Worker.PlanTest do
  @moduledoc """
  The dispatch plan (`Factory.Queue.Worker.Plan`): the model by role and track, the rework
  ladder, the round cap and what the rework is told about its rejection.
  """

  # async: false: the sandboxed connection is shared with the processes the dispatch starts
  # (and, in `Factory.Queue.WorkerTest`, with a REAL Oban), which is global to the Repo.
  use Factory.QueueWorkerCase, async: false

  alias Factory.Events
  alias Factory.Provider.Fake
  alias Factory.Queue.Worker
  alias Factory.Quota
  alias Factory.Tasks.Criterion
  alias Factory.Tasks.Cycle
  alias Factory.Tasks.Dispatch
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

    # FAB-305.8: what is left for the verifier's agent once the machine decided the commands is
    # cheap-model work on the software track; the generic track judges against a rubric, and a
    # cheap judgement at the middle gate is a false approval, so it keeps its own model.
    test "VERIFIER (software): a command-less criterion runs the agent on Haiku" do
      {task, _root} = verifier_task!([{"it runs", "node ok.js"}, {"it reads well", nil}])
      needle = script!(silent_verifier_script())

      assert :ok = Worker.execute(task.id, :verifier)

      assert [%{model: "haiku-4.5"} | _] = Fake.seen(needle)
      assert verifier_dispatch(task).model == "haiku-4.5"
    end

    test "VERIFIER (generic): a command-less criterion runs the agent on the generic track's model" do
      {task, _root} =
        verifier_task!([{"it runs", "node ok.js"}, {"it looks right", nil}],
          domain: "presentation"
        )

      needle = script!(silent_verifier_script())

      assert :ok = Worker.execute(task.id, :verifier)

      assert [%{model: "sonnet-5"} | _] = Fake.seen(needle)
      assert verifier_dispatch(task).model == "sonnet-5"
    end

    test "VERIFIER: a hand-configured `verifier.base` wins on both tracks" do
      previous = Application.fetch_env(:factory, :models)

      on_exit(fn ->
        case previous do
          {:ok, models} -> Application.put_env(:factory, :models, models)
          :error -> Application.delete_env(:factory, :models)
        end
      end)

      Application.put_env(:factory, :models, %{verifier: %{base: "opus-5"}})

      for attrs <- [%{}, %{domain: "presentation"}] do
        {task, _root} = verifier_task!([{"it runs", "node ok.js"}, {"it reads well", nil}], attrs)
        script!(silent_verifier_script())

        assert :ok = Worker.execute(task.id, :verifier)
        assert verifier_dispatch(task).model == "opus-5"
      end
    end

    test "model_for/3: the verifier's base depends on the track; the builder's does not" do
      assert Worker.model_for(:verifier, :base, :software) == "haiku-4.5"
      assert Worker.model_for(:verifier, :base, :generic) == "sonnet-5"
      assert Worker.model_for(:verifier, :base) == "haiku-4.5"
      assert Worker.model_for(:builder, :base, :generic) == Worker.model_for(:builder, :base)
      assert Worker.model_for(:builder, :reinforced, :generic) == "opus-5"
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

    test "the builder is told which criteria commands it may rehearse (FAB-305.4)", %{
      project: project
    } do
      task = task!(project, %{status: :ready})

      for command <- ["uv run pytest tests/test_smoke.py", ~s(uv run python -c "x=1")] do
        Repo.insert!(
          Criterion.changeset(%Criterion{}, %{
            task_id: task.id,
            text: "c",
            command: command,
            level: :executed
          })
        )
      end

      assert :ok = Worker.execute(task.id, :builder)
      assert_receive {:chat_opts, opts}, 2_000
      assert opts[:run_prefixes] == ["uv run pytest tests/test_smoke.py"]
    end

    test "the verifier and the reviewer keep their own model in a rework", %{project: project} do
      task = failed_task!(project, 1, "x", %{status: :in_review})
      # the default answer declares no verdict, so the reviewer runs again (a wall)
      assert {:wall, _} = Worker.execute(task.id, :reviewer)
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

      # FAB-505.2: no transition, but the job waits (snooze) instead of finishing; with no
      # dispatch recorded in the window the wait is the 60 s floor.
      assert {:wall, 60} = Worker.execute(task.id, :builder, dispatches_in_round: 12)

      refute_received {:requested, _}
      after_task = Repo.get!(TaskSchema, task.id)
      assert after_task.status == :in_progress
      assert after_task.attempts == 2
      assert builder_models(task.id) == []
    end

    test "a task that leaves the round says so with a stop event (FAB-704.3)", %{
      project: project
    } do
      task = failed_task!(project, 1, "x")
      :ok = Events.subscribe()

      assert {:wall, _seconds} = Worker.execute(task.id, :builder, dispatches_in_round: 12)

      task_id = task.id

      assert_receive {:factory, [:factory, :dispatch, :stop], _,
                      %{task_id: ^task_id, outcome: {:left_round, :max_dispatches}, spent_usd: 0}},
                     2_000

      refute_receive {:factory, [:factory, :dispatch, :stop], _, %{task_id: ^task_id}}, 100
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

      assert {:snooze, wait} =
               Worker.perform(%Oban.Job{args: %{"task_id" => task.id, "role" => "builder"}})

      # The oldest dispatch was just recorded: it leaves the 6 h window in about 6 h.
      assert_in_delta wait, 6 * 3600, 120
      refute_received {:requested, _}
      assert Repo.get!(TaskSchema, task.id).status == :in_progress
      assert builder_models(task.id) == []
    end

    test "a task over its round cap waits on ONE snoozed job until the window frees (FAB-505.2)",
         %{project: project} do
      task = task!(project, %{status: :in_progress, attempts: 1})
      record_dispatches!(task, 12, DateTime.add(DateTime.utc_now(), -3600, :second))
      {:ok, job} = Oban.insert(Worker.new_job(task.id, :builder))
      :ok = Events.subscribe()

      assert %{snoozed: 1, success: 0} = Oban.drain_queue(queue: :builder)

      job = Repo.get!(Oban.Job, job.id)
      assert job.state == "scheduled"
      # The oldest of the 12 was recorded 1 h ago: it leaves the window in about 5 h.
      assert_in_delta DateTime.diff(job.scheduled_at, DateTime.utc_now(), :second), 5 * 3600, 120

      task_id = task.id

      assert_received {:factory, [:factory, :dispatch, :stop], _,
                       %{task_id: ^task_id, outcome: {:left_round, :max_dispatches}}}

      refute_received {:factory, [:factory, :dispatch, :stop], _, %{task_id: ^task_id}}
      refute_received {:requested, _}
      assert Repo.get!(TaskSchema, task.id).status == :in_progress

      # The snoozed job is `scheduled`, so the invariant sees it: no second job, every round.
      assert Worker.ensure_jobs(project.id) == []
      assert [_one] = all_enqueued(worker: Worker, args: %{task_id: task.id})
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

    defp builder_message do
      assert_receive {:requested, request}, 2_000
      [%{content: message}] = request.messages
      message
    end

    defp set_attempts!(task, attempts) do
      task |> Ecto.Changeset.change(attempts: attempts) |> Repo.update!()
    end

    test "after a verifier rejection the builder reads the failed command and its output" do
      {task, root} = verifier_task!([{"it runs", "node bad.js"}])

      write(
        root,
        "bad.js",
        "console.error('ASSERTION-MISMATCH expected 3 got 4'); process.exit(1)"
      )

      set_attempts!(task, 1)

      assert :ok = Worker.execute(task.id, :verifier)
      assert Repo.get!(TaskSchema, task.id).status == :in_progress

      assert :ok = Worker.execute(task.id, :builder)
      message = builder_message()

      assert message =~ ~s(<last-rejection gate="verifier" cycle=)
      assert message =~ "node bad.js"
      assert message =~ "ASSERTION-MISMATCH expected 3 got 4"
      assert message =~ "FAILED CRITERION: it runs"
    end

    test "the rework message carries the tail of a long output, where the assertion is" do
      {task, root} = verifier_task!([{"it runs", "node noisy.js"}])

      write(
        root,
        "noisy.js",
        "process.stdout.write('n'.repeat(10000)); console.error('AssertionError: expected 201, got 200'); process.exit(1)"
      )

      set_attempts!(task, 1)
      assert :ok = Worker.execute(task.id, :verifier)
      assert :ok = Worker.execute(task.id, :builder)
      assert builder_message() =~ "expected 201"
    end

    test "after a reviewer rejection the block carries the findings", %{project: project} do
      task =
        failed_task!(project, 1, "[high] lib/a.ex:10 — off by one\n[low] lib/b.ex:2 — naming")

      assert :ok = Worker.execute(task.id, :builder)
      message = builder_message()

      assert message =~ ~s(<last-rejection gate="reviewer" cycle="1">)
      assert message =~ "[high] lib/a.ex:10 — off by one"
      assert message =~ "[low] lib/b.ex:2 — naming"
    end

    defp leaking_task!(code) do
      root = git_root!()
      write(root, "lib/a.ex", "declared")
      write(root, "package.json", "{\"outside\": true}")
      project = project_at!(root)
      task = task!(project, %{status: :ready, code: code, title: "task with a leak"})
      area!(task, "lib/a.ex")
      task
    end

    defp second_builder_message do
      assert_receive {:requested, _first}, 2_000
      builder_message()
    end

    test "a rework after a refused commit is told which files were outside the areas" do
      task = leaking_task!("T-801")

      assert :ok = Worker.execute(task.id, :builder)
      assert Repo.get!(TaskSchema, task.id).status == :in_progress

      assert :ok = Worker.execute(task.id, :builder)
      message = second_builder_message()

      assert message =~ ~s(<last-rejection gate="commit")
      assert message =~ "package.json"
      assert message =~ "Only the task's areas may change"
    end

    test "a commit refusal after an older gate rejection wins over that rejection" do
      task = leaking_task!("T-802")

      Repo.insert!(%Cycle{
        task_id: task.id,
        number: 1,
        role: "verifier",
        outcome: "criterion_failed",
        report: "OLD-VERIFIER-REPORT"
      })

      assert :ok = Worker.execute(task.id, :builder)
      assert :ok = Worker.execute(task.id, :builder)
      message = second_builder_message()

      assert message =~ ~s(<last-rejection gate="commit")
      refute message =~ ~s(<last-rejection gate="verifier")
      refute message =~ "OLD-VERIFIER-REPORT"
    end

    test "a blocker the builder declared in its last cycle reaches the diagnosis", %{
      project: project
    } do
      task = failed_task!(project, 1, "[high] lib/a.ex:10 — x")

      Repo.insert!(%Cycle{
        task_id: task.id,
        number: 1,
        role: "builder",
        outcome: "end_turn",
        report: "## summary\nstuck\n\n## blocker\nthe API key is missing\n\n---\n\nmore"
      })

      assert :ok = Worker.execute(task.id, :builder)
      message = builder_message()

      assert message =~ "Nature of the failure: blocker"
      assert message =~ "DECLARED BLOCKER: the API key is missing"
    end

    test "a huge stored report becomes a bounded block" do
      {task, _root} = verifier_task!([{"it runs", "node bad.js"}])
      Repo.update_all(from(t in TaskSchema, where: t.id == ^task.id), set: [status: :in_progress])
      set_attempts!(task, 2)

      huge =
        Factory.Criteria.report(
          for n <- 1..3 do
            %{
              text: "criterion #{n}",
              command: "node bad.js",
              state: :failed,
              refusal: nil,
              class: :delivery,
              rerun: false,
              implicit: false,
              output: String.duplicate("noise ", 5_000) <> "TAIL-#{n}",
              exit_status: 1,
              mirror: false
            }
          end
        )

      Repo.insert!(%Cycle{
        task_id: task.id,
        number: 1,
        role: "verifier",
        outcome: "criterion_failed",
        report: huge
      })

      assert :ok = Worker.execute(task.id, :builder)
      message = builder_message()

      [_, block] = Regex.run(~r/(<last-rejection.*<\/last-rejection>)/s, message)
      assert byte_size(block) <= 6_300
      for n <- 1..3, do: assert(block =~ "TAIL-#{n}")
    end
  end
end
