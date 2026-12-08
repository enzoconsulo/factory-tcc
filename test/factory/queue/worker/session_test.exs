defmodule Factory.Queue.Worker.SessionTest do
  @moduledoc """
  The agent's session (`Factory.Queue.Worker.Session`): the doctrine by track, the message and
  its memory, the real tools, the reports, the reviewer's diff and the verifier with no session.
  """

  # async: false: the sandboxed connection is shared with the processes the dispatch starts
  # (and, in `Factory.Queue.WorkerTest`, with a REAL Oban), which is global to the Repo.
  use Factory.QueueWorkerCase, async: false

  @no_commit_sentence "This task has no commit: its builder changed nothing in the areas. " <>
                        "The executed criteria ran on the tree as it is."

  alias Ecto.Adapters.SQL
  alias Factory.Agents.Supervisor, as: AgentSupervisor
  alias Factory.Embedder.Fake, as: EmbedderFake
  alias Factory.Events
  alias Factory.Memory.Chunk
  alias Factory.Memory.Context
  alias Factory.Memory.Feed
  alias Factory.Milestone.Gates
  alias Factory.Projects.Milestone
  alias Factory.Projects.Phase
  alias Factory.Projects.Project
  alias Factory.Provider.Fake
  alias Factory.Publishing.Git
  alias Factory.Queue.Worker
  alias Factory.Quota
  alias Factory.Tasks.Area
  alias Factory.Tasks.Cycle
  alias Factory.Tasks.Scheduler
  alias Factory.Tasks.Task, as: TaskSchema

  defp read_doctrine!(path) do
    :factory
    |> Application.app_dir("priv")
    |> Path.join("doctrine/#{path}")
    |> File.read!()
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

    test "both reviewers are told to judge an area with no file under conformance (R-N7)" do
      for domain <- ["software", "presentation"] do
        doctrine =
          Worker.doctrine_for(%TaskSchema{project: %Project{domain: domain}}, :reviewer)
          |> String.replace(~r/\s+/, " ")

        assert doctrine =~
                 "When the block names areas of the task that hold no file, the factory " <>
                   "committed the other areas and decided nothing. Judge it under Conformance"

        assert doctrine =~ "it is not a finding, not even a `low` one."
      end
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

    # FAB-707.37 (R-U3b): the L3 hint asks with the surface of the task's project.
    test "on a project of the none surface, reading index.html gives no interface hint" do
      root = Path.join(System.tmp_dir!(), "worker-hint-#{System.unique_integer([:positive])}")
      File.mkdir_p!(Path.join(root, "_management/conception"))
      File.write!(Path.join(root, "index.html"), "<p>hi</p>")

      File.write!(
        Path.join(root, "_management/conception/roadmap.json"),
        Jason.encode!(%{"surface" => "none", "phases" => [%{"id" => "P1"}]})
      )

      levers_before = Application.get_env(:factory, :catalog_levers)
      Application.put_env(:factory, :catalog_levers, [:l3])

      on_exit(fn ->
        File.rm_rf(root)

        case levers_before do
          nil -> Application.delete_env(:factory, :catalog_levers)
          value -> Application.put_env(:factory, :catalog_levers, value)
        end
      end)

      project =
        %Project{}
        |> Project.changeset(%{name: "hint-#{System.unique_integer([:positive])}", path: root})
        |> Repo.insert!()

      task = task!(project, %{status: :ready})
      %Area{} |> Area.changeset(%{task_id: task.id, path: "index.html"}) |> Repo.insert!()

      read = %{type: :tool_use, id: "1", name: "read", arguments: %{"path" => "index.html"}}

      {:ok, needle} =
        Fake.start(
          script: [Fake.response(blocks: [read], stop_reason: :tool_use), Fake.response()]
        )

      Application.put_env(:factory, :test_needle, needle)

      assert :ok = Worker.execute(task.id, :builder)
      assert [_first, second] = Fake.seen(needle)
      assert inspect(second.messages) =~ "<p>hi</p>"
      refute inspect(second.messages) =~ "Catalog entry `interface`"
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

    # R-Z53: a task that writes a file of the delivery package reads what the gate will ask.
    test "builder and reviewer of a package task read the delivery package; others, nothing",
         %{project: project} do
      File.write!(Path.join(project.path, "serve.mjs"), "const p = process.env.PORT;
")
      message_of = fn needle -> hd(hd(Fake.seen(needle)).messages).content end

      for {role, status} <- [builder: :ready, reviewer: :in_review] do
        task =
          task!(project, %{status: status, code: "T-9#{if role == :builder, do: 10, else: 20}"})

        area!(task, ".env.example")

        other =
          task!(project, %{status: status, code: "T-9#{if role == :builder, do: 11, else: 21}"})

        area!(other, "lib/a.ex")

        script = if role == :builder, do: [Fake.response()], else: approving_reviewer()
        {:ok, needle} = Fake.start(script: script)
        Application.put_env(:factory, :test_needle, needle)
        assert :ok = Worker.execute(task.id, role)
        assert message_of.(needle) =~ "<delivery-package>
"
        assert message_of.(needle) =~ "declares PORT (read by the code)"
        assert message_of.(needle) =~ "this section prevails"

        {:ok, needle2} = Fake.start(script: script)
        Application.put_env(:factory, :test_needle, needle2)
        assert :ok = Worker.execute(other.id, role)
        refute message_of.(needle2) =~ "<delivery-package>
"
      end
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
      assert message2.content =~ ~s(<diff commits="0")
      assert message2.content =~ @no_commit_sentence
      refute message.content =~ @no_commit_sentence
    end

    # R-Z40 (FAB-707.23): git failing is not "no commit": the block stays out.
    test "the reviewer's message has no diff block when git fails" do
      root = Path.join(System.tmp_dir!(), "no-git-#{System.unique_integer([:positive])}")
      File.mkdir_p!(root)
      on_exit(fn -> File.rm_rf(root) end)

      project = project_at!(root)
      task = task!(project, %{status: :in_review, code: "T-302", title: "no repo"})
      area!(task, "lib/a.ex")
      {:ok, needle} = Fake.start(script: approving_reviewer())
      Application.put_env(:factory, :test_needle, needle)

      assert :ok = Worker.execute(task.id, :reviewer)

      assert [request | _] = Fake.seen(needle)
      [message] = request.messages
      # the doctrine in the same message names the block, so look for the sentence and the end tag
      refute message.content =~ @no_commit_sentence
      refute message.content =~ "</diff>"
    end

    # R-Z43 (FAB-707.23): a milestone's corrective, no commit, every criterion executed: no session.
    defp corrective_in_review!(root, levels, cited? \\ true) do
      # `git log` fails on a repository with no commit at all (the diff is then not built)
      assert {:ok, %{code: 0}} = git(root, ["commit", "--allow-empty", "-m", "init: base"])
      project = project_at!(root)
      task = task!(project, %{status: :in_review, code: "T-310", title: "fix: gate"})
      area!(task, "lib/a.ex")

      for level <- levels do
        if level == :executed,
          do: criterion_with_command!(task, "c", "true"),
          else: criterion_without_command!(task, "c")
      end

      if cited? do
        # `true`: a corrective's row; `:plan`: the row the plan writes, with no mark (R-Z49)
        phase =
          Repo.insert!(
            Phase.changeset(%Phase{}, %{
              project_id: project.id,
              version: "P1",
              position: 1
            })
          )

        Repo.insert!(
          Milestone.changeset(%Milestone{}, %{
            phase_id: phase.id,
            title: "fix: gate x",
            task_code: task.code,
            position: 1,
            corrective: cited? == true
          })
        )
      end

      {:ok, needle} = Fake.start(script: approving_reviewer())
      Application.put_env(:factory, :test_needle, needle)
      {task, needle}
    end

    test "a milestone corrective with no commit and only executed criteria closes with no session" do
      {task, needle} = corrective_in_review!(git_root!(), [:executed, :executed])

      assert :ok = Worker.execute(task.id, :reviewer)

      assert Fake.seen(needle) == []
      assert Repo.get!(TaskSchema, task.id).status == :done
      cycle = Repo.one!(from(c in Cycle, where: c.task_id == ^task.id and c.role == "reviewer"))
      assert cycle.outcome == "approved"
      assert cycle.report =~ "Closed without a review session; the milestone runs again."
    end

    test "with one criterion not executed the corrective still goes to the reviewer" do
      {task, needle} = corrective_in_review!(git_root!(), [:executed, :inspected])

      assert :ok = Worker.execute(task.id, :reviewer)

      assert [_request | _] = Fake.seen(needle)
    end

    test "a task the plan's milestone row cites (no corrective mark) still goes to the reviewer" do
      {task, needle} = corrective_in_review!(git_root!(), [:executed], :plan)

      assert :ok = Worker.execute(task.id, :reviewer)

      assert [_request | _] = Fake.seen(needle)
    end

    test "a task no milestone cites still goes to the reviewer, with the empty diff block" do
      {task, needle} = corrective_in_review!(git_root!(), [:executed], false)

      assert :ok = Worker.execute(task.id, :reviewer)

      assert [request | _] = Fake.seen(needle)
      assert hd(request.messages).content =~ ~s(<diff commits="0")
    end

    test "a milestone corrective WITH a commit still goes to the reviewer" do
      root = git_root!()
      write(root, "lib/a.ex", "x\n")
      assert {:ok, %{code: 0}} = git(root, ["add", "--", "lib/a.ex"])
      assert {:ok, %{code: 0}} = git(root, ["commit", "-m", "T-310: fix"])
      {task, needle} = corrective_in_review!(root, [:executed])

      assert :ok = Worker.execute(task.id, :reviewer)

      assert [_request | _] = Fake.seen(needle)
    end

    # R-Z47 (FAB-407.5): the first builder dispatch of a milestone corrective whose criteria
    # already run green opens no session.
    @green "git rev-parse --git-dir"
    defp ready_corrective!(criteria, cited? \\ true) do
      root = git_root!()
      assert {:ok, %{code: 0}} = git(root, ["commit", "--allow-empty", "-m", "init: base"])
      project = project_at!(root)
      task = task!(project, %{status: :ready, code: "T-320", title: "fix: gate"})
      area!(task, "lib/a.ex")

      for command <- criteria do
        if command,
          do: criterion_with_command!(task, "c", command),
          else: criterion_without_command!(task, "c")
      end

      if cited? do
        # `true`: a corrective's row; `:plan`: the row the plan writes, with no mark (R-Z49)
        phase =
          Repo.insert!(
            Phase.changeset(%Phase{}, %{project_id: project.id, version: "P1", position: 1})
          )

        Repo.insert!(
          Milestone.changeset(%Milestone{}, %{
            phase_id: phase.id,
            title: "fix: gate x",
            task_code: task.code,
            position: 1,
            corrective: cited? == true
          })
        )
      end

      {task, script!([Fake.response()])}
    end

    test "a corrective whose criteria already run green opens no builder session" do
      {task, needle} = ready_corrective!([@green, @green])

      assert :ok = Worker.execute(task.id, :builder)

      assert Fake.seen(needle) == []
      assert Repo.get!(TaskSchema, task.id).status == :in_testing
      cycle = Repo.one!(from(c in Cycle, where: c.task_id == ^task.id and c.role == "builder"))
      assert cycle.report =~ "Every criterion already runs green in the task's tree"
    end

    test "a by-product of the criterion's command is set aside: no dispatch, no commit of the task" do
      {task, needle} = ready_corrective!(["node regen.js"])
      root = task |> Repo.preload(:project) |> Map.fetch!(:project) |> Map.fetch!(:path)
      write(root, "lib/a.ex", "first")
      write(root, "regen.js", "require('fs').writeFileSync('lib/a.ex', 'rewritten')")
      assert {:ok, %{code: 0}} = git(root, ["add", "-A"])
      assert {:ok, %{code: 0}} = git(root, ["commit", "-m", "base"])

      assert :ok = Worker.execute(task.id, :builder)

      assert Fake.seen(needle) == []
      assert Repo.get!(TaskSchema, task.id).status == :in_testing
      assert {:ok, %{commits: []}} = Git.task_diff(root, task.code, ["lib/a.ex"])
      assert {:ok, %{stdout: stashes}} = git(root, ["stash", "list"])
      assert stashes =~ "factory: T-320 criteria by-products"
    end

    test "a screens gate that exits 0 without the screens keeps the builder session" do
      {task, needle} = ready_corrective!(["node gates/screens.js"])
      task = Repo.preload(task, :project)
      root = task.project.path
      write(root, "gates/screens.js", "process.exit(0);
")
      quality = %{"screens" => "stage", "pages" => ["main", "detail"], "widths" => []}
      roadmap = %{"quality" => quality, "phases" => [%{"id" => "P1", "interface" => true}]}
      write(root, "_management/conception/roadmap.json", Jason.encode!(roadmap))
      _path = Gates.write_contract(roadmap, nil, root, %{"id" => "P1"})

      Repo.update_all(Milestone, set: [title: "fix: gate screens"])

      assert :ok = Worker.execute(task.id, :builder)
      assert [_ | _] = Fake.seen(needle)
    end

    test "a failing criterion keeps the builder session" do
      {task, needle} = ready_corrective!([@green, "git rev-parse --verify refs/nope"])
      assert :ok = Worker.execute(task.id, :builder)
      assert [_ | _] = Fake.seen(needle)
    end

    test "an inspected criterion keeps the builder session" do
      {task, needle} = ready_corrective!([@green, nil])
      assert :ok = Worker.execute(task.id, :builder)
      assert [_ | _] = Fake.seen(needle)
    end

    test "a task the plan's milestone row cites keeps the builder session, green criteria or not" do
      {task, needle} = ready_corrective!([@green], :plan)
      assert :ok = Worker.execute(task.id, :builder)
      assert [_ | _] = Fake.seen(needle)
    end

    test "a planned task keeps the builder session even with green criteria" do
      {task, needle} = ready_corrective!([@green], false)
      assert :ok = Worker.execute(task.id, :builder)
      assert [_ | _] = Fake.seen(needle)
    end

    test "a corrective back from a rejection keeps the builder session" do
      {task, needle} = ready_corrective!([@green])

      Repo.insert!(
        Cycle.changeset(%Cycle{}, %{task_id: task.id, number: 1, role: "reviewer", outcome: "x"})
      )

      assert :ok = Worker.execute(task.id, :builder)
      assert [_ | _] = Fake.seen(needle)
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

    # R-N7 (FAB-407.7): an area with no file is said to the reviewer, inside the `<diff>` block.
    test "the reviewer's diff names the areas with no file; with every area present, no line" do
      root = git_root!()
      write(root, "lib/a.ex", "code\n")
      write(root, "lib/b.ex", "code\n")
      assert {:ok, %{code: 0}} = git(root, ["add", "--", "lib/a.ex", "lib/b.ex"])
      assert {:ok, %{code: 0}} = git(root, ["commit", "-m", "T-320: add a and b"])

      project = project_at!(root)
      task = task!(project, %{status: :in_review, code: "T-320", title: "add a and b"})
      area!(task, "lib/a.ex")
      area!(task, "e2e/never.spec.ts")
      area!(task, "lib/b.ex")
      {:ok, needle} = Fake.start(script: approving_reviewer())
      Application.put_env(:factory, :test_needle, needle)

      assert :ok = Worker.execute(task.id, :reviewer)

      assert [request | _] = Fake.seen(needle)
      [message] = request.messages
      [_, diff] = String.split(message.content, "<diff commits=", parts: 2)

      assert diff =~
               "[areas of this task with no file in the repository: e2e/never.spec.ts. " <>
                 "The commit carried the other areas and nothing was decided about these: " <>
                 "judge under conformance whether the request needs them]"

      assert diff |> String.split("</diff>") |> hd() |> String.contains?("e2e/never.spec.ts")

      write(root, "lib/c.ex", "code\n")
      assert {:ok, %{code: 0}} = git(root, ["add", "--", "lib/c.ex"])
      assert {:ok, %{code: 0}} = git(root, ["commit", "-m", "T-321: add c"])

      whole = task!(project, %{status: :in_review, code: "T-321", title: "add c"})
      area!(whole, "lib/a.ex")
      area!(whole, "lib/c.ex")
      {:ok, needle2} = Fake.start(script: approving_reviewer())
      Application.put_env(:factory, :test_needle, needle2)

      assert :ok = Worker.execute(whole.id, :reviewer)

      assert [request2 | _] = Fake.seen(needle2)
      [message2] = request2.messages
      assert message2.content =~ "<diff commits="
      refute message2.content =~ "with no file in the repository"
    end

    # FAB-404.13: the gate's warnings do not fail the verifier, so the reviewer is who reads them.
    test "the reviewer of a screen task reads the gate's warnings; a task with no screen does not" do
      gate_before = Application.get_env(:factory, :interface_gate)
      on_exit(fn -> Application.put_env(:factory, :interface_gate, gate_before) end)
      Application.put_env(:factory, :interface_gate, enabled: true, detector: false)

      root = git_root!()
      write(root, "_management/DESIGN.md", "# Design\n\nBrand: #0E4A47\n")
      write(root, "src/App.tsx", "export const App = () => null;\nconst c = '#0E4A47';\n")
      write(root, "lib/a.ex", "x = \"#0E4A47\"\n")
      assert {:ok, %{code: 0}} = git(root, ["add", "--", "src/App.tsx", "lib/a.ex"])
      assert {:ok, %{code: 0}} = git(root, ["commit", "-m", "T-330: add the app"])

      project = project_at!(root)
      screen = task!(project, %{status: :in_review, code: "T-330", title: "add the app"})
      area!(screen, "src/App.tsx")
      {:ok, needle} = Fake.start(script: approving_reviewer())
      Application.put_env(:factory, :test_needle, needle)

      assert :ok = Worker.execute(screen.id, :reviewer)

      assert [request | _] = Fake.seen(needle)
      [message] = request.messages
      assert message.content =~ "<interface-gate>"
      assert message.content =~ "colour-literal-outside-theme — src/App.tsx:2 — #0E4A47"

      server = task!(project, %{status: :in_review, code: "T-331", title: "the server"})
      area!(server, "lib/a.ex")
      {:ok, needle2} = Fake.start(script: approving_reviewer())
      Application.put_env(:factory, :test_needle, needle2)

      assert :ok = Worker.execute(server.id, :reviewer)

      assert [request2 | _] = Fake.seen(needle2)
      [message2] = request2.messages
      refute message2.content =~ "<interface-gate>"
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
  end
end
