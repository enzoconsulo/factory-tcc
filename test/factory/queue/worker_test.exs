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

  # async: false: the crash-recovery test starts a REAL Oban whose processes need the test's
  # sandboxed connection in shared mode, which is global to the Repo.
  use Factory.DataCase, async: false
  use Oban.Testing, repo: Factory.Repo

  alias Ecto.Adapters.SQL
  alias Factory.Agents.Supervisor, as: AgentSupervisor
  alias Factory.Embedder.Fake, as: EmbedderFake
  alias Factory.Events
  alias Factory.Gates.Reviewer
  alias Factory.Memory.Chunk
  alias Factory.Memory.Context
  alias Factory.Memory.Feed
  alias Factory.Projects.Project
  alias Factory.Provider.Fake
  alias Factory.Publishing.Git
  alias Factory.Queue.Worker
  alias Factory.Quota
  alias Factory.Tasks.Area
  alias Factory.Tasks.Criterion
  alias Factory.Tasks.Cycle
  alias Factory.Tasks.Dependency
  alias Factory.Tasks.Dispatch
  alias Factory.Tasks.Scheduler
  alias Factory.Tasks.Task, as: TaskSchema
  alias Factory.Tasks.Transition
  alias Factory.Tasks.Usage
  alias Factory.Tools.Command
  alias Factory.Tools.ReportResult
  alias Mix.Tasks.Factory.Plan, as: PlanTask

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
        send(owner, {:chat_opts, opts})
      end

      case Application.get_env(:factory, :test_needle) do
        nil ->
          respond_by_mode()

        # When the model must REQUEST a tool, follow the `Fake.start/1` script instead.
        needle ->
          via_needle(request, opts, needle)
      end
    end

    defp respond_by_mode do
      case Application.get_env(:factory, :test_mode, :respond) do
        :hang -> Process.sleep(:infinity)
        :respond -> {:ok, Fake.response()}
        # The WALL signals (none is a work error); the loop records no usage.
        :quota_wall -> {:error, {:quota, Application.get_env(:factory, :test_reopens_at)}}
        :sandbox_unavailable -> {:error, :sandbox_unavailable}
        # The CLI returned no readable event: also a wall, but with a cap.
        :unreadable_output -> {:error, :unreadable_output}
        # Counter-example: an error that IS the work's, so it must not become a wall.
        :timeout -> {:error, :timeout}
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

  # The same double, declared as a `:full_agent` provider (the family of the `claude` CLI): ONE
  # response per session, whose blocks already hold the tool calls it made.
  defmodule FullAgentTestProvider do
    @moduledoc false
    @behaviour Factory.Provider

    @impl Factory.Provider
    def family, do: :full_agent

    @impl Factory.Provider
    def chat(request, opts), do: TestProvider.chat(request, opts)
  end

  setup do
    project =
      %Project{}
      |> Project.changeset(%{
        name: "project-#{System.unique_integer([:positive])}",
        path: real_root!()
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

  defp generic_project!(domain \\ "presentation") do
    %Project{}
    |> Project.changeset(%{
      name: "project-#{System.unique_integer([:positive])}",
      path: real_root!(),
      domain: domain
    })
    |> Repo.insert!()
  end

  # A real directory without `.git`, private to each test. A path that does not exist makes the
  # builder's end-of-turn `git status` fail to even spawn, which is slow and flaky on Windows;
  # an existing non-repository takes the already tested "no git repository" branch instead.
  defp real_root! do
    root = Path.join(System.tmp_dir!(), "worker-#{System.unique_integer([:positive])}")
    File.mkdir_p!(root)
    on_exit(fn -> File.rm_rf(root) end)
    root
  end

  defp criterion_with_command!(task, text, command) do
    %Criterion{}
    |> Criterion.changeset(%{task_id: task.id, text: text, command: command, level: :executed})
    |> Repo.insert!()
  end

  defp criterion_without_command!(task, text) do
    %Criterion{}
    |> Criterion.changeset(%{task_id: task.id, text: text})
    |> Repo.insert!()
  end

  # A real git repository in a temporary directory, to prove the end-of-turn commit without
  # touching any real tree.
  defp git_root! do
    root = Path.join(System.tmp_dir!(), "worker-git-#{System.unique_integer([:positive])}")

    File.mkdir_p!(root)
    {:ok, _} = git(root, ["init"])
    {:ok, _} = git(root, ["config", "user.email", "factory@test.local"])
    {:ok, _} = git(root, ["config", "user.name", "Factory Test"])

    on_exit(fn -> File.rm_rf(root) end)
    root
  end

  defp git(root, args), do: Command.run(root, "git", args)

  defp write(root, path, content) do
    absolute = Path.join(root, path)
    File.mkdir_p!(Path.dirname(absolute))
    File.write!(absolute, content)
  end

  defp last_commit_subject(root) do
    {:ok, %{stdout: output}} = git(root, ["log", "-1", "--pretty=%s"])
    String.trim(output)
  end

  defp project_at!(root, domain \\ nil) do
    %Project{}
    |> Project.changeset(%{
      name: "project-git-#{System.unique_integer([:positive])}",
      path: root
    })
    |> then(&if domain, do: Ecto.Changeset.put_change(&1, :domain, domain), else: &1)
    |> Repo.insert!()
  end

  defp area!(task, path) do
    %Area{}
    |> Area.changeset(%{task_id: task.id, path: path})
    |> Repo.insert!()
  end

  defp read_doctrine!(path) do
    :factory
    |> Application.app_dir("priv")
    |> Path.join("doctrine/#{path}")
    |> File.read!()
  end

  defp report_levels(summary, levels) do
    %{
      type: :tool_use,
      id: "1",
      name: "report_result",
      arguments: %{"summary" => summary, "levels" => levels}
    }
  end

  defp level(criterion, level, passed, evidence \\ "ok") do
    %{"criterion" => criterion, "level" => level, "passed" => passed, "evidence" => evidence}
  end

  # Postgrex has no extension for `vector`, so the literal is spliced into the SQL.
  defp insert_chunk!(project_id, source, body) do
    literal = "[" <> Enum.map_join(EmbedderFake.vector(body), ",", &Float.to_string/1) <> "]"
    hash = Chunk.hash(body)

    SQL.query!(
      Repo,
      """
      INSERT INTO chunks (project_id, source, body, hash, embedding, inserted_at, updated_at)
      VALUES ($1, $2, $3, $4, '#{literal}'::vector, NOW(), NOW())
      """,
      [project_id, source, body, hash]
    )

    :ok
  end

  describe "doctrine_for/2 — routed by the project's track" do
    test "the software verifier is taught to fail a command-less criterion through `levels` (FAB-404.4)" do
      task = %TaskSchema{project: %Project{domain: "software"}}

      assert Worker.doctrine_for(task, :verifier) =~ "`levels`"
    end

    test "a non-software domain delivers the doctrine of priv/doctrine/generic/<agent>.md" do
      task = %TaskSchema{project: %Project{domain: "presentation"}}

      assert Worker.doctrine_for(task, :builder) == read_doctrine!("generic/builder.md")
      assert Worker.doctrine_for(task, :verifier) == read_doctrine!("generic/checker.md")

      assert Worker.doctrine_for(task, :reviewer) ==
               read_doctrine!("generic/generic-reviewer.md")
    end

    test "the software domain, and a missing one (nil), keep delivering builder/verifier/reviewer" do
      for domain <- ["software", nil] do
        task = %TaskSchema{project: %Project{domain: domain}}

        assert Worker.doctrine_for(task, :builder) == read_doctrine!("builder.md")
        assert Worker.doctrine_for(task, :verifier) == read_doctrine!("verifier.md")
        assert Worker.doctrine_for(task, :reviewer) == read_doctrine!("reviewer.md")
      end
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

    test "with relevant memory ingested, the message the provider receives cites its source",
         %{project: project} do
      insert_chunk!(
        project.id,
        "_management/DECISIONS.md#3",
        "we decided to use Postgres for everything."
      )

      {:ok, needle} = Fake.start(script: [Fake.response()])
      Application.put_env(:factory, :test_needle, needle)
      task = task!(project, %{status: :ready})

      assert :ok = Worker.execute(task.id, :builder)

      assert [request] = Fake.seen(needle)
      [initial_message] = request.messages

      assert initial_message.content =~ "_management/DECISIONS.md#3"
      assert initial_message.content =~ "we decided to use Postgres for everything."
    end

    test "completing a task feeds the memory: the NEXT dispatch cites the decision, once",
         %{project: project} do
      File.mkdir_p!(Path.join(project.path, "_management/tasks"))

      File.write!(
        Path.join(project.path, "_management/tasks/T-001-storage.md"),
        "# T-001 storage\n\n## Decision\n\nDates are stored as ISO-8601 strings, decided in T-001.\n"
      )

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

      {:ok, reviewer_needle} = Fake.start(script: approve)
      Application.put_env(:factory, :test_needle, reviewer_needle)
      done = task!(project, %{status: :in_review})
      assert :ok = Worker.execute(done.id, :reviewer)
      assert Repo.get!(TaskSchema, done.id).status == :done

      source = "_management/tasks/T-001-storage.md#Decision"
      chunks = fn -> Repo.all(from(c in Chunk, where: c.project_id == ^project.id)) end
      assert [%{source: ^source}] = Enum.filter(chunks.(), &(&1.source == source))
      count = length(chunks.())

      # Re-feeding the unchanged files neither duplicates nor re-embeds anything.
      assert %{inserted: 0, updated: 0, embedder_calls: 0} = Feed.run(project)
      assert length(chunks.()) == count

      {:ok, builder_needle} = Fake.start(script: [Fake.response()])
      Application.put_env(:factory, :test_needle, builder_needle)

      next =
        task!(project, %{
          status: :ready,
          title: "Dates stored as ISO-8601 strings",
          goal: "Dates are stored as ISO-8601 strings"
        })

      assert :ok = Worker.execute(next.id, :builder)
      assert [request] = Fake.seen(builder_needle)
      [initial_message] = request.messages
      assert initial_message.content =~ source
      assert initial_message.content =~ "ISO-8601 strings, decided in T-001"
    end

    test "without memory, the message is exactly the built prefix text", %{project: project} do
      {:ok, needle} = Fake.start(script: [Fake.response()])
      Application.put_env(:factory, :test_needle, needle)
      task = task!(project, %{status: :ready})

      assert :ok = Worker.execute(task.id, :builder)

      assert [request] = Fake.seen(needle)
      [initial_message] = request.messages

      {:ok, prefix_without_memory} =
        Factory.Dispatch.build(
          Repo.preload(task, [:project, :specialist, :areas, :criteria]),
          :builder,
          File.read!(Path.join(Application.app_dir(:factory, "priv"), "doctrine/builder.md")),
          model: "sonnet-5",
          memory: false
        )

      assert initial_message.content == prefix_without_memory.text

      assert initial_message.content ==
               Enum.map_join(prefix_without_memory.blocks, "\n\n", & &1.text)
    end

    test "a real dispatch announces its turns and every state change to a subscriber",
         %{project: project} do
      :ok = Factory.Events.subscribe()
      {:ok, needle} = Fake.start(script: [Fake.response()])
      Application.put_env(:factory, :test_needle, needle)
      task = task!(project, %{status: :ready})
      id = task.id

      assert :ok = Worker.execute(task.id, :builder)

      assert_receive {:factory, [:factory, :dispatch, :turn], %{cost_usd: _},
                      %{task_id: ^id, turn: 1}}

      assert_receive {:factory, [:factory, :task, :transition], _,
                      %{task_id: ^id, from: :ready, to: :in_progress}}

      assert_receive {:factory, [:factory, :task, :transition], _,
                      %{task_id: ^id, from: :in_progress, to: :in_testing}}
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
      :ok = Events.subscribe()
      task = task!(project, %{status: :ready})

      # `execute/2` blocks until the agent finishes or dies, so it runs in its own process.
      async = Task.async(fn -> Worker.execute(task.id, :builder) end)

      assert_receive {:in_flight, in_flight}, 2_000
      assert Enum.any?(in_flight, &(&1.task_id == task.id))

      assert :ok = AgentSupervisor.stop_agent(task.id)

      assert_receive {:factory, [:factory, :dispatch, :stop], _measurements, meta}, 2_000
      assert meta.task_id == task.id
      assert match?({:dead, _reason}, meta.outcome)
      assert :ok = Task.await(async)

      # `in_progress` is already dispatchable as :builder — no new transition needed.
      task_after = Repo.get!(TaskSchema, task.id)
      assert task_after.status == :in_progress
      assert Scheduler.role_by_status()[task_after.status] == :builder

      # The agent died BEFORE reporting: nothing half-written.
      assert count_usages(task.id) == 0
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

        assert {:blocked, motive} =
                 Worker.execute(task.id, @exception_role, verifier_agent: :always)

        assert motive =~ "the #{@exception_role} raised"

        blocked = Repo.get!(TaskSchema, task.id)
        assert blocked.status == :blocked
        assert blocked.attempts == 1

        assert [ladder] = Repo.all(from(c in Cycle, where: c.task_id == ^task.id))
        assert ladder.role == "ladder"
        refute_enqueued(worker: Worker, args: %{task_id: task.id, role: "builder"})
      end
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
      assert dispatch.injected_entries == ["elixir-phoenix", "legacy-change-safety"]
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
      # Nothing matches by stack or area; the builder still gets its `role-builder` entry.
      assert dispatch.injected_entries == ["legacy-change-safety"]
    end

    test "wires the REAL tools: a 'write' request really writes to disk",
         %{project: _project} do
      root =
        Path.join(System.tmp_dir!(), "worker-tools-#{System.unique_integer([:positive])}")

      File.mkdir_p!(Path.join(root, "lib"))
      on_exit(fn -> File.rm_rf(root) end)

      real_project =
        %Project{}
        |> Project.changeset(%{
          name: "real-project-#{System.unique_integer([:positive])}",
          path: root
        })
        |> Repo.insert!()

      task = task!(real_project, %{status: :ready})

      %Area{}
      |> Area.changeset(%{task_id: task.id, path: "lib/output.txt"})
      |> Repo.insert!()

      {:ok, needle} =
        Fake.start(
          script: [
            Fake.response(
              blocks: [
                %{
                  type: :tool_use,
                  id: "1",
                  name: "write",
                  arguments: %{"path" => "lib/output.txt", "content" => "real proof"}
                }
              ],
              stop_reason: :tool_use
            ),
            Fake.response()
          ]
        )

      Application.put_env(:factory, :test_needle, needle)

      assert :ok = Worker.execute(task.id, :builder)

      assert File.read!(Path.join(root, "lib/output.txt")) == "real proof"
    end

    test "the builder's end of turn commits the task's areas before in_testing, and the hash enters the report" do
      root = git_root!()
      write(root, "lib/a.ex", "code written by the builder")

      project = project_at!(root)
      task = task!(project, %{status: :ready, code: "T-200", title: "fix module a"})
      area!(task, "lib/a.ex")

      Application.put_env(:factory, :test_mode, :respond)

      assert :ok = Worker.execute(task.id, :builder)

      assert Repo.get!(TaskSchema, task.id).status == :in_testing
      assert last_commit_subject(root) == "T-200: fix module a"

      assert {:ok, %{code: 0, stdout: status}} = git(root, ["status", "--porcelain"])
      assert String.trim(status) == ""

      assert {:ok, hash} = Git.hash(root)
      assert [cycle] = Repo.all(from(c in Cycle, where: c.task_id == ^task.id))
      assert cycle.report =~ "Commit: `#{hash}`"
    end

    test "the task's markdown file, touched along with the areas, goes into the commit instead of refusing it" do
      root = git_root!()
      write(root, "lib/a.ex", "code written by the builder")
      # The builder normally touches its OWN task file, which is not in `areas`.
      write(root, "_management/tasks/T-300-fix-module-a.md", "# T-300\n\nNotes.\n")

      project = project_at!(root)
      task = task!(project, %{status: :ready, code: "T-300", title: "fix module a"})
      area!(task, "lib/a.ex")

      Application.put_env(:factory, :test_mode, :respond)

      assert :ok = Worker.execute(task.id, :builder)

      assert Repo.get!(TaskSchema, task.id).status == :in_testing
      assert last_commit_subject(root) == "T-300: fix module a"

      # Both files were committed: nothing is left outside the commit.
      assert {:ok, %{code: 0, stdout: status}} = git(root, ["status", "--porcelain"])
      assert String.trim(status) == ""

      assert {:ok, hash} = Git.hash(root)
      assert [cycle] = Repo.all(from(c in Cycle, where: c.task_id == ^task.id))
      assert cycle.report =~ "Commit: `#{hash}`"
    end

    test "with no change in the areas (the agent already committed), it goes on with no error and no new commit" do
      root = git_root!()
      write(root, "lib/a.ex", "code already committed")
      {:ok, _} = git(root, ["add", "--", "lib/a.ex"])
      {:ok, _} = git(root, ["commit", "-m", "base"])

      project = project_at!(root)
      task = task!(project, %{status: :ready, code: "T-201", title: "task without changes"})
      area!(task, "lib/a.ex")

      Application.put_env(:factory, :test_mode, :respond)

      assert :ok = Worker.execute(task.id, :builder)

      assert Repo.get!(TaskSchema, task.id).status == :in_testing
      assert last_commit_subject(root) == "base"
    end

    @tag :capture_log
    test "a change outside the areas refuses the commit and the task goes BACK to the builder with the motive" do
      root = git_root!()
      write(root, "lib/a.ex", "declared")

      project = project_at!(root)
      task = task!(project, %{status: :ready, code: "T-202", title: "task with a leak"})
      area!(task, "lib/a.ex")

      write(root, "lib/outside.ex", "outside the area, by mistake")
      Application.put_env(:factory, :test_mode, :respond)

      assert :ok = Worker.execute(task.id, :builder)

      # Not delivered: never reaches testing, counts an attempt and the builder is enqueued.
      reloaded = Repo.get!(TaskSchema, task.id)
      assert reloaded.status == :in_progress
      assert reloaded.attempts == 2
      assert {:ok, %{code: 128}} = git(root, ["rev-parse", "HEAD"])

      assert [cycle] = Repo.all(from(c in Cycle, where: c.task_id == ^task.id))
      assert cycle.outcome == "commit_refused"
      assert cycle.report =~ "commit refused: changes outside the task's areas: lib/outside.ex"
      assert_enqueued(worker: Worker, args: %{task_id: task.id, role: "builder"})
    end

    # R-N1, item 7: an area that matches no file (`package-lock.json` never written) makes
    # `git add` refuse the whole commit, and the work stayed loose in the shared tree while the
    # task went on to testing — where the neighbours were judged by it.
    @tag :capture_log
    test "a commit git refuses leaves the work loose: the task goes BACK to the builder with git's output, not to testing" do
      root = git_root!()
      write(root, "lib/a.ex", "declared")

      project = project_at!(root)
      task = task!(project, %{status: :ready, code: "T-210", title: "lockfile never written"})
      area!(task, "lib/a.ex")
      area!(task, "package-lock.json")

      Application.put_env(:factory, :test_mode, :respond)

      assert :ok = Worker.execute(task.id, :builder)

      reloaded = Repo.get!(TaskSchema, task.id)
      assert reloaded.status == :in_progress
      assert reloaded.attempts == 2
      assert [cycle] = Repo.all(from(c in Cycle, where: c.task_id == ^task.id))
      assert cycle.outcome == "commit_refused"
      assert cycle.report =~ "git did not commit"
      assert cycle.report =~ "package-lock.json"
      assert_enqueued(worker: Worker, args: %{task_id: task.id, role: "builder"})
    end

    @tag :capture_log
    test "a refused commit inside the RUNNING builder job still enqueues the next builder job" do
      root = git_root!()
      write(root, "lib/a.ex", "declared")

      project = project_at!(root)
      task = task!(project, %{status: :ready, code: "T-206", title: "refused while executing"})
      area!(task, "lib/a.ex")
      write(root, "lib/outside.ex", "outside the area")

      # The job that is running this very builder: under `executing` it used to swallow the
      # requeue through the unique constraint.
      {:ok, running} = Oban.insert(Worker.new_job(task.id, :builder))

      Repo.update_all(from(j in Oban.Job, where: j.id == ^running.id),
        set: [state: "executing", attempted_at: DateTime.utc_now()]
      )

      Application.put_env(:factory, :test_mode, :respond)

      assert :ok = Worker.execute(task.id, :builder)

      assert Repo.get!(TaskSchema, task.id).status == :in_progress

      waiting =
        Repo.all(
          from(j in Oban.Job,
            where: j.worker == "Factory.Queue.Worker" and j.state == "available",
            select: j.args
          )
        )

      assert %{"task_id" => task.id, "role" => "builder"} in waiting
    end

    test "a parallel sibling's uncommitted work neither refuses this commit nor enters it" do
      root = git_root!()
      write(root, "lib/a.ex", "mine")
      write(root, "lib/b.ex", "the sibling's work in progress")

      project = project_at!(root)
      task = task!(project, %{status: :ready, code: "T-208", title: "mine"})
      area!(task, "lib/a.ex")
      sibling = task!(project, %{status: :in_progress, code: "T-209", title: "sibling"})
      area!(sibling, "lib/b.ex")

      Application.put_env(:factory, :test_mode, :respond)

      assert :ok = Worker.execute(task.id, :builder)

      assert Repo.get!(TaskSchema, task.id).status == :in_testing
      assert last_commit_subject(root) == "T-208: mine"
      assert {:ok, %{code: 0, stdout: status}} = git(root, ["status", "--porcelain"])
      assert status =~ "lib/b.ex"
      refute status =~ "lib/a.ex"
    end

    test "the phase audit's untracked report does not refuse the next task's commit" do
      root = git_root!()
      write(root, "lib/a.ex", "declared")
      write(root, "_management/security/phase-v1.md", "# audit")

      project = project_at!(root)
      task = task!(project, %{status: :ready, code: "T-207", title: "after the audit"})
      area!(task, "lib/a.ex")

      Application.put_env(:factory, :test_mode, :respond)

      assert :ok = Worker.execute(task.id, :builder)

      assert Repo.get!(TaskSchema, task.id).status == :in_testing
      assert {:ok, %{code: 0, stdout: status}} = git(root, ["status", "--porcelain"])
      assert String.trim(status) == ""
    end

    @tag :capture_log
    test "a refused commit on the last attempt blocks the task instead of sending it back" do
      root = git_root!()
      write(root, "lib/a.ex", "declared")
      write(root, "lib/outside.ex", "outside the area")

      project = project_at!(root)
      task = task!(project, %{status: :in_progress, attempts: 3, code: "T-205", title: "stuck"})
      area!(task, "lib/a.ex")

      Application.put_env(:factory, :test_mode, :respond)

      assert :ok = Worker.execute(task.id, :builder)

      assert Repo.get!(TaskSchema, task.id).status in [:blocked, :cancelled]
      refute_enqueued(worker: Worker, args: %{task_id: task.id, role: "builder"})
    end

    test "with __pycache__ generated and the initial .gitignore, the commit passes" do
      root = git_root!()
      write(root, ".gitignore", PlanTask.default_gitignore())
      {:ok, _} = git(root, ["add", "--", ".gitignore"])
      {:ok, _} = git(root, ["commit", "-m", "init"])
      write(root, "lib/a.ex", "code")
      write(root, "lib/__pycache__/x.pyc", "bytecode")

      project = project_at!(root)
      task = task!(project, %{status: :ready, code: "T-206", title: "with cache"})
      area!(task, "lib/a.ex")

      Application.put_env(:factory, :test_mode, :respond)

      assert :ok = Worker.execute(task.id, :builder)

      assert Repo.get!(TaskSchema, task.id).status == :in_testing
      assert last_commit_subject(root) == "T-206: with cache"
    end

    @tag :capture_log
    test "the REVIEWER does not take a task to done while its areas hold uncommitted work" do
      root = git_root!()
      write(root, "lib/a.ex", "loose work, never committed")

      project = project_at!(root)
      task = task!(project, %{status: :in_review, code: "T-207", title: "loose"})
      area!(task, "lib/a.ex")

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

      assert :ok = Worker.execute(task.id, :reviewer)

      assert Repo.get!(TaskSchema, task.id).status == :in_progress
      assert [cycle] = Repo.all(from(c in Cycle, where: c.task_id == ^task.id))
      assert cycle.outcome == "uncommitted_work"
      assert cycle.report =~ "lib/a.ex"
    end

    @tag :capture_log
    test "a secret written by the builder blocks the task, commits nothing and records where, not the value" do
      root = git_root!()
      key = "AKIA" <> "ABCDEFGHIJKLMNOP"
      write(root, "lib/a.ex", "ok\nkey = \"#{key}\"\n")

      project = project_at!(root)
      task = task!(project, %{status: :ready, code: "T-204", title: "leaky task"})
      area!(task, "lib/a.ex")

      Application.put_env(:factory, :test_mode, :respond)

      assert :ok = Worker.execute(task.id, :builder)

      assert Repo.get!(TaskSchema, task.id).status == :blocked
      assert {:ok, %{code: 128}} = git(root, ["rev-parse", "HEAD"])

      cycles = Repo.all(from(c in Cycle, where: c.task_id == ^task.id))
      assert Enum.any?(cycles, &(&1.report =~ "lib/a.ex:2 (aws_key)"))
      refute Enum.any?(cycles, &(&1.report =~ key))
    end

    @tag :capture_log
    test "without a git repository the commit failure only warns and the task goes on" do
      root =
        Path.join(System.tmp_dir!(), "worker-no-git-#{System.unique_integer([:positive])}")

      File.mkdir_p!(Path.join(root, "lib"))
      on_exit(fn -> File.rm_rf(root) end)

      project = project_at!(root)
      task = task!(project, %{status: :ready, code: "T-203", title: "no repository"})
      area!(task, "lib/a.ex")

      Application.put_env(:factory, :test_mode, :respond)

      assert :ok = Worker.execute(task.id, :builder)

      assert Repo.get!(TaskSchema, task.id).status == :in_testing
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
      :ok = Events.subscribe()
      task = task!(project, %{status: :ready})

      async = Task.async(fn -> Worker.execute(task.id, :builder) end)

      # Turn 1 requests the tool; turn 2 finds the script exhausted and hangs — by then the
      # turn-1 report_result has already run.
      assert_receive {:in_flight, _}, 2_000
      assert_receive {:in_flight, in_flight}, 2_000
      assert Enum.any?(in_flight, &(&1.task_id == task.id))

      assert :ok = AgentSupervisor.stop_agent(task.id)

      assert_receive {:factory, [:factory, :dispatch, :stop], _measurements, meta}, 2_000
      assert match?({:dead, _reason}, meta.outcome)
      assert :ok = Task.await(async)

      assert Repo.get!(TaskSchema, task.id).status == :in_progress
      assert Repo.all(from(c in Cycle, where: c.task_id == ^task.id)) == []
      assert count_usages(task.id) == 0
    end

    defp approving_reviewer do
      [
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
    end

    test "the reviewer's message carries the task's committed diff; without commits, no block" do
      root = git_root!()
      write(root, "lib/a.ex", "code the reviewer must see
")
      assert {:ok, %{code: 0}} = git(root, ["add", "--", "lib/a.ex"])
      assert {:ok, %{code: 0}} = git(root, ["commit", "-m", "T-300: add module a"])

      project = project_at!(root)
      task = task!(project, %{status: :in_review, code: "T-300", title: "add module a"})
      area!(task, "lib/a.ex")
      {:ok, needle} = Fake.start(script: approving_reviewer())
      Application.put_env(:factory, :test_needle, needle)

      assert :ok = Worker.execute(task.id, :reviewer)

      assert [request | _] = Fake.seen(needle)
      [message] = request.messages
      assert message.content =~ "<diff commits="
      assert message.content =~ "+code the reviewer must see"

      bare = task!(project, %{status: :in_review, code: "T-301", title: "no commits"})
      area!(bare, "lib/a.ex")
      {:ok, needle2} = Fake.start(script: approving_reviewer())
      Application.put_env(:factory, :test_needle, needle2)

      assert :ok = Worker.execute(bare.id, :reviewer)

      assert [request2 | _] = Fake.seen(needle2)
      [message2] = request2.messages
      refute message2.content =~ "<diff commits="
    end

    test "the reviewer's diff leaves out another task's commit in the same file and says so" do
      root = git_root!()

      commit_file = fn content, subject ->
        write(root, "lib/a.ex", content)
        assert {:ok, %{code: 0}} = git(root, ["add", "--", "lib/a.ex"])
        assert {:ok, %{code: 0}} = git(root, ["commit", "-m", subject])
      end

      commit_file.("x0\nkeep\nkeep\ny0\n", "T-310: base")
      commit_file.("x1\nkeep\nkeep\ny0\n", "T-310: first")
      commit_file.("x1\nkeep\nkeep\ny-FROM-T-311\n", "T-311: other task")
      commit_file.("x2\nkeep\nkeep\ny-FROM-T-311\n", "T-310: second")

      project = project_at!(root)
      task = task!(project, %{status: :in_review, code: "T-310", title: "first"})
      area!(task, "lib/a.ex")
      {:ok, needle} = Fake.start(script: approving_reviewer())
      Application.put_env(:factory, :test_needle, needle)

      assert :ok = Worker.execute(task.id, :reviewer)

      assert [request | _] = Fake.seen(needle)
      [message] = request.messages
      assert message.content =~ "[other commits changed these paths"
      assert message.content =~ "+x2"
      refute message.content =~ "+y-FROM-T-311"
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

    test "a LOW finding does not fail the task: it goes to done", %{project: project} do
      low = "[low] uv.lock — lockfile left untracked"

      assert review!(project, [report("[conformance] conforming
" <> low)]) ==
               {:done, "approved"}
    end

    test "a MEDIUM finding fails the task", %{project: project} do
      medium = "[medium] lib/a.ex:3 — missing guard"

      assert review!(project, [report("[conformance] conforming
" <> medium)]) ==
               {:in_progress, "defects"}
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

    # FAB-404.2 + Q08(g) lote 4: a command criterion that cannot run proves nothing and no rework
    # fixes it; the exit is the single `exhausted/3` - a task already replanned is blocked.
    for {track, domain} <- [software: "software", generic: "presentation"] do
      @unrunnable_domain domain

      test "VERIFIER (#{track}): a criterion command that cannot run BLOCKS a task already replanned, with a motive" do
        project = generic_project!(@unrunnable_domain)
        origin = task!(project, %{status: :cancelled})

        task =
          task!(project, %{status: :in_testing, attempts: 0, replanned_from_id: origin.id})

        criterion_with_command!(task, "it downloads", "curl http://example.invalid")

        {:ok, needle} = Fake.start(script: [Fake.response()])
        Application.put_env(:factory, :test_needle, needle)

        assert :ok = Worker.execute(task.id, :verifier)

        assert Repo.get!(TaskSchema, task.id).status == :blocked
        refute_enqueued(worker: Worker, args: %{task_id: task.id, role: "builder"})

        # No second replan: the gate's own cycle carries the motive, then the ladder blocks.
        assert [cycle, ladder] =
                 Repo.all(from(c in Cycle, where: c.task_id == ^task.id, order_by: c.id))

        assert cycle.role == "verifier"
        assert cycle.outcome == "criterion_unrunnable"
        assert ladder.role == "ladder"
        assert ladder.report =~ "already the result of a replan"
        assert ladder.report =~ "criterion command could not run: curl http://example.invalid"

        assert cycle.report =~
                 "criterion command could not run: curl http://example.invalid (binary_not_allowed)"
      end
    end

    # FAB-403.5: the project's suite (ci.json, stage `tests`) runs in the verifier gate even
    # though no criterion of the task asks for it.
    defp python_like_root!(tests_command) do
      root = git_root!()
      write(root, "pyproject.toml", "[project]")

      write(
        root,
        "_management/ci.json",
        Jason.encode!(%{"stages" => [%{"name" => "tests", "command" => tests_command}]})
      )

      root
    end

    test "VERIFIER: a failing project suite REJECTS the task and hands the output to the builder" do
      root = python_like_root!("git cat-file -t 0000000000")
      task = task!(project_at!(root), %{status: :in_testing, attempts: 0})
      criterion_with_command!(task, "the repo exists", "git rev-parse --git-dir")

      {:ok, needle} = Fake.start(script: [Fake.response()])
      Application.put_env(:factory, :test_needle, needle)

      assert :ok = Worker.execute(task.id, :verifier)

      assert Repo.get!(TaskSchema, task.id).status == :in_progress
      assert [cycle] = Repo.all(from(c in Cycle, where: c.task_id == ^task.id))
      assert cycle.outcome == "criterion_failed"
      assert cycle.report =~ "[implicit]"
      assert cycle.report =~ "git cat-file -t 0000000000"
      assert cycle.report =~ "FAILED"
      assert_enqueued(worker: Worker, args: %{task_id: task.id, role: "builder"})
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

      assert {:blocked, motive} = Worker.execute(task.id, :verifier)
      assert motive =~ "the verifier raised: "
      assert motive =~ "the cycle row was refused"

      blocked = Repo.get!(TaskSchema, task.id)
      assert blocked.status == :blocked
      assert blocked.attempts == 1
      assert [ladder] = Repo.all(from(c in Cycle, where: c.task_id == ^task.id))
      assert ladder.role == "ladder"

      assert_receive {:factory, [:factory, :dispatch, :stop], _m, %{outcome: :error}}, 2_000
      refute_enqueued(worker: Worker, args: %{task_id: task.id, role: "builder"})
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

    # R-N2: a command whose output is not UTF-8 (what `cmd` in pt-BR prints for a missing
    # program, in CP850) rejects the task like any failed criterion; it does not take the gate down.
    test "VERIFIER: a failed criterion whose output is not UTF-8 goes back to the builder with the cycle recorded" do
      root = git_root!()

      write(
        root,
        "bytes.js",
        "process.stdout.write(Buffer.concat([Buffer.from(\"'vitest' n\"), " <>
          "Buffer.from([0xc6]), Buffer.from('o '), Buffer.from([0x82]), " <>
          "Buffer.from(' reconhecido')]));\nprocess.exitCode = 1;\n"
      )

      task = task!(project_at!(root), %{status: :in_testing, attempts: 1})
      criterion_with_command!(task, "the suite runs", "node bytes.js")
      key = {Worker, :exception_walls, task.id, :verifier}
      on_exit(fn -> :persistent_term.erase(key) end)

      assert :ok = Worker.execute(task.id, :verifier)

      assert Repo.get!(TaskSchema, task.id).status == :in_progress
      assert :persistent_term.get(key, :gone) == :gone
      assert [cycle] = Repo.all(from(c in Cycle, where: c.task_id == ^task.id))
      assert cycle.outcome == "criterion_failed"
      assert String.valid?(cycle.report)
      assert cycle.report =~ "'vitest' n\uFFFDo \uFFFD reconhecido"
      assert_enqueued(worker: Worker, args: %{task_id: task.id, role: "builder"})
    end

    test "VERIFIER: a passing project suite approves, and a suite identical to the criterion runs once" do
      root = python_like_root!("git rev-parse --git-dir")
      task = task!(project_at!(root), %{status: :in_testing, attempts: 0})
      criterion_with_command!(task, "the repo exists", "git rev-parse --git-dir")

      {:ok, needle} = Fake.start(script: [Fake.response()])
      Application.put_env(:factory, :test_needle, needle)

      assert :ok = Worker.execute(task.id, :verifier)

      assert Repo.get!(TaskSchema, task.id).status == :in_review
      assert [cycle] = Repo.all(from(c in Cycle, where: c.task_id == ^task.id))
      assert cycle.outcome == "approved"
      assert cycle.report =~ "same command already run above"
    end

    test "VERIFIER: no `tests` stage declared means no implicit suite (no guessing from markers)" do
      root = git_root!()
      write(root, "pyproject.toml", "[project]")
      task = task!(project_at!(root), %{status: :in_testing, attempts: 0})
      criterion_with_command!(task, "the repo exists", "git rev-parse --git-dir")

      {:ok, needle} = Fake.start(script: [Fake.response()])
      Application.put_env(:factory, :test_needle, needle)

      assert :ok = Worker.execute(task.id, :verifier)

      assert Repo.get!(TaskSchema, task.id).status == :in_review
      assert [cycle] = Repo.all(from(c in Cycle, where: c.task_id == ^task.id))
      refute cycle.report =~ "[implicit]"
    end

    test "a failed VERIFIER with attempts: 3 -> blocked, no new builder enqueued" do
      project = generic_project!()
      task = task!(project, %{status: :in_testing, attempts: 3})
      criterion_without_command!(task, "the button opens the modal")

      {:ok, needle} = Fake.start(script: silent_verifier_script())
      Application.put_env(:factory, :test_needle, needle)

      assert :ok = Worker.execute(task.id, :verifier)

      # Fails by omission (missing_label), but attempts are exhausted: it blocks instead of
      # going back to in_progress, and no builder is enqueued.
      assert Repo.get!(TaskSchema, task.id).status == :blocked
      # the gate's own cycle, plus the `ladder` cycle that records why the task blocked
      assert [cycle] =
               Repo.all(from(c in Cycle, where: c.task_id == ^task.id and c.role == "verifier"))

      assert cycle.outcome == "missing_label"
      refute_enqueued(worker: Worker, args: %{task_id: task.id, role: "builder"})
    end

    test "a failed VERIFIER with attempts: 2 -> stays in_progress, builder enqueued" do
      project = generic_project!()
      task = task!(project, %{status: :in_testing, attempts: 2})
      criterion_without_command!(task, "the button opens the modal")

      {:ok, needle} = Fake.start(script: silent_verifier_script())
      Application.put_env(:factory, :test_needle, needle)

      assert :ok = Worker.execute(task.id, :verifier)

      assert Repo.get!(TaskSchema, task.id).status == :in_progress
      assert [cycle] = Repo.all(from(c in Cycle, where: c.task_id == ^task.id))
      assert cycle.outcome == "missing_label"
      assert_enqueued(worker: Worker, args: %{task_id: task.id, role: "builder"})
    end

    # FAB-404.4: the mechanical pass runs BEFORE any session, and the model only comes in for
    # what no command can decide.
    defp verifier_dispatch(task) do
      Repo.one!(
        from(d in Dispatch,
          join: c in Cycle,
          on: c.id == d.cycle_id,
          where: c.task_id == ^task.id and c.role == "verifier"
        )
      )
    end

    defp verifier_task!(criteria, attrs \\ %{}) do
      root = git_root!()
      write(root, "ok.js", "process.exit(0)")
      write(root, "bad.js", "process.exit(1)")

      write(
        root,
        "count.js",
        "require('fs').appendFileSync('count.txt', 'x\\n'); process.exit(0)"
      )

      write(
        root,
        "suite.js",
        "require('fs').appendFileSync('suite.txt', 'x\\n'); process.exit(0)"
      )

      project =
        case attrs[:domain] do
          nil -> project_at!(root)
          domain -> project_at!(root, domain)
        end

      task = task!(project, %{status: :in_testing, attempts: 0})

      for {text, command} <- criteria do
        if command,
          do: criterion_with_command!(task, text, command),
          else: criterion_without_command!(task, text)
      end

      {task, root}
    end

    defp script!(blocks_then_end) do
      {:ok, needle} = Fake.start(script: blocks_then_end)
      Application.put_env(:factory, :test_needle, needle)
      needle
    end

    test "VERIFIER (software): every criterion with a passing command is decided with NO model session" do
      {task, _root} = verifier_task!([{"it runs", "node ok.js"}])
      needle = script!([Fake.response()])

      assert :ok = Worker.execute(task.id, :verifier)

      assert Repo.get!(TaskSchema, task.id).status == :in_review
      assert Fake.seen(needle) == []

      dispatch = verifier_dispatch(task)
      assert dispatch.model == "none"
      assert dispatch.turns == 0

      assert [cycle] = Repo.all(from(c in Cycle, where: c.task_id == ^task.id))
      assert cycle.outcome == "approved"
      assert cycle.report =~ "decided by the mechanical pass, no model session"
      assert cycle.report =~ "it runs"
    end

    test "VERIFIER (software): a failing command rejects with NO model session" do
      {task, _root} = verifier_task!([{"it runs", "node bad.js"}])
      needle = script!([Fake.response()])

      assert :ok = Worker.execute(task.id, :verifier)

      assert Repo.get!(TaskSchema, task.id).status == :in_progress
      assert Fake.seen(needle) == []
      assert [cycle] = Repo.all(from(c in Cycle, where: c.task_id == ^task.id))
      assert cycle.outcome == "criterion_failed"
    end

    test "VERIFIER (software): a criterion without a command calls the agent ONCE, with the mechanical pass in the message" do
      {task, _root} = verifier_task!([{"it runs", "node ok.js"}, {"it reads well", nil}])
      needle = script!(silent_verifier_script())

      assert :ok = Worker.execute(task.id, :verifier)

      assert [request | _] = Fake.seen(needle)
      [%{content: message}] = request.messages
      assert message =~ "<mechanical-pass>"
      assert message =~ "</mechanical-pass>"
      assert message =~ "node ok.js"
      # at the END, after the cacheable prefix
      assert String.ends_with?(String.trim_trailing(message), "</mechanical-pass>")

      # a missing label does not reject on the software track
      assert Repo.get!(TaskSchema, task.id).status == :in_review
    end

    # FAB-404.4 — a session that closed without a verdict is not a verdict.
    defp silent_verifier_script, do: reviewer_script([conformance_report("looked at it")], "done")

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

    test "VERIFIER: a report with a `blocker` and no failed label goes to the planner with the blocker's text" do
      {task, _root} = verifier_task!([{"it runs", "node ok.js"}, {"it reads well", nil}])

      needle =
        script!([
          Fake.response(
            blocks: [
              %{
                type: :tool_use,
                id: "1",
                name: "report_result",
                arguments: %{
                  "summary" => "cannot prove it",
                  "blocker" => "criterion 2 contradicts criterion 1"
                }
              }
            ],
            stop_reason: :tool_use
          ),
          Fake.response(),
          plan_response(2)
        ])

      assert :ok = Worker.execute(task.id, :verifier)

      assert Repo.get!(TaskSchema, task.id).status == :cancelled
      assert [_verifier_request, _closing_request, planner_request] = Fake.seen(needle)
      assert inspect(planner_request.messages) =~ "criterion 2 contradicts criterion 1"
      assert [gate | _] = cycles_of(task)
      assert gate.outcome == "criterion_unprovable"
    end

    test "VERIFIER (software): the agent labelling the command-less criterion passed: false rejects" do
      {task, _root} = verifier_task!([{"it runs", "node ok.js"}, {"it reads well", nil}])

      script!([
        Fake.response(
          blocks: [
            report_levels("read it", [level("it reads well", "inspected", false)])
          ],
          stop_reason: :tool_use
        ),
        Fake.response()
      ])

      assert :ok = Worker.execute(task.id, :verifier)

      assert Repo.get!(TaskSchema, task.id).status == :in_progress
      assert [cycle] = Repo.all(from(c in Cycle, where: c.task_id == ^task.id))
      assert cycle.outcome == "criterion_failed"
    end

    test "VERIFIER (generic): a command-less criterion calls the agent, with the block in the message" do
      {task, _root} =
        verifier_task!([{"it runs", "node ok.js"}, {"it looks right", nil}],
          domain: "presentation"
        )

      needle = script!(silent_verifier_script())

      assert :ok = Worker.execute(task.id, :verifier)

      assert [request | _] = Fake.seen(needle)
      [%{content: message}] = request.messages
      assert message =~ "<mechanical-pass>"
      # the generic track still needs a label: absent here
      assert [cycle] = Repo.all(from(c in Cycle, where: c.task_id == ^task.id))
      assert cycle.outcome == "missing_label"
    end

    test "VERIFIER (generic): a failing command is decided by the machine, with its own motive and NO agent" do
      {task, _root} =
        verifier_task!([{"it runs", "node bad.js"}, {"it looks right", nil}],
          domain: "presentation"
        )

      needle = script!([Fake.response()])

      assert :ok = Worker.execute(task.id, :verifier)

      assert Fake.seen(needle) == []
      assert Repo.get!(TaskSchema, task.id).status == :in_progress
      assert [cycle] = Repo.all(from(c in Cycle, where: c.task_id == ^task.id))
      assert cycle.outcome == "criterion_failed"
    end

    test "VERIFIER: a gate the machine decides alone never searches the memory; with an agent, it cites it" do
      {task, _root} = verifier_task!([{"it runs", "node bad.js"}])

      insert_chunk!(
        task.project_id,
        "_management/DECISIONS.md#9",
        "an old decision on bad scripts."
      )

      script!([Fake.response()])

      assert :ok = Worker.execute(task.id, :verifier)
      assert :persistent_term.get(Context.memo_key(task.id), :none) == :none

      {task2, _root} = verifier_task!([{"it runs", "node ok.js"}])

      insert_chunk!(
        task2.project_id,
        "_management/DECISIONS.md#9",
        "an old decision on bad scripts."
      )

      needle = script!([Fake.response()])

      assert :ok = Worker.execute(task2.id, :verifier, verifier_agent: :always)
      assert [request] = Fake.seen(needle)
      assert [%{content: message}] = request.messages
      assert message =~ "_management/DECISIONS.md#9"
    end

    test "VERIFIER: `verifier_agent: :always` calls the agent even when the machine decides alone" do
      {task, _root} = verifier_task!([{"it runs", "node ok.js"}])
      needle = script!([Fake.response()])

      assert :ok = Worker.execute(task.id, :verifier, verifier_agent: :always)

      assert [request] = Fake.seen(needle)
      assert [%{content: message}] = request.messages
      assert message =~ "<mechanical-pass>"
      assert verifier_dispatch(task).model == "haiku-4.5"
      assert Repo.get!(TaskSchema, task.id).status == :in_review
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

    test "VERIFIER: the criterion commands and the project suite run ONCE per verification" do
      {task, root} = verifier_task!([{"counts", "node count.js"}, {"it reads well", nil}])

      write(
        root,
        "_management/ci.json",
        Jason.encode!(%{"stages" => [%{"name" => "tests", "command" => "node suite.js"}]})
      )

      write(root, "package.json", "{}")
      script!(silent_verifier_script())

      assert :ok = Worker.execute(task.id, :verifier)

      assert File.read!(Path.join(root, "count.txt")) == "x\n"
      assert File.read!(Path.join(root, "suite.txt")) == "x\n"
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

    # FAB-404.6 — a reviewer that closes with no verdict reviewed nothing.
    defp reviewer_script(first_blocks, final_text) do
      [
        Fake.response(blocks: first_blocks, stop_reason: :tool_use),
        Fake.response(blocks: [%{type: :text, text: final_text}])
      ]
    end

    defp conformance_report(text \\ "[conformance] conforming") do
      %{type: :tool_use, id: "1", name: "report_result", arguments: %{"summary" => text}}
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

    test "a finding drafted in an intermediate turn and absent from the final message and the reports approves",
         %{project: project} do
      script = [
        Fake.response(
          blocks: [
            %{type: :text, text: "[high] lib/a.ex:3 — a draft I retract"},
            conformance_report()
          ],
          stop_reason: :tool_use
        ),
        Fake.response(blocks: [%{type: :text, text: "On reflection there is nothing to report."}])
      ]

      {:ok, needle} = Fake.start(script: script)
      Application.put_env(:factory, :test_needle, needle)
      task = task!(project, %{status: :in_review, attempts: 1})

      assert :ok = Worker.execute(task.id, :reviewer)

      assert Repo.get!(TaskSchema, task.id).status == :done
    end

    # FAB-404.6 — under the CLI one response holds every turn's blocks; the conclusion is only
    # what comes after the last tool call.
    defp full_agent_session(blocks) do
      Application.put_env(:factory, :provider, FullAgentTestProvider)
      {:ok, needle} = Fake.start(script: [Fake.response(blocks: blocks)])
      Application.put_env(:factory, :test_needle, needle)
    end

    defp tool_call, do: %{type: :tool_use, id: "9", name: "read", arguments: %{}}

    test "full_agent: a finding drafted before the last tool call and retracted in the final answer approves",
         %{project: project} do
      full_agent_session([
        %{type: :text, text: "- [high] lib/a.ex:3 — a draft I retract"},
        tool_call(),
        %{type: :text, text: "[conformance] conforming
No findings."}
      ])

      task = task!(project, %{status: :in_review, attempts: 1})

      assert :ok = Worker.execute(task.id, :reviewer)

      reloaded = Repo.get!(TaskSchema, task.id)
      assert reloaded.status == :done
      assert reloaded.attempts == 1
    end

    test "a conforming line and then a nonconforming one with a medium dash rejects (FAB-404.6)",
         %{project: project} do
      script =
        reviewer_script(
          [
            conformance_report("[conformance] conforming
[conformance] nonconforming – returns 200, asked 201")
          ],
          "done"
        )

      {:ok, needle} = Fake.start(script: script)
      Application.put_env(:factory, :test_needle, needle)
      task = task!(project, %{status: :in_review, attempts: 1})

      assert :ok = Worker.execute(task.id, :reviewer)

      assert Repo.get!(TaskSchema, task.id).status == :in_progress
    end

    test "a negated conformance line with no finding rejects, and its reason reaches the cycle report (FAB-404.6)",
         %{project: project} do
      script =
        reviewer_script(
          [conformance_report("[conformance] not conforming — returns 200, asked 201")],
          "done"
        )

      {:ok, needle} = Fake.start(script: script)
      Application.put_env(:factory, :test_needle, needle)
      task = task!(project, %{status: :in_review, attempts: 1})

      assert :ok = Worker.execute(task.id, :reviewer)

      assert Repo.get!(TaskSchema, task.id).status == :in_progress
      cycles = Repo.all(from(c in Cycle, where: c.task_id == ^task.id))
      assert Enum.any?(cycles, &(&1.report =~ "returns 200, asked 201"))
    end

    test "a conforming line with a justification approves in the first session (FAB-404.6)",
         %{project: project} do
      script =
        reviewer_script(
          [conformance_report("[conformance] conforming — matches the three criteria")],
          "done"
        )

      {:ok, needle} = Fake.start(script: script)
      Application.put_env(:factory, :test_needle, needle)
      task = task!(project, %{status: :in_review, attempts: 1})

      assert :ok = Worker.execute(task.id, :reviewer)

      assert Repo.get!(TaskSchema, task.id).status == :done
    end

    test "full_agent: a finding in the FINAL answer rejects", %{project: project} do
      full_agent_session([
        tool_call(),
        %{type: :text, text: "- [high] lib/a.ex:3 — real
[conformance] conforming"}
      ])

      task = task!(project, %{status: :in_review, attempts: 1})

      assert :ok = Worker.execute(task.id, :reviewer)
      assert Repo.get!(TaskSchema, task.id).status == :in_progress
    end

    test "full_agent: the fenced report_result block in the final answer is read; on model_endpoint a mid-session one is not",
         %{project: project} do
      fenced = fn marker ->
        "```report_result
" <> Jason.encode!(%{"summary" => marker}) <> "
```"
      end

      full_agent_session([
        tool_call(),
        %{type: :text, text: "[conformance] conforming
" <> fenced.("FENCED-FINAL")}
      ])

      task = task!(project, %{status: :in_review, attempts: 1})
      assert :ok = Worker.execute(task.id, :reviewer)
      assert [cycle] = Repo.all(from(c in Cycle, where: c.task_id == ^task.id))
      assert cycle.report =~ "FENCED-FINAL"

      Application.put_env(:factory, :provider, TestProvider)

      {:ok, needle} =
        Fake.start(
          script:
            reviewer_script(
              [%{type: :text, text: fenced.("FENCED-MIDDLE")}, conformance_report()],
              "[conformance] conforming"
            )
        )

      Application.put_env(:factory, :test_needle, needle)
      other = task!(project, %{status: :in_review, attempts: 1})
      assert :ok = Worker.execute(other.id, :reviewer)
      assert [cycle2] = Repo.all(from(c in Cycle, where: c.task_id == ^other.id))
      refute cycle2.report =~ "FENCED-MIDDLE"
    end

    test "a finding written only in the final message rejects", %{project: project} do
      final = "[high] lib/a.ex:3 — a real defect, in the end"
      {:ok, needle} = Fake.start(script: reviewer_script([conformance_report()], final))
      Application.put_env(:factory, :test_needle, needle)
      task = task!(project, %{status: :in_review, attempts: 1})

      assert :ok = Worker.execute(task.id, :reviewer)

      assert Repo.get!(TaskSchema, task.id).status == :in_progress
      assert [cycle] = Repo.all(from(c in Cycle, where: c.task_id == ^task.id))
      assert cycle.outcome == "defects"
      assert cycle.report =~ final
    end

    test "a finding in a format the old parser dropped (line range, bold, quoted path) rejects",
         %{project: project} do
      final = "**[high]** `lib/a.ex`:12-18 — no guard"
      {:ok, needle} = Fake.start(script: reviewer_script([conformance_report()], final))
      Application.put_env(:factory, :test_needle, needle)
      task = task!(project, %{status: :in_review, attempts: 1})

      assert :ok = Worker.execute(task.id, :reviewer)

      assert Repo.get!(TaskSchema, task.id).status == :in_progress
    end

    test "VERIFIER in a generic project: a report without levels for a command-less criterion fails with missing_label" do
      project = generic_project!()
      task = task!(project, %{status: :in_testing})
      criterion_without_command!(task, "the button opens the modal")

      {:ok, needle} = Fake.start(script: silent_verifier_script())
      Application.put_env(:factory, :test_needle, needle)

      assert :ok = Worker.execute(task.id, :verifier)

      # Fails by omission: no level reported for a command-less criterion does NOT approve.
      assert Repo.get!(TaskSchema, task.id).status == :in_progress
      assert [cycle] = Repo.all(from(c in Cycle, where: c.task_id == ^task.id))
      assert cycle.outcome == "missing_label"
    end

    test "VERIFIER in a generic project: complete passing levels approve to in_review and record 'Proof levels:'" do
      project = generic_project!()
      task = task!(project, %{status: :in_testing})
      criterion_without_command!(task, "the button opens the modal")

      {:ok, needle} =
        Fake.start(
          script: [
            Fake.response(
              blocks: [
                report_levels("checked the screen", [
                  level("the button opens the modal", "inspected", true)
                ])
              ],
              stop_reason: :tool_use
            ),
            Fake.response()
          ]
        )

      Application.put_env(:factory, :test_needle, needle)

      assert :ok = Worker.execute(task.id, :verifier)

      assert Repo.get!(TaskSchema, task.id).status == :in_review
      assert [cycle] = Repo.all(from(c in Cycle, where: c.task_id == ^task.id))
      assert cycle.outcome == "approved"
      assert cycle.report =~ "Proof levels:"
    end

    test "VERIFIER in a generic project: empty collector and a `report_result` block in the FINAL text with correct levels approves" do
      # Under the claude CLI the collector never receives anything (there is no native tool):
      # the agent leaves the report in a fenced block of its final text. The negative pair (the
      # same turn WITHOUT the block fails with missing_label) is the test above.
      #
      # The family is `:full_agent`, like the CLI: the block is read from the final answer.
      project = generic_project!()
      task = task!(project, %{status: :in_testing})
      criterion_without_command!(task, "the button opens the modal")

      levels_json = Jason.encode!([level("the button opens the modal", "inspected", true)])

      block_text = """
      Checked the screen by hand.

      ```report_result
      {"summary": "checked the screen", "levels": #{levels_json}}
      ```
      """

      full_agent_session([tool_call(), text(block_text)])

      assert :ok = Worker.execute(task.id, :verifier)

      assert Repo.get!(TaskSchema, task.id).status == :in_review
      assert [cycle] = Repo.all(from(c in Cycle, where: c.task_id == ^task.id))
      assert cycle.outcome == "approved"
      assert cycle.report =~ "Proof levels:"
    end

    test "REVIEWER: empty collector and a `report_result` block in the FINAL text declaring nonconformance fails",
         %{project: project} do
      block_text = """
      Reviewed the diff.

      ```report_result
      {"summary": "[conformance] nonconforming — built search, the task asked for sorting"}
      ```
      """

      full_agent_session([tool_call(), text(block_text)])
      task = task!(project, %{status: :in_review})

      assert :ok = Worker.execute(task.id, :reviewer)

      # Fails on conformance even with no tool call in the loop: back to in_progress, not done.
      assert Repo.get!(TaskSchema, task.id).status == :in_progress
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
            "areas" => ["lib/part_#{id}.ex"],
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

    defp cycles_of(task),
      do: Repo.all(from(c in Cycle, where: c.task_id == ^task.id, order_by: c.id))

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

    test "a broken tool is the plan's defect: it takes the exhausted path, no attempt spent" do
      {task, _root} = verifier_task!([{"it runs", "node --no-such-flag-xyz"}])
      origin = task!(Repo.get!(Project, task.project_id), %{status: :cancelled})
      task |> Ecto.Changeset.change(replanned_from_id: origin.id) |> Repo.update!()

      assert :ok = Worker.execute(task.id, :verifier)

      blocked = Repo.get!(TaskSchema, task.id)
      assert blocked.status == :blocked
      assert blocked.attempts == 0
      assert [gate, ladder] = cycles_of(task)
      assert gate.outcome == "no_proof"
      assert ladder.report =~ "already the result of a replan"
      assert ladder.report =~ "node --no-such-flag-xyz"
      refute_enqueued(worker: Worker, args: %{task_id: task.id, role: "builder"})
    end

    test "the stop reason is decided by the verdict, not by words in its report" do
      {task, _root} = verifier_task!([{"it fails", "node bad.js"}])
      origin = task!(Repo.get!(Project, task.project_id), %{status: :cancelled})

      task
      |> Ecto.Changeset.change(attempts: 3, replanned_from_id: origin.id)
      |> Repo.update!()

      # a delivery failure whose own output mentions the old marker phrase
      write(
        Repo.get!(Project, task.project_id).path,
        "bad.js",
        "console.error('the criterion needs fixing'); process.exit(1)"
      )

      assert :ok = Worker.execute(task.id, :verifier)

      assert Repo.get!(TaskSchema, task.id).status == :blocked
      assert [_gate, ladder] = cycles_of(task)
      assert ladder.report =~ "exhausted the 3 cycles"
      refute ladder.report =~ "needs fixing"
    end

    test "a broken tool in a task with no origin goes to the planner" do
      {task, _root} = verifier_task!([{"it runs", "node --no-such-flag-xyz"}])
      {:ok, needle} = Fake.start(script: [plan_response(2)])
      Application.put_env(:factory, :test_needle, needle)

      assert :ok = Worker.execute(task.id, :verifier)

      cancelled = Repo.get!(TaskSchema, task.id)
      assert cancelled.status == :cancelled
      assert cancelled.attempts == 0
    end

    test "missing_rubric (generic track) is the plan's defect too: exhausted, no attempt spent" do
      project = generic_project!()
      origin = task!(project, %{status: :cancelled})

      task =
        task!(project, %{status: :in_testing, attempts: 0, replanned_from_id: origin.id})

      criterion_without_command!(task, "it looks right")

      {:ok, needle} =
        Fake.start(
          script: [
            Fake.response(
              blocks: [report_levels("looked", [level("it looks right", "judged", true)])],
              stop_reason: :tool_use
            ),
            Fake.response()
          ]
        )

      Application.put_env(:factory, :test_needle, needle)

      assert :ok = Worker.execute(task.id, :verifier)

      blocked = Repo.get!(TaskSchema, task.id)
      assert blocked.status == :blocked
      assert blocked.attempts == 0
      assert [gate, ladder] = cycles_of(task)
      assert gate.outcome == "missing_rubric"
      assert ladder.report =~ "rubric"
      refute_enqueued(worker: Worker, args: %{task_id: task.id, role: "builder"})
    end

    test "missing_label stays with the builder, but the report says it is the checker's omission" do
      project = generic_project!()
      task = task!(project, %{status: :in_testing})
      criterion_without_command!(task, "it looks right")
      {:ok, needle} = Fake.start(script: silent_verifier_script())
      Application.put_env(:factory, :test_needle, needle)

      assert :ok = Worker.execute(task.id, :verifier)

      assert Repo.get!(TaskSchema, task.id).status == :in_progress
      assert [cycle] = cycles_of(task)
      assert cycle.outcome == "missing_label"
      assert cycle.report =~ "not a defect of the delivery"
    end
  end

  # R-N1 (FAB-405.5): when the ONLY criterion that proved nothing is the project's implicit suite,
  # the defect is not the plan's: it belongs to whoever wrote the suite's command, and the task
  # areas say who that is. The suite is `node --test test/` with a `test/` directory: on Node 24
  # it runs no test and comes back `:broken_tool` (the script name is also a directory).
  describe "R-N1 — a project suite that proves nothing goes to the task that owns its command" do
    alias Factory.Autopilot.Server, as: AutopilotServer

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

    defp broken_suite_root! do
      root = git_root!()
      write(root, "ok.js", "process.exit(0)")
      write(root, "test/.keep", "")
      write_suite!(root, "node --test test/")
      root
    end

    defp write_suite!(root, command) do
      write(
        root,
        "_management/ci.json",
        Jason.encode!(%{"stages" => [%{"name" => "tests", "command" => command}]})
      )
    end

    defp judged!(project, areas) do
      task = task!(project, %{status: :in_testing, attempts: 0, title: "judged"})
      Enum.each(areas, &area!(task, &1))
      criterion_with_command!(task, "it runs", "node ok.js")
      task
    end

    defp suite_owner!(project, status) do
      owner = task!(project, %{status: status, title: "the suite's owner"})
      area!(owner, "_management/ci.json")
      owner
    end

    # A planner that WOULD split the task: if it is ever called, the judged task ends cancelled.
    defp planner_needle! do
      {:ok, needle} = Fake.start(script: [plan_response(2)])
      Application.put_env(:factory, :test_needle, needle)
      needle
    end

    defp set_status!(task, status),
      do: task |> Ecto.Changeset.change(status: status) |> Repo.update!()

    test "(b) the judged task owns the suite's file: back to its builder with the output, no planner" do
      root = broken_suite_root!()
      task = judged!(project_at!(root), ["_management/ci.json", "lib/a.ex"])
      needle = planner_needle!()

      assert :ok = Worker.execute(task.id, :verifier)

      reloaded = Repo.get!(TaskSchema, task.id)
      assert reloaded.status == :in_progress
      assert reloaded.attempts == 1
      assert [cycle] = cycles_of(task)
      assert cycle.outcome == "suite_broken"
      assert cycle.report =~ "[implicit]"
      assert cycle.report =~ "node --test test/"
      assert cycle.report =~ "Cannot find module"
      assert cycle.report =~ "did not run any test"
      assert Fake.seen(needle) == []
      assert_enqueued(worker: Worker, args: %{task_id: task.id, role: "builder"})
    end

    test "(c) another open task owns it: the judged one waits, with no cycle, no attempt and no planner" do
      root = broken_suite_root!()
      project = project_at!(root)
      owner = suite_owner!(project, :in_testing)
      task = judged!(project, ["lib/b.ex"])
      needle = planner_needle!()

      assert {:wall, seconds} = Worker.execute(task.id, :verifier)
      assert seconds > 0

      reloaded = Repo.get!(TaskSchema, task.id)
      assert reloaded.status == :in_testing
      assert reloaded.attempts == 0
      assert cycles_of(task) == []
      assert Repo.get!(TaskSchema, owner.id).status == :in_testing
      assert Fake.seen(needle) == []
      refute_enqueued(worker: Worker, args: %{task_id: task.id, role: "builder"})
    end

    test "(c) the wait pays no verifier session, even with a criterion only the agent can judge" do
      root = broken_suite_root!()
      project = project_at!(root)
      _owner = suite_owner!(project, :in_progress)
      task = judged!(project, ["lib/b.ex"])
      criterion_without_command!(task, "it reads well")
      {:ok, needle} = Fake.start(script: [Fake.response()])
      Application.put_env(:factory, :test_needle, needle)

      assert {:wall, _seconds} = Worker.execute(task.id, :verifier)
      assert Fake.seen(needle) == []
      assert cycles_of(task) == []
    end

    test "(d) the owner is already done: blocked with the command, the file and the output, no planner" do
      root = broken_suite_root!()
      project = project_at!(root)
      _owner = suite_owner!(project, :done)
      task = judged!(project, ["lib/b.ex"])
      needle = planner_needle!()

      assert :ok = Worker.execute(task.id, :verifier)

      blocked = Repo.get!(TaskSchema, task.id)
      assert blocked.status == :blocked
      assert blocked.attempts == 0
      assert blocked.replanned_from_id == nil
      assert [ladder] = cycles_of(task)
      assert ladder.role == "ladder"
      assert ladder.report =~ "node --test test/"
      assert ladder.report =~ "_management/ci.json"
      assert ladder.report =~ "no open task"
      assert ladder.report =~ "Cannot find module"
      assert Fake.seen(needle) == []
      refute_enqueued(worker: Worker, args: %{task_id: task.id, role: "builder"})
    end

    test "(a) a broken criterion of the task itself still replans, and the planner reads its output" do
      {task, _root} = verifier_task!([{"it runs", "node --no-such-flag-xyz"}])
      needle = planner_needle!()

      assert :ok = Worker.execute(task.id, :verifier)

      assert Repo.get!(TaskSchema, task.id).status == :cancelled
      assert [request] = Fake.seen(needle)
      assert inspect(request.messages) =~ "bad option"
    end

    test "(a) with the suite broken too, the planner is told which broken command is the project's suite" do
      {task, root} = verifier_task!([{"it runs", "node --no-such-flag-xyz"}])
      write(root, "test/.keep", "")
      write_suite!(root, "node --test test/")
      needle = planner_needle!()

      assert :ok = Worker.execute(task.id, :verifier)

      assert Repo.get!(TaskSchema, task.id).status == :cancelled
      assert [request] = Fake.seen(needle)
      message = inspect(request.messages)
      assert message =~ "`node --test test/` is the project's suite"
      assert message =~ "Cannot find module"
    end

    test "(c) settles: the owner fixes the command and finishes, the judged task is judged again and passes, no cycle spent" do
      root = broken_suite_root!()
      project = project_at!(root)
      owner = suite_owner!(project, :in_testing)
      task = judged!(project, ["lib/b.ex"])
      needle = planner_needle!()

      assert {:wall, _seconds} = Worker.execute(task.id, :verifier)

      write_suite!(root, "node ok.js")
      set_status!(owner, :done)

      assert :ok = Worker.execute(task.id, :verifier)

      reloaded = Repo.get!(TaskSchema, task.id)
      assert reloaded.status == :in_review
      assert reloaded.attempts == 0
      assert [cycle] = cycles_of(task)
      assert cycle.outcome == "approved"
      assert Fake.seen(needle) == []
    end

    test "(c) -> (d): the owner blocks with the command still broken, the judged task blocks with the motive, no planner" do
      root = broken_suite_root!()
      project = project_at!(root)
      owner = suite_owner!(project, :in_testing)
      task = judged!(project, ["lib/b.ex"])
      needle = planner_needle!()

      assert {:wall, _seconds} = Worker.execute(task.id, :verifier)

      set_status!(owner, :blocked)

      assert :ok = Worker.execute(task.id, :verifier)

      blocked = Repo.get!(TaskSchema, task.id)
      assert blocked.status == :blocked
      assert blocked.attempts == 0
      assert [ladder] = cycles_of(task)
      assert ladder.report =~ "no open task"
      assert ladder.report =~ "_management/ci.json"
      assert Fake.seen(needle) == []
    end

    test "an owner that waits on the judged task is not open: no wait that could never end" do
      root = broken_suite_root!()
      project = project_at!(root)
      task = judged!(project, ["lib/b.ex"])
      owner = suite_owner!(project, :backlog)
      Repo.insert!(%Dependency{task_id: owner.id, depends_on_id: task.id})
      needle = planner_needle!()

      assert :ok = Worker.execute(task.id, :verifier)

      assert Repo.get!(TaskSchema, task.id).status == :blocked
      assert Fake.seen(needle) == []
    end

    test "the autopilot does not count the wait as a round without progress while the owner is in flight" do
      root = broken_suite_root!()
      project = project_at!(root)
      owner = suite_owner!(project, :in_progress)
      task = judged!(project, ["lib/b.ex"])
      _needle = planner_needle!()

      directory =
        Path.join(System.tmp_dir!(), "rn1-autopilot-#{System.unique_integer([:positive])}")

      on_exit(fn -> File.rm_rf(directory) end)

      test_pid = self()
      {:ok, calls} = Agent.start_link(fn -> 0 end)

      build_fun = fn _id, _opts ->
        send(test_pid, :built)

        case Agent.get_and_update(calls, &{&1, &1 + 1}) do
          0 -> {:ok, [owner, task]}
          _ -> :no_work
        end
      end

      {:ok, pid} =
        AutopilotServer.start_link(
          project_id: project.id,
          dir: directory,
          name: nil,
          build_fun: build_fun,
          retry_ms: 60_000,
          reconcile_ms: 60_000
        )

      {:ok, _} = AutopilotServer.enable(pid, 50.0, 10)
      assert_receive :built
      assert :sys.get_state(pid).in_flight == MapSet.new([owner.id, task.id])

      for _ <- 1..2, do: assert({:wall, _} = Worker.execute(task.id, :verifier))

      state = :sys.get_state(pid)
      assert MapSet.member?(state.in_flight, task.id)
      assert state.replanning == []

      public = AutopilotServer.state(pid)
      assert public.enabled?
      refute public.stop_reason
      assert public.rounds_without_progress == 0
      assert public.rounds_done == 0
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
    alias Factory.Autopilot.Server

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

  describe "execute/3 — the project gate" do
    alias Factory.Queue.ProjectGate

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

    # Takes a slot on the GLOBAL gate from another process, until the test ends.
    defp hold_gate!(project_id, mode) do
      test = self()

      pid =
        spawn_link(fn ->
          send(test, {:held, ProjectGate.enter(project_id, mode)})

          receive do
            :release -> :ok
          end
        end)

      assert_receive {:held, :ok}
      on_exit(fn -> if Process.alive?(pid), do: send(pid, :release) end)
      pid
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
    alias Factory.Publishing.Worktree
    alias Factory.Queue.ProjectGate
    alias Factory.Queue.Workspace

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

    defp main_head(root), do: head(root, "HEAD")

    defp head(root, ref) do
      {:ok, %{code: 0, stdout: out}} = git(root, ["rev-parse", ref])
      String.trim(out)
    end

    defp commit_subjects(root, ref) do
      {:ok, %{code: 0, stdout: out}} = git(root, ["log", "--pretty=%s", ref])
      String.split(out, ~r/\r?\n/, trim: true)
    end

    # What the builder leaves behind: a committed file in the task own worktree.
    defp built!(project, task, opts, path, content) do
      {:ok, %{root: tree}} = Workspace.for_task(%{task | project: project}, :builder, opts)
      write(tree, path, content)
      {:ok, _} = git(tree, ["add", "-A"])
      {:ok, %{code: 0}} = git(tree, ["commit", "-m", "#{task.code}: #{task.title}"])
      tree
    end

    defp wt_task!(project, attrs, area, command) do
      task = task!(project, attrs)
      area!(task, area)
      if command, do: criterion_with_command!(task, "proof", command)
      task
    end

    defp quiet_verifier do
      {:ok, needle} = Fake.start(script: [Fake.response()])
      Application.put_env(:factory, :test_needle, needle)
    end

    test "the builder writes in its own worktree: the file and the commit are not on the main",
         %{root: root, project: project, opts: opts, base: base} do
      task = wt_task!(project, %{status: :ready, code: "T-501", title: "add a"}, "lib/a.ex", nil)

      {:ok, needle} =
        Fake.start(
          script: [
            Fake.response(
              blocks: [
                %{
                  type: :tool_use,
                  id: "1",
                  name: "write",
                  arguments: %{"path" => "lib/a.ex", "content" => "built"}
                }
              ],
              stop_reason: :tool_use
            ),
            Fake.response()
          ]
        )

      Application.put_env(:factory, :test_needle, needle)

      assert :ok = Worker.execute(task.id, :builder, opts)

      tree = Worktree.path(project.id, "T-501", base: base)
      assert File.exists?(Path.join(tree, "lib/a.ex"))
      refute File.exists?(Path.join(root, "lib/a.ex"))
      assert hd(commit_subjects(root, "task/T-501")) == "T-501: add a"
      assert commit_subjects(root, "HEAD") == ["initial"]
      assert Repo.get!(TaskSchema, task.id).status == :in_testing
    end

    test "the verifier approves: the main advances by fast-forward and the report says so",
         %{root: root, project: project, opts: opts} do
      task =
        wt_task!(
          project,
          %{status: :in_testing, code: "T-502", title: "add a"},
          "lib/a.ex",
          "ls lib/a.ex"
        )

      built!(project, task, opts, "lib/a.ex", "code")
      quiet_verifier()

      assert :ok = Worker.execute(task.id, :verifier, opts)

      assert Repo.get!(TaskSchema, task.id).status == :in_review
      assert main_head(root) == head(root, "task/T-502")
      assert File.exists?(Path.join(root, "lib/a.ex"))
      assert [cycle] = Repo.all(from(c in Cycle, where: c.task_id == ^task.id))
      assert cycle.report =~ "Integrated into"
      assert cycle.report =~ main_head(root)
    end

    test "the verifier rejects: the main does not move and the task goes back to the builder",
         %{root: root, project: project, opts: opts} do
      task =
        wt_task!(
          project,
          %{status: :in_testing, code: "T-503", title: "add a"},
          "lib/a.ex",
          "ls lib/missing.ex"
        )

      built!(project, task, opts, "lib/a.ex", "code")
      before = main_head(root)
      quiet_verifier()

      assert :ok = Worker.execute(task.id, :verifier, opts)

      assert Repo.get!(TaskSchema, task.id).status == :in_progress
      assert main_head(root) == before
      refute File.exists?(Path.join(root, "lib/a.ex"))
    end

    # FAB-405.5 (R-N1), case (b) in `:worktree`: the task wrote the suite's command in its own
    # tree, and it runs no test (Node 24 `node --test test/` with a `test/` directory).
    test "the task that wrote a suite proving nothing goes back to its builder with the output; the main does not move",
         %{root: root, project: project, opts: opts} do
      task =
        wt_task!(
          project,
          %{status: :in_testing, code: "T-506", title: "the suite"},
          "_management/ci.json",
          "ls _management/ci.json"
        )

      area!(task, "test/")

      suite =
        Jason.encode!(%{"stages" => [%{"name" => "tests", "command" => "node --test test/"}]})

      tree = built!(project, task, opts, "_management/ci.json", suite)
      write(tree, "test/.keep", "")
      {:ok, _} = git(tree, ["add", "-A"])
      {:ok, %{code: 0}} = git(tree, ["commit", "-m", "T-506: the test directory"])

      before = main_head(root)
      {:ok, needle} = Fake.start(script: [plan_response(2)])
      Application.put_env(:factory, :test_needle, needle)

      assert :ok = Worker.execute(task.id, :verifier, opts)

      reloaded = Repo.get!(TaskSchema, task.id)
      assert reloaded.status == :in_progress
      assert reloaded.attempts == 1
      assert main_head(root) == before
      assert [cycle] = Repo.all(from(c in Cycle, where: c.task_id == ^task.id))
      assert cycle.outcome == "suite_broken"
      assert cycle.report =~ "node --test test/"
      assert cycle.report =~ "Cannot find module"
      assert Fake.seen(needle) == []
    end

    test "two tasks built from the same main integrate one after the other, linear",
         %{root: root, project: project, opts: opts} do
      a =
        wt_task!(
          project,
          %{status: :in_testing, code: "T-504", title: "add a"},
          "lib/a.ex",
          "ls lib/a.ex"
        )

      b =
        wt_task!(
          project,
          %{status: :in_testing, code: "T-505", title: "add b"},
          "lib/b.ex",
          "ls lib/b.ex"
        )

      built!(project, a, opts, "lib/a.ex", "a")
      built!(project, b, opts, "lib/b.ex", "b")
      quiet_verifier()

      assert :ok = Worker.execute(a.id, :verifier, opts)
      assert :ok = Worker.execute(b.id, :verifier, opts)

      assert Repo.get!(TaskSchema, a.id).status == :in_review
      assert Repo.get!(TaskSchema, b.id).status == :in_review
      assert commit_subjects(root, "HEAD") == ["T-505: add b", "T-504: add a", "initial"]
      assert {:ok, %{stdout: merges}} = git(root, ["rev-list", "--merges", "HEAD"])
      assert String.trim(merges) == ""
      assert File.exists?(Path.join(root, "lib/a.ex"))
      assert File.exists?(Path.join(root, "lib/b.ex"))
    end

    test "a task that passes alone but fails on top of the integrated one never reaches the main",
         %{root: root, project: project, opts: opts} do
      a =
        wt_task!(
          project,
          %{status: :in_testing, code: "T-506", title: "break config"},
          "lib/config.txt",
          "ls lib/config.txt"
        )

      b =
        wt_task!(
          project,
          %{status: :in_testing, code: "T-507", title: "add b"},
          "lib/b.ex",
          "grep -q fine lib/config.txt"
        )

      built!(project, a, opts, "lib/config.txt", "bad")
      built!(project, b, opts, "lib/b.ex", "b")
      quiet_verifier()

      assert :ok = Worker.execute(a.id, :verifier, opts)
      integrated = main_head(root)
      assert :ok = Worker.execute(b.id, :verifier, opts)

      assert Repo.get!(TaskSchema, b.id).status == :in_progress
      assert main_head(root) == integrated
      assert hd(commit_subjects(root, "HEAD")) == "T-506: break config"
      refute File.exists?(Path.join(root, "lib/b.ex"))
    end

    test "management files saved on the main during the verification do not stop the integration",
         %{root: root, project: project, opts: opts} do
      loose = Path.join(root, "_management/tasks/T-099-loose.md")

      write(
        root,
        "tools/touch.js",
        "const fs = require('fs');\n" <>
          "fs.mkdirSync(require('path').dirname(#{Jason.encode!(loose)}), {recursive: true});\n" <>
          "fs.writeFileSync(#{Jason.encode!(loose)}, 'loose');\n"
      )

      {:ok, _} = git(root, ["add", "-A"])
      {:ok, %{code: 0}} = git(root, ["commit", "-m", "the writer"])

      task =
        wt_task!(
          project,
          %{status: :in_testing, code: "T-508", title: "add a"},
          "lib/a.ex",
          "node tools/touch.js"
        )

      built!(project, task, opts, "lib/a.ex", "code")
      quiet_verifier()

      assert :ok = Worker.execute(task.id, :verifier, opts)

      assert Repo.get!(TaskSchema, task.id).status == :in_review
      assert {:ok, %{code: 0}} = git(root, ["merge-base", "--is-ancestor", "task/T-508", "HEAD"])
      assert File.exists?(Path.join(root, "lib/a.ex"))
      assert File.exists?(loose)
      assert "chore(management): sync" in commit_subjects(root, "HEAD")
    end

    test "by-products of the first verification do not fail the second one for integration",
         %{root: root, project: project, opts: opts} do
      write(
        root,
        "tools/dirty.js",
        "const fs = require('fs');\n" <>
          "fs.appendFileSync('lib/config.txt', 'rewritten\\n');\n" <>
          "fs.writeFileSync('cache.bin', 'x');\n" <>
          "process.exit(1);\n"
      )

      {:ok, _} = git(root, ["add", "-A"])
      {:ok, %{code: 0}} = git(root, ["commit", "-m", "the dirtier"])

      task =
        wt_task!(
          project,
          %{status: :in_testing, code: "T-510", title: "add a"},
          "lib/a.ex",
          "node tools/dirty.js"
        )

      built!(project, task, opts, "lib/a.ex", "code")
      quiet_verifier()

      assert :ok = Worker.execute(task.id, :verifier, opts)
      assert Repo.get!(TaskSchema, task.id).status == :in_progress

      task |> Ecto.Changeset.change(status: :in_testing, attempts: 2) |> Repo.update!()
      quiet_verifier()
      assert :ok = Worker.execute(task.id, :verifier, opts)

      cycles = Repo.all(from(c in Cycle, where: c.task_id == ^task.id, order_by: c.id))
      assert [first, second] = Enum.take(cycles, -2)
      assert first.report =~ "node tools/dirty.js"
      assert second.report =~ "node tools/dirty.js"
      refute second.report =~ "integrates with the main branch"
    end

    test "a rebase conflict in the verifier rejects with the files; the next builder restarts",
         %{root: root, project: project, opts: opts} do
      task =
        wt_task!(
          project,
          %{status: :in_testing, code: "T-511", title: "edit config"},
          "lib/config.txt",
          "ls lib/config.txt"
        )

      built!(project, task, opts, "lib/config.txt", "mine")
      write(root, "lib/config.txt", "theirs")
      {:ok, _} = git(root, ["add", "-A"])
      {:ok, %{code: 0}} = git(root, ["commit", "-m", "main edits config"])
      before = main_head(root)
      quiet_verifier()

      assert :ok = Worker.execute(task.id, :verifier, opts)

      assert Repo.get!(TaskSchema, task.id).status == :in_progress
      assert main_head(root) == before
      assert [cycle] = Repo.all(from(c in Cycle, where: c.task_id == ^task.id))
      assert cycle.report =~ "integrates with the main branch"
      assert cycle.report =~ "lib/config.txt"
      refute cycle.report =~ "ls lib/config.txt"

      {:ok, needle} = Fake.start(script: [Fake.response()])
      Application.put_env(:factory, :test_needle, needle)
      assert :ok = Worker.execute(task.id, :builder, opts)

      assert {:ok, %{code: 0}} =
               git(root, ["rev-parse", "--verify", "refs/heads/task/T-511-conflict-1"])
    end

    test "in worktree mode the builder's message indexes the task's own tree",
         %{project: project, opts: opts} do
      task =
        wt_task!(
          project,
          %{status: :in_progress, attempts: 2, code: "T-512", title: "add novo"},
          "lib/a.ex",
          nil
        )

      built!(project, task, opts, "lib/novo.ex", "defmodule Novo do\n  def hello, do: 1\nend\n")
      {:ok, needle} = Fake.start(script: [Fake.response()])
      Application.put_env(:factory, :test_needle, needle)

      assert :ok = Worker.execute(task.id, :builder, opts)

      assert [request | _] = Fake.seen(needle)
      assert request |> Map.fetch!(:messages) |> hd() |> Map.fetch!(:content) =~ "lib/novo.ex"
    end

    test "the reviewer reads the diff of the task worktree, which the main does not have yet",
         %{root: root, project: project, opts: opts} do
      task =
        wt_task!(project, %{status: :in_review, code: "T-509", title: "add a"}, "lib/a.ex", nil)

      built!(project, task, opts, "lib/a.ex", "code the reviewer must see")
      {:ok, needle} = Fake.start(script: approving_reviewer())
      Application.put_env(:factory, :test_needle, needle)

      assert :ok = Worker.execute(task.id, :reviewer, opts)

      assert [request | _] = Fake.seen(needle)
      [message] = request.messages
      assert message.content =~ "<diff commits="
      assert message.content =~ "+code the reviewer must see"
      refute File.exists?(Path.join(root, "lib/a.ex"))
    end

    # --- R-W2: the main receives the task at the verifier's gate; a refusal takes it back out ----

    defp refusing_reviewer do
      [
        Fake.response(
          blocks: [
            %{
              type: :tool_use,
              id: "1",
              name: "report_result",
              arguments: %{
                "summary" =>
                  "[conformance] nonconforming — built search, the task asked for sorting"
              }
            }
          ],
          stop_reason: :tool_use
        ),
        Fake.response()
      ]
    end

    defp refuse!(task, opts) do
      {:ok, needle} = Fake.start(script: refusing_reviewer())
      Application.put_env(:factory, :test_needle, needle)
      assert :ok = Worker.execute(task.id, :reviewer, opts)
    end

    defp tracked?(root, ref, path) do
      match?({:ok, %{code: 0}}, git(root, ["cat-file", "-e", ref <> ":" <> path]))
    end

    defp review_cycle(task) do
      Repo.one!(from(c in Cycle, where: c.task_id == ^task.id and c.role == "reviewer"))
    end

    test "the verifier integrates, the reviewer refuses: the main is reverted and the branch keeps the code as its base",
         %{root: root, project: project, opts: opts} do
      task =
        wt_task!(
          project,
          %{status: :in_testing, code: "T-541", title: "add a"},
          "lib/a.ex",
          "ls lib/a.ex"
        )

      built!(project, task, opts, "lib/a.ex", "refused code")
      quiet_verifier()
      assert :ok = Worker.execute(task.id, :verifier, opts)
      assert Repo.get!(TaskSchema, task.id).status == :in_review
      assert tracked?(root, "HEAD", "lib/a.ex")

      refuse!(task, opts)

      assert Repo.get!(TaskSchema, task.id).status == :in_progress
      refute tracked?(root, "HEAD", "lib/a.ex")
      refute File.exists?(Path.join(root, "lib/a.ex"))
      assert hd(commit_subjects(root, "HEAD")) == "Revert T-541: the reviewer refused it"
      # The rework's base: the main without the code, plus one commit that applies it again.
      assert tracked?(root, "task/T-541", "lib/a.ex")
      assert head(root, "task/T-541~1") == main_head(root)
      assert review_cycle(task).report =~ "Reverted from"

      # The rework starts there: the builder's tree is on top of the main, with the code.
      {:ok, %{root: tree}} = Workspace.for_task(%{task | project: project}, :builder, opts)
      assert File.read!(Path.join(tree, "lib/a.ex")) == "refused code"
    end

    # Three builds, a lot and a review: slow on Windows, not stuck.
    @tag timeout: 240_000
    test "in a lot, the refused task leaves the main and the task chained after it stays",
         %{root: root, project: project, opts: opts} do
      a =
        wt_task!(
          project,
          %{status: :in_testing, code: "T-542", title: "add a"},
          "lib/a.ex",
          "ls lib/a.ex"
        )

      b =
        wt_task!(
          project,
          %{status: :in_testing, code: "T-543", title: "add b"},
          "lib/b.ex",
          "ls lib/b.ex"
        )

      c =
        wt_task!(
          project,
          %{status: :in_testing, code: "T-544", title: "add c"},
          "lib/c.ex",
          "ls lib/c.ex"
        )

      for {task, path} <- [{a, "lib/a.ex"}, {b, "lib/b.ex"}, {c, "lib/c.ex"}],
          do: built!(project, task, opts, path, "code")

      lot = Keyword.put(opts, :verify_batch, 8)
      assert :ok = Worker.execute(a.id, :verifier, lot)

      assert Enum.map([a, b, c], &Repo.get!(TaskSchema, &1.id).status) ==
               List.duplicate(:in_review, 3)

      refuse!(b, lot)

      assert tracked?(root, "HEAD", "lib/a.ex")
      refute tracked?(root, "HEAD", "lib/b.ex")
      assert tracked?(root, "HEAD", "lib/c.ex")
      assert tracked?(root, "task/T-543", "lib/b.ex")
    end

    test "a revert that conflicts with later work leaves the main marked and the task in rework",
         %{root: root, project: project, opts: opts} do
      task =
        wt_task!(
          project,
          %{status: :in_testing, code: "T-545", title: "add a"},
          "lib/a.ex",
          "ls lib/a.ex"
        )

      built!(project, task, opts, "lib/a.ex", "refused code")
      quiet_verifier()
      assert :ok = Worker.execute(task.id, :verifier, opts)

      # Later work on the main built on the same lines.
      write(root, "lib/a.ex", "refused code, then improved")
      {:ok, %{code: 0}} = git(root, ["commit", "-am", "T-546: improve a"])

      refuse!(task, opts)

      assert Repo.get!(TaskSchema, task.id).status == :in_progress
      assert File.read!(Path.join(root, "lib/a.ex")) == "refused code, then improved"
      refute Enum.any?(commit_subjects(root, "HEAD"), &String.starts_with?(&1, "Revert"))
      assert head(root, "refs/factory/refused/T-545") == head(root, "task/T-545")
      assert review_cycle(task).report =~ "conflicts on"
    end

    # --- R-W2b: the revert advances the main only with the suite green on it ---------------------

    # The T-1 of the card integrates `lib/util.txt`; the T-2, born after it, integrates
    # `lib/report.txt`. Then the project declares its suite (`_management/ci.json`, committed on
    # the main after both, so neither verification ran it).
    defp two_integrated!(project, root, opts, suite) do
      util =
        wt_task!(
          project,
          %{status: :in_testing, code: "T-561", title: "add util"},
          "lib/util.txt",
          "ls lib/util.txt"
        )

      built!(project, util, opts, "lib/util.txt", "formatDate")
      quiet_verifier()
      assert :ok = Worker.execute(util.id, :verifier, opts)

      report =
        wt_task!(
          project,
          %{status: :in_testing, code: "T-562", title: "add report"},
          "lib/report.txt",
          "ls lib/report.txt"
        )

      built!(project, report, opts, "lib/report.txt", "uses formatDate")
      quiet_verifier()
      assert :ok = Worker.execute(report.id, :verifier, opts)

      assert Enum.map([util, report], &Repo.get!(TaskSchema, &1.id).status) ==
               [:in_review, :in_review]

      declare_suite!(root, suite)
      util
    end

    defp declare_suite!(root, command) do
      write(
        root,
        "_management/ci.json",
        Jason.encode!(%{"stages" => [%{"name" => "tests", "command" => command}]})
      )

      {:ok, _} = git(root, ["add", "-A"])
      {:ok, %{code: 0}} = git(root, ["commit", "-m", "chore(management): the suite"])
    end

    defp ref?(root, ref) do
      match?({:ok, %{code: 0}}, git(root, ["rev-parse", "--verify", "--quiet", ref]))
    end

    # Two builds, two verifications and a review: slow on Windows under load, not stuck.
    @tag timeout: 240_000
    test "R-W2b: a revert the suite fails on leaves the main as it is, marked, and the task in rework",
         %{root: root, project: project, opts: opts} do
      util = two_integrated!(project, root, opts, "test -f lib/util.txt")
      to = head(root, "refs/factory/integrated/T-561/to")

      refuse!(util, opts)

      assert Repo.get!(TaskSchema, util.id).status == :in_progress
      assert tracked?(root, "HEAD", "lib/util.txt")
      assert tracked?(root, "HEAD", "lib/report.txt")
      refute Enum.any?(commit_subjects(root, "HEAD"), &String.starts_with?(&1, "Revert"))
      assert head(root, "refs/factory/refused/T-561") == to
      # The rework starts from the code the main holds.
      assert head(root, "task/T-561") == to
      assert review_cycle(util).report =~ "test -f lib/util.txt"
    end

    # Two builds, two verifications and a review: slow on Windows under load, not stuck.
    @tag timeout: 240_000
    test "R-W2b: a revert the suite passes on reaches the main and forgets the range",
         %{root: root, project: project, opts: opts} do
      util = two_integrated!(project, root, opts, "test -f lib/report.txt")

      refuse!(util, opts)

      assert Repo.get!(TaskSchema, util.id).status == :in_progress
      refute tracked?(root, "HEAD", "lib/util.txt")
      assert tracked?(root, "HEAD", "lib/report.txt")
      assert hd(commit_subjects(root, "HEAD")) == "Revert T-561: the reviewer refused it"
      refute ref?(root, "refs/factory/integrated/T-561/from")
      refute ref?(root, "refs/factory/integrated/T-561/to")
      refute ref?(root, "refs/factory/refused/T-561")
      assert head(root, "task/T-561~1") == main_head(root)
      assert tracked?(root, "task/T-561", "lib/util.txt")
      assert review_cycle(util).report =~ "Reverted from"
    end

    # The seam: the suite itself integrates a T-3 on the main (a commit of code) the first
    # `moves` times it runs, as a verifier would while the revert's battery is out of the gate.
    defp seam!(root, base, moves) do
      counter = Path.join(base, "seam-#{System.unique_integer([:positive])}.count")

      write(
        root,
        "tools/seam.js",
        """
        const fs = require('fs');
        const path = require('path');
        const { execFileSync } = require('child_process');
        const root = #{Jason.encode!(root)};
        const counter = #{Jason.encode!(counter)};
        const n = fs.existsSync(counter) ? Number(fs.readFileSync(counter, 'utf8')) : 0;
        fs.writeFileSync(counter, String(n + 1));
        if (n < #{moves}) {
          const file = 'lib/t3-' + n + '.txt';
          fs.writeFileSync(path.join(root, file), 't3');
          execFileSync('git', ['-C', root, 'add', file]);
          execFileSync('git', ['-C', root, 'commit', '-q', '-m', 'T-563: integrated meanwhile']);
        }
        """
      )

      {:ok, _} = git(root, ["add", "-A"])
      {:ok, %{code: 0}} = git(root, ["commit", "-m", "the seam"])
      counter
    end

    # Two builds, two verifications and a review: slow on Windows under load, not stuck.
    @tag timeout: 240_000
    test "R-W2b: the main moved in code during the battery: a second round proves and reverts on the new head",
         %{root: root, project: project, opts: opts, base: base} do
      counter = seam!(root, base, 1)
      util = two_integrated!(project, root, opts, "node tools/seam.js")

      refuse!(util, opts)

      assert File.read!(counter) == "2"
      assert hd(commit_subjects(root, "HEAD")) == "Revert T-561: the reviewer refused it"
      assert tracked?(root, "HEAD", "lib/t3-0.txt")
      refute tracked?(root, "HEAD", "lib/util.txt")
      refute ref?(root, "refs/factory/refused/T-561")
      assert head(root, "task/T-561~1") == main_head(root)
    end

    # Two builds, two verifications and a review: slow on Windows under load, not stuck.
    @tag timeout: 240_000
    test "R-W2b: the main moved in code in both rounds: it keeps the refused work, marked",
         %{root: root, project: project, opts: opts, base: base} do
      counter = seam!(root, base, 99)
      util = two_integrated!(project, root, opts, "node tools/seam.js")
      to = head(root, "refs/factory/integrated/T-561/to")

      refuse!(util, opts)

      assert File.read!(counter) == "2"
      assert Repo.get!(TaskSchema, util.id).status == :in_progress
      assert tracked?(root, "HEAD", "lib/util.txt")
      assert tracked?(root, "HEAD", "lib/t3-1.txt")
      refute Enum.any?(commit_subjects(root, "HEAD"), &String.starts_with?(&1, "Revert"))
      assert head(root, "refs/factory/refused/T-561") == to
      assert head(root, "task/T-561") == to
      assert review_cycle(util).report =~ "moved"
    end

    # Two builds, two verifications and a review: slow on Windows under load, not stuck.
    @tag timeout: 240_000
    test "R-W2b: the gate busy at the revert settles the verdict in the same job: no wall, one reviewer session",
         %{root: root, project: project, opts: opts} do
      util = two_integrated!(project, root, opts, "test -f lib/report.txt")
      test = self()
      project_id = project.id

      # The gate is taken while the reviewer's session is in flight, as another job would.
      responder = fn _request ->
        if Process.get(:gate_taken) != true do
          Process.put(:gate_taken, true)
          caller = self()

          holder =
            spawn(fn ->
              send(caller, {:held, ProjectGate.enter(project_id, :exclusive)})

              receive do
                :release -> ProjectGate.leave(project_id)
              end
            end)

          assert_receive {:held, :ok}, 5_000
          send(test, {:holder, holder})
        end

        :script
      end

      {:ok, needle} = Fake.start(script: refusing_reviewer(), responder: responder)
      Application.put_env(:factory, :test_needle, needle)

      result = Worker.execute(util.id, :reviewer, opts)

      assert_received {:holder, holder}
      send(holder, :release)

      assert result == :ok
      assert length(Fake.seen(needle)) == 2
      assert Repo.get!(TaskSchema, util.id).status == :in_progress
      assert review_cycle(util).report =~ "gate"
      assert tracked?(root, "HEAD", "lib/util.txt")
      assert ref?(root, "refs/factory/refused/T-561")
    end

    # Two builds, two verifications and a review: slow on Windows under load, not stuck.
    @tag timeout: 240_000
    test "R-W2b: the mark has a reader: the delivery package fails while the refused task is not done",
         %{root: root, project: project, opts: opts} do
      util = two_integrated!(project, root, opts, "test -f lib/util.txt")
      refuse!(util, opts)
      assert ref?(root, "refs/factory/refused/T-561")

      util |> Ecto.Changeset.change(status: :blocked) |> Repo.update!()

      assert {:failed, problems} = Factory.Delivery.check(root)
      assert %{detail: detail} = Enum.find(problems, &(&1.item == :refused))
      assert detail =~ "the main holds work the reviewer refused: T-561"

      # The rework went through again (the cycle numbers follow the attempts).
      util |> Ecto.Changeset.change(status: :in_review, attempts: 2) |> Repo.update!()
      {:ok, needle} = Fake.start(script: approving_reviewer())
      Application.put_env(:factory, :test_needle, needle)
      assert :ok = Worker.execute(util.id, :reviewer, opts)
      assert Repo.get!(TaskSchema, util.id).status == :done

      refute ref?(root, "refs/factory/refused/T-561")
      refute ref?(root, "refs/factory/integrated/T-561/from")
      refute ref?(root, "refs/factory/integrated/T-561/to")

      refute Enum.any?(
               case Factory.Delivery.check(root) do
                 :ok -> []
                 {:failed, problems} -> problems
               end,
               &(&1.item == :refused)
             )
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

    # The planted lock stands for a git that crashed: it never goes away, so the transient-lock
    # retries of the worktree (200 + 400 + 800 ms per call) would only slow these tests down.
    defp plant_lock!(tree) do
      Application.put_env(:factory, :worktree_lock_retries_ms, [])
      on_exit(fn -> Application.delete_env(:factory, :worktree_lock_retries_ms) end)
      {:ok, %{stdout: dir}} = git(tree, ["rev-parse", "--git-dir"])
      lock = tree |> then(&Path.expand(String.trim(dir), &1)) |> Path.join("index.lock")
      File.write!(lock, "")
      lock
    end

    defp main_moves!(root) do
      write(root, "lib/other-#{System.unique_integer([:positive])}.txt", "o")
      {:ok, _} = git(root, ["add", "-A"])
      {:ok, %{code: 0}} = git(root, ["commit", "-m", "the main moves"])
    end

    test "a git failure in the verifier's rebase is a wall: no rejection, no cycle, no attempt",
         %{root: root, project: project, opts: opts} do
      task =
        wt_task!(
          project,
          %{status: :in_testing, code: "T-520", title: "add a"},
          "lib/a.ex",
          "ls lib/a.ex"
        )

      tree = built!(project, task, opts, "lib/a.ex", "code")
      main_moves!(root)
      plant_lock!(tree)
      before = Repo.get!(TaskSchema, task.id)

      assert {:wall, _seconds} = Worker.execute(task.id, :verifier, opts)

      after_wall = Repo.get!(TaskSchema, task.id)
      assert after_wall.status == :in_testing
      assert after_wall.attempts == before.attempts
      assert Repo.all(from(c in Cycle, where: c.task_id == ^task.id)) == []
    end

    # A `pre-commit` hook in the shared hooks directory (every worktree runs it, as husky's would).
    defp install_hook!(root, body) do
      hook = Path.join(root, ".git/hooks/pre-commit")

      File.write!(
        hook,
        "#!/bin/sh
" <> body
      )

      hook
    end

    defp build_with_write(task, path) do
      {:ok, needle} =
        Fake.start(
          script: [
            Fake.response(
              blocks: [
                %{
                  type: :tool_use,
                  id: "1",
                  name: "write",
                  arguments: %{"path" => path, "content" => "built"}
                }
              ],
              stop_reason: :tool_use
            ),
            Fake.response()
          ]
        )

      Application.put_env(:factory, :test_needle, needle)
      task
    end

    test "a builder commit that git refused is retried by the verifier, which then integrates it",
         %{root: root, project: project, opts: opts, base: base} do
      signal = Path.join(System.tmp_dir!(), "hook-signal-#{System.unique_integer([:positive])}")
      File.write!(signal, "")
      on_exit(fn -> File.rm(signal) end)
      install_hook!(root, "if [ -f \"#{signal}\" ]; then rm \"#{signal}\"; exit 1; fi
exit 0
")

      task =
        wt_task!(
          project,
          %{status: :ready, code: "T-530", title: "add a"},
          "lib/a.ex",
          "ls lib/a.ex"
        )

      build_with_write(task, "lib/a.ex")
      assert :ok = Worker.execute(task.id, :builder, opts)

      tree = Worktree.path(project.id, "T-530", base: base)
      assert Repo.get!(TaskSchema, task.id).status == :in_testing
      assert File.exists?(Path.join(tree, "lib/a.ex"))
      refute File.exists?(signal)
      refute "T-530: add a" in commit_subjects(root, "task/T-530")

      attempts = Repo.get!(TaskSchema, task.id).attempts
      quiet_verifier()
      assert :ok = Worker.execute(task.id, :verifier, opts)

      done = Repo.get!(TaskSchema, task.id)
      assert done.status == :in_review
      assert done.attempts == attempts
      assert "T-530: add a" in commit_subjects(root, "HEAD")

      assert [cycle] =
               Repo.all(from(c in Cycle, where: c.task_id == ^task.id and c.role == "verifier"))

      assert cycle.report =~ "Commit retried by the verifier"
    end

    test "a commit git keeps refusing is a failed criterion with git's output, never an integration",
         %{root: root, project: project, opts: opts} do
      install_hook!(root, "echo 'lint: x'
exit 1
")

      task =
        wt_task!(
          project,
          %{status: :ready, code: "T-531", title: "add a"},
          "lib/a.ex",
          "ls lib/a.ex"
        )

      build_with_write(task, "lib/a.ex")
      assert :ok = Worker.execute(task.id, :builder, opts)
      before = main_head(root)

      quiet_verifier()
      assert :ok = Worker.execute(task.id, :verifier, opts)

      assert Repo.get!(TaskSchema, task.id).status == :in_progress
      assert main_head(root) == before

      assert %Cycle{report: report} =
               Repo.one!(from(c in Cycle, where: c.task_id == ^task.id and c.role == "verifier"))

      assert report =~ "lint: x"
      assert report =~ "the work is committed on the task's branch"
      refute report =~ "Integrated into"
    end

    test "a lock in the tree while the verifier retries the commit is a wall, not a rejection",
         %{project: project, opts: opts} do
      task =
        wt_task!(
          project,
          %{status: :in_testing, code: "T-532", title: "add a"},
          "lib/a.ex",
          "ls lib/a.ex"
        )

      {:ok, %{root: tree}} = Workspace.for_task(%{task | project: project}, :builder, opts)
      write(tree, "lib/a.ex", "loose")
      plant_lock!(tree)

      assert {:wall, _seconds} = Worker.execute(task.id, :verifier, opts)

      after_wall = Repo.get!(TaskSchema, task.id)
      assert after_wall.status == :in_testing
      assert after_wall.attempts == 0
      assert Repo.all(from(c in Cycle, where: c.task_id == ^task.id)) == []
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

    test "a stale index.lock left by a killed git does not stop the integration",
         %{root: root, project: project, opts: opts} do
      # The "killed git" leaves its lock while the battery runs: after the dispatch is prepared,
      # before the integration, so only the integration's own cleanup can save the volta.
      lock = plant_lock!(root)
      File.rm!(lock)

      write(
        root,
        "tools/kill.js",
        "const fs = require('fs'); const old = Date.now() / 1000 - 900;\n" <>
          "fs.writeFileSync(#{Jason.encode!(lock)}, ''); fs.utimesSync(#{Jason.encode!(lock)}, old, old);\n"
      )

      {:ok, _} = git(root, ["add", "-A"])
      {:ok, %{code: 0}} = git(root, ["commit", "-m", "the killer"])

      task =
        wt_task!(
          project,
          %{status: :in_testing, code: "T-525", title: "add a"},
          "lib/a.ex",
          "node tools/kill.js"
        )

      built!(project, task, opts, "lib/a.ex", "code")
      quiet_verifier()

      assert :ok = Worker.execute(task.id, :verifier, opts)

      assert Repo.get!(TaskSchema, task.id).status == :in_review
      assert {:ok, %{stdout: log}} = git(root, ["log", "HEAD", "--format=%s"])
      assert log =~ "T-525"
      refute File.exists?(lock)
    end

    test "a recent index.lock is left alone and the volta is a wall",
         %{root: root, project: project, opts: opts} do
      task =
        wt_task!(
          project,
          %{status: :in_testing, code: "T-526", title: "add a"},
          "lib/a.ex",
          "node --version"
        )

      built!(project, task, opts, "lib/a.ex", "code")
      quiet_verifier()
      lock = plant_lock!(root)

      assert {:wall, _} = Worker.execute(task.id, :verifier, opts)
      assert File.exists?(lock)
    end

    test "a gate busy for a while does not send an approved verification back to the queue",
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
          %{status: :in_testing, code: "T-522", title: "add a"},
          "lib/a.ex",
          "node tools/count.js"
        )

      built!(project, task, opts, "lib/a.ex", "code")
      quiet_verifier()

      holder =
        spawn(fn ->
          :ok = ProjectGate.enter(project.id, :shared)
          Process.sleep(400)
          ProjectGate.leave(project.id)
        end)

      Process.sleep(50)
      assert Process.alive?(holder)

      patient = Keyword.merge(opts, gate_attempts: 200, gate_sleep_ms: 20)
      assert :ok = Worker.execute(task.id, :verifier, patient)

      assert Repo.get!(TaskSchema, task.id).status == :in_review
      assert counter |> File.read!() |> String.split("\n", trim: true) |> length() == 1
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

    # --- FAB-404.4: the battery is one per project, even across worktrees -------------------

    # `tools/hold.js` stands for a port or a database every worktree shares: it takes
    # `<dir>/held` with O_EXCL, keeps it for a few seconds and gives it back; if the file is already
    # there it fails with "held". `<dir>/log` records when each run started and ended.
    defp hold_script!(root, dir) do
      File.mkdir_p!(dir)
      on_exit(fn -> File.rm_rf(dir) end)
      escaped = String.replace(dir, "\\", "/")

      write(root, "tools/hold.js", """
      const fs = require('fs');
      const dir = '#{escaped}';
      let fd;
      try { fd = fs.openSync(dir + '/held', 'wx'); } catch (e) { console.log('held'); process.exit(1); }
      fs.appendFileSync(dir + '/log', 'start ' + Date.now() + '\\n');
      setTimeout(() => {
        fs.appendFileSync(dir + '/log', 'end ' + Date.now() + '\\n');
        fs.closeSync(fd);
        fs.unlinkSync(dir + '/held');
      }, 4000);
      """)

      {:ok, _} = git(root, ["add", "-A"])
      {:ok, %{code: 0}} = git(root, ["commit", "-m", "hold script"])
      :ok
    end

    defp hold_dir, do: Path.join(System.tmp_dir!(), "hold-#{System.unique_integer([:positive])}")

    defp run_script(program, args) do
      [
        Fake.response(
          blocks: [
            %{
              type: :tool_use,
              id: "1",
              name: "run",
              arguments: %{"program" => program, "args" => args}
            }
          ],
          stop_reason: :tool_use
        ),
        Fake.response()
      ]
    end

    defp wait_until(fun, attempts \\ 300) do
      cond do
        fun.() -> :ok
        attempts == 0 -> flunk("condition never held")
        true -> Process.sleep(50) && wait_until(fun, attempts - 1)
      end
    end

    defp battery_log(dir) do
      dir
      |> Path.join("log")
      |> File.read!()
      |> String.split("\n", trim: true)
      |> Enum.map(fn line ->
        [kind, at] = String.split(line)
        {String.to_integer(at), kind}
      end)
      |> Enum.sort()
      |> Enum.map(&elem(&1, 1))
    end

    test "FAB-404.4: the verifier's battery and a builder's rehearsal of it never run at once",
         %{root: root, project: project, opts: opts} do
      dir = hold_dir()
      hold_script!(root, dir)

      verified =
        wt_task!(
          project,
          %{status: :in_testing, code: "T-601", title: "add a"},
          "lib/a.ex",
          "node tools/hold.js"
        )

      built!(project, verified, opts, "lib/a.ex", "code")

      builder =
        wt_task!(
          project,
          %{status: :ready, code: "T-602", title: "add b"},
          "lib/b.ex",
          "node tools/hold.js"
        )

      {:ok, needle} = Fake.start(script: run_script("node", ["tools/hold.js"]))
      Application.put_env(:factory, :test_needle, needle)

      rehearsal = Elixir.Task.async(fn -> Worker.execute(builder.id, :builder, opts) end)
      wait_until(fn -> File.exists?(Path.join(dir, "held")) end)

      assert :ok = Worker.execute(verified.id, :verifier, opts)
      assert :ok = Elixir.Task.await(rehearsal, 60_000)

      assert Repo.get!(TaskSchema, verified.id).status == :in_review
      assert battery_log(dir) == ["start", "end", "start", "end"]
      refute inspect(Fake.seen(needle)) =~ "held"
    end

    test "FAB-404.4: a command that is neither a criterion nor the suite does not wait",
         %{project: project, opts: opts} do
      task =
        wt_task!(
          project,
          %{status: :ready, code: "T-603", title: "add b"},
          "lib/b.ex",
          "node tools/touch.js"
        )

      hold_gate!({:battery, project.id}, :exclusive)
      {:ok, needle} = Fake.start(script: run_script("node", ["-e", "console.log(4242)"]))
      Application.put_env(:factory, :test_needle, needle)

      job = Elixir.Task.async(fn -> Worker.execute(task.id, :builder, opts) end)
      assert {:ok, :ok} = Elixir.Task.yield(job, 20_000) || Elixir.Task.shutdown(job)
      assert inspect(Fake.seen(needle)) =~ "4242"
    end

    test "FAB-404.4: past the wait, the tool refuses and the verifier takes a wall",
         %{root: root, project: project, opts: opts} do
      hold_script!(root, hold_dir())

      verified =
        wt_task!(
          project,
          %{status: :in_testing, code: "T-604", title: "add a"},
          "lib/a.ex",
          "node tools/hold.js"
        )

      built!(project, verified, opts, "lib/a.ex", "code")

      builder =
        wt_task!(
          project,
          %{status: :ready, code: "T-605", title: "add b"},
          "lib/b.ex",
          "node tools/hold.js"
        )

      hold_gate!({:battery, project.id}, :exclusive)
      short = Keyword.put(opts, :battery_wait_ms, 100)

      assert {:wall, seconds} = Worker.execute(verified.id, :verifier, short)
      assert seconds > 0
      assert Repo.get!(TaskSchema, verified.id).status == :in_testing

      {:ok, needle} = Fake.start(script: run_script("node", ["tools/hold.js"]))
      Application.put_env(:factory, :test_needle, needle)

      assert :ok = Worker.execute(builder.id, :builder, short)
      assert inspect(Fake.seen(needle)) =~ "battery is running in another task's tree"
    end

    # A `run` stuck past five minutes lets the session's prompt cache (5 min) expire, and the
    # next turn writes the whole context again: a builder waits at most
    # `:builder_battery_wait_ms` and gets the busy refusal; the verifier keeps its long wait.
    defp builder_cap!(ms) do
      before = Application.fetch_env(:factory, :builder_battery_wait_ms)
      Application.put_env(:factory, :builder_battery_wait_ms, ms)

      on_exit(fn ->
        case before do
          {:ok, value} -> Application.put_env(:factory, :builder_battery_wait_ms, value)
          :error -> Application.delete_env(:factory, :builder_battery_wait_ms)
        end
      end)
    end

    test "FAB-404.4: a builder rehearsing the suite waits only its own cap, then is refused",
         %{root: root, project: project, opts: opts} do
      write(
        root,
        "_management/ci.json",
        Jason.encode!(%{"stages" => [%{"name" => "tests", "command" => "node tools/touch.js"}]})
      )

      {:ok, _} = git(root, ["add", "-A"])
      {:ok, %{code: 0}} = git(root, ["commit", "-m", "suite"])

      builder =
        wt_task!(project, %{status: :ready, code: "T-607", title: "add b"}, "lib/b.ex", nil)

      builder_cap!(200)
      hold_gate!({:battery, project.id}, :exclusive)
      {:ok, needle} = Fake.start(script: run_script("node", ["tools/touch.js"]))
      Application.put_env(:factory, :test_needle, needle)

      # Without the cap the builder would wait the verifier's wait (the suite's timeout plus a
      # minute); the whole dispatch, worktree included, fits well inside 30 s.
      job = Elixir.Task.async(fn -> Worker.execute(builder.id, :builder, opts) end)
      assert {:ok, :ok} = Elixir.Task.yield(job, 30_000) || Elixir.Task.shutdown(job)
      assert inspect(Fake.seen(needle)) =~ "battery is running in another task's tree"
    end

    test "FAB-404.4: the builder's cap does not shorten the verifier's wait",
         %{project: project, opts: opts} do
      verified =
        wt_task!(
          project,
          %{status: :in_testing, code: "T-608", title: "add a"},
          "lib/a.ex",
          "node tools/touch.js"
        )

      built!(project, verified, opts, "lib/a.ex", "code")

      # The verifier's wait is well above the cap and above its own setup (~1.6 s under load),
      # so applying the cap (100 ms) to it would show.
      builder_cap!(100)
      hold_gate!({:battery, project.id}, :exclusive)
      wait_ms = 4_000
      long = Keyword.put(opts, :battery_wait_ms, wait_ms)

      started = System.monotonic_time(:millisecond)
      assert {:wall, _} = Worker.execute(verified.id, :verifier, long)

      assert System.monotonic_time(:millisecond) - started >= wait_ms
      assert Repo.get!(TaskSchema, verified.id).status == :in_testing
    end

    test "FAB-404.4: :shared never asks for the battery", %{project: project} do
      name = :"battery_gate_#{System.unique_integer([:positive])}"
      start_supervised!({ProjectGate, name: name})
      test = self()

      holder =
        spawn_link(fn ->
          send(
            test,
            {:held, ProjectGate.enter({:battery, project.id}, :exclusive, server: name)}
          )

          receive do
            :release -> :ok
          end
        end)

      assert_receive {:held, :ok}
      on_exit(fn -> if Process.alive?(holder), do: send(holder, :release) end)

      task =
        wt_task!(project, %{status: :in_testing, code: "T-606"}, "lib/a.ex", "node --version")

      quiet_verifier()

      shared = [isolation: :shared, gate: name, battery_wait_ms: 100]
      assert :ok = Worker.execute(task.id, :verifier, shared)

      assert %{writer: ^holder} =
               ProjectGate.state({:battery, project.id}, server: name)

      assert %{writer: nil, readers: []} =
               ProjectGate.state(project.id, server: name)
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

  # Runs the real reviewer and returns `{target status, cycle outcome}`. Tool requests go in the
  # first turn; the text blocks are the FINAL message (what the agent concluded).
  defp review!(project, blocks) do
    {tools, texts} = Enum.split_with(blocks, &(&1.type == :tool_use))
    final = Fake.response(blocks: if(texts == [], do: [text("done")], else: texts))

    script =
      if tools == [],
        do: [final],
        else: [Fake.response(blocks: tools, stop_reason: :tool_use), final]

    {:ok, needle} = Fake.start(script: script)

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
