defmodule Factory.Conception.PhasesTest do
  @moduledoc """
  FAB-407.5: the roadmap becomes tasks, one phase at a time, with the fake provider (no spend).
  Phase N closed with an approved milestone plans N+1 once; a failed milestone plans nothing; the
  end of the roadmap marks the project ready for delivery; trouble reassesses ONLY the rest.

  `async: false`: the Oban instance is global.
  """

  use Factory.DataCase, async: false
  use Oban.Testing, repo: Factory.Repo

  import Ecto.Query, only: [from: 2]

  alias Factory.Conception
  alias Factory.Conception.Phases
  alias Factory.Conception.Phases.Worker
  alias Factory.Projects.Phase
  alias Factory.Projects.PlanningRun
  alias Factory.Projects.Project
  alias Factory.Provider.Fake
  alias Factory.Publishing.Git
  alias Factory.Security.Audit
  alias Factory.SimulatedUsers
  alias Factory.Tasks.Criterion
  alias Factory.Tasks.Task
  alias Factory.Tools.Command
  alias Factory.Tools.ProcessTree

  setup do
    root = Path.join(System.tmp_dir!(), "phases-#{System.unique_integer([:positive])}")
    File.mkdir_p!(Path.join(root, "_management"))
    # a first plan on a tree without ci.json must have a task owning it; these plans do not
    File.write!(Path.join(root, "_management/ci.json"), "{}")
    on_exit(fn -> File.rm_rf(root) end)

    project =
      %Project{}
      |> Project.changeset(%{
        name: "phases-#{System.unique_integer([:positive])}",
        path: root,
        conception_state: "awaiting_approval"
      })
      |> Repo.insert!()

    dir = Conception.directory(project)
    File.mkdir_p!(dir)
    File.write!(Path.join(dir, "roadmap.json"), Jason.encode!(roadmap(["P1", "P2"])))
    %{project: project, dir: dir}
  end

  defp entry(id, depends_on) do
    %{
      "id" => id,
      "title" => "phase #{id}",
      "objective" => "what is true after #{id}",
      "deliverables" => ["thing #{id}"],
      "milestone" => %{"criterion" => "#{id} works", "command" => "mix test test/x_test.exs"},
      "planned_tasks" => Enum.map(1..8, &"task #{id}.#{&1}"),
      "depends_on" => depends_on
    }
  end

  defp roadmap(ids) do
    phases =
      ids
      |> Enum.with_index()
      |> Enum.map(fn {id, i} -> entry(id, if(i == 0, do: [], else: [Enum.at(ids, i - 1)])) end)

    %{"phases" => phases}
  end

  # `deps`: task id => ids it depends on (default: none).
  defp plan_answer(version, deps \\ %{}, phases \\ nil, type \\ nil) do
    tasks =
      for id <- 1..8 do
        %{
          "id" => id,
          "title" => "#{version} task #{id}",
          "goal" => "part #{id}",
          "context" => "c",
          "areas" => ["lib/#{String.downcase(version)}_#{id}.ex", "test/x_#{id}_test.exs"],
          "criteria" => [%{"text" => "ok", "command" => "mix test test/x_#{id}_test.exs"}],
          "dependencies" => Map.get(deps, id, []),
          "reads" =>
            for(dep <- Map.get(deps, id, []), do: "lib/#{String.downcase(version)}_#{dep}.ex")
        }
      end

    phases =
      phases ||
        [
          %{
            "version" => version,
            "title" => "phase #{version}",
            "milestones" => [%{"title" => "m", "task" => 1}]
          }
        ]

    body = %{"tasks" => tasks, "phases" => phases}
    body = if phases == :omit, do: Map.delete(body, "phases"), else: body
    body = if type, do: Map.merge(body, %{"type" => type, "stack" => []}), else: body
    text = "```json\n#{Jason.encode!(body)}\n```"
    Fake.response(blocks: [%{type: :text, text: text}])
  end

  defp critic(phases, scope_changed) do
    body = Jason.encode!(%{"phases" => phases, "scope_changed" => scope_changed})
    Fake.response(blocks: [%{type: :text, text: "```json\n#{body}\n```"}])
  end

  defp script(list) do
    {:ok, needle} = Fake.start(script: list)
    needle
  end

  # The configured provider answering from the needle in the app env: a job runs with no opts.
  defmodule NeedleProvider do
    @moduledoc false
    def chat(request, opts),
      do:
        Fake.chat(
          request,
          Keyword.put(opts, :needle, Application.fetch_env!(:factory, :phases_test_needle))
        )
  end

  # The reassessment the 2nd failed milestone enqueued (FAB-407.15), run with the critic of `needle`.
  defp run_reassess!(project, needle) do
    assert_enqueued(worker: Worker, args: %{project_id: project.id, reassess: "P1"})
    Application.put_env(:factory, :phases_test_needle, needle)
    on_exit(fn -> Application.delete_env(:factory, :phases_test_needle) end)
    with_provider(NeedleProvider)
    perform_job(Worker, %{project_id: project.id, reassess: "P1"})
  end

  defp approve!(project) do
    {:ok, approved} = Conception.approve(project)
    approved
  end

  defp tasks_of(project, prefix) do
    Repo.all(from(t in Task, where: t.project_id == ^project.id and like(t.title, ^"#{prefix}%")))
  end

  # Marks the tasks of a phase done and returns its DB phase.
  defp finish!(project, version) do
    from(t in Task, where: t.project_id == ^project.id and like(t.title, ^"#{version} %"))
    |> Repo.update_all(set: [status: :done])

    Repo.get_by!(Phase, project_id: project.id, version: version)
  end

  defp passed(_project, _entry), do: :passed
  defp failed(_project, _entry), do: :failed
  defp delivered(_root), do: :ok

  # Forwards the roadmap events of this test to the test process.
  defp listen(name) do
    id = "phases-test-#{System.unique_integer([:positive])}"
    pid = self()
    :telemetry.attach(id, name, fn n, _m, meta, _c -> send(pid, {:event, n, meta}) end, nil)
    on_exit(fn -> :telemetry.detach(id) end)
  end

  describe "the conception files are committed in the generated project (FAB-407.5)" do
    defp git!(root, args) do
      # Through `Command`, which waits for the end of the stream: `System.cmd/3` now and then
      # hands back git's output empty on Windows (FAB-503.5).
      {:ok, %{code: 0, stdout: out}} =
        Command.run(root, "git", ["-c", "user.name=t", "-c", "user.email=t@t"] ++ args)

      out
    end

    setup %{project: project} do
      git!(project.path, ["init"])
      File.write!(Path.join(project.path, ".gitignore"), "_build/\n")
      git!(project.path, ["add", ".gitignore"])
      git!(project.path, ["commit", "-m", "init"])
      :ok
    end

    test "after approve and plan_phase nothing is pending in _management/conception/", %{
      project: project
    } do
      approved = approve!(project)
      assert git!(project.path, ["status", "--porcelain", "--", "_management/conception"]) == ""

      assert {:ok, _} = Phases.plan_phase(approved, "P1", needle: script([plan_answer("P1")]))
      assert git!(project.path, ["status", "--porcelain", "--", "_management/conception"]) == ""
      assert git!(project.path, ["log", "--format=%s"]) =~ "chore(conception):"
    end

    test "a task commit is not refused after a conception", %{project: project} do
      approved = approve!(project)
      {:ok, _} = Phases.plan_phase(approved, "P1", needle: script([plan_answer("P1")]))

      File.mkdir_p!(Path.join(project.path, "lib"))
      File.write!(Path.join(project.path, "lib/p1_1.ex"), "defmodule P11 do\nend\n")

      # ci.json is the setup's, not the conception's: it travels with the task's areas
      assert {:ok, _} =
               Git.commit(project.path, ["lib/p1_1.ex", "_management/ci.json"], "T-001: first")
    end

    test "commit_artifacts/1 is idempotent and tolerates a project without a repository", %{
      project: project
    } do
      assert :ok = Conception.commit_artifacts(project)
      assert :ok = Conception.commit_artifacts(project)

      bare = Path.join(System.tmp_dir!(), "bare-#{System.unique_integer([:positive])}")
      File.mkdir_p!(bare)
      on_exit(fn -> File.rm_rf(bare) end)
      assert {:warn, :no_repository} = Conception.commit_artifacts(%Project{path: bare})
    end
  end

  describe "approve releases phase 1" do
    test "approving enqueues the planner of P1, once", %{project: project} do
      approved = approve!(project)
      assert approved.conception_state == "approved"
      assert_enqueued(worker: Worker, args: %{project_id: project.id, plan: "P1"})
      assert {:ok, 0} = Phases.enqueue_first(approved)
      assert [_one] = all_enqueued(worker: Worker)
    end

    test "the plan of the first phase carries no delivery package (R-Z53)", %{project: project} do
      needle = script([plan_answer("P1")])
      {:ok, _} = Phases.plan_phase(approve!(project), "P1", needle: needle)
      [request] = Fake.seen(needle)
      refute inspect(request.messages, limit: :infinity) =~ "delivery-package"
    end

    test "the P1 job plans the phase with the first-phase model", %{project: project} do
      approved = approve!(project)
      needle = script([plan_answer("P1")])

      assert {:ok, %{phase: "P1", model: "opus-5", tasks: tasks}} =
               Phases.plan_phase(approved, "P1", needle: needle)

      assert length(tasks) == 8
      assert [%{model: "opus-5"}] = Fake.seen(needle)
      assert Phases.state(approved)["phases"]["P1"]["status"] == "planned"
    end

    test "the model per phase comes from the config" do
      road = roadmap(["P1", "P2"])
      assert Phases.model_for(road, "P1") == "opus-5"
      assert Phases.model_for(road, "P2") == "sonnet-5"

      original = Application.get_env(:factory, :phase_planner)
      Application.put_env(:factory, :phase_planner, %{first: "a", rest: "b"})
      on_exit(fn -> Application.put_env(:factory, :phase_planner, original) end)
      assert Phases.model_for(road, "P1") == "a"
      assert Phases.model_for(road, "P2") == "b"
    end
  end

  describe "a planned phase is released for dispatch" do
    @deps %{2 => [1], 3 => [1, 2]}

    defp statuses(project, prefix) do
      project |> tasks_of(prefix) |> Enum.frequencies_by(& &1.status)
    end

    test "P1 and P2 come out with the free tasks ready and the dependents in backlog", %{
      project: project
    } do
      approved = approve!(project)
      needle = script([plan_answer("P1", @deps), plan_answer("P2", @deps)])

      assert {:ok, _} = Phases.plan_phase(approved, "P1", needle: needle)
      assert statuses(approved, "P1 ") == %{ready: 6, backlog: 2}

      phase = finish!(approved, "P1")

      assert {:ok, :planned, _} =
               Phases.close_phase(approved, phase, needle: needle, milestone: &passed/2)

      assert statuses(approved, "P2 ") == %{ready: 6, backlog: 2}
    end

    test "the state of the phase records the shape of the graph and the width issues left", %{
      project: project
    } do
      approved = approve!(project)
      needle = script([plan_answer("P1", @deps)])

      assert {:ok, _} = Phases.plan_phase(approved, "P1", needle: needle)

      assert %{"shape" => shape, "width_issues_left" => 0} =
               get_in(Phases.state(approved), ["phases", "P1"])

      assert %{"tasks" => 8, "depth" => 3, "width" => 6} = shape
    end

    test "promote_ready is idempotent and releases a phase left in backlog", %{project: project} do
      approved = approve!(project)
      needle = script([plan_answer("P1", @deps)])
      assert {:ok, _} = Phases.plan_phase(approved, "P1", needle: needle)

      from(t in Task, where: t.project_id == ^approved.id)
      |> Repo.update_all(set: [status: :backlog])

      assert Phases.promote_ready(approved) == 6
      assert Phases.promote_ready(approved) == 0
      assert statuses(approved, "P1 ") == %{ready: 6, backlog: 2}
    end
  end

  describe "phase N closed plans N+1" do
    setup %{project: project} do
      approved = approve!(project)
      {:ok, _} = Phases.plan_phase(approved, "P1", needle: script([plan_answer("P1")]))
      %{project: approved, phase: finish!(approved, "P1")}
    end

    test "phase 2 nasce once and never duplicates", %{project: project, phase: phase} do
      needle = script([plan_answer("P2"), plan_answer("P2")])

      assert {:ok, :planned, %{phase: "P2", model: "sonnet-5"}} =
               Phases.close_phase(project, phase, needle: needle, milestone: &passed/2)

      assert length(tasks_of(project, "P2 ")) == 8
      assert [%{model: "sonnet-5"}] = Fake.seen(needle)

      assert {:ok, :waiting} =
               Phases.close_phase(project, phase, needle: needle, milestone: &passed/2)

      assert {:error, :already_planned} = Phases.plan_phase(project, "P2", needle: needle)
      assert length(tasks_of(project, "P2 ")) == 8
    end

    test "the P2 planner receives the entry, the approval and what changed", %{
      project: project,
      phase: phase
    } do
      needle = script([plan_answer("P2")])

      {:ok, :planned, _} =
        Phases.close_phase(project, phase, needle: needle, milestone: &passed/2)

      [request] = Fake.seen(needle)
      text = inspect(request.messages, limit: :infinity, printable_limit: :infinity)
      assert text =~ "roadmap-phase"
      assert text =~ "what is true after P2"
      # An old roadmap with no interface phase reads `surface: none` (FAB-407.23): no tile.
      assert text =~ "Visual direction: none"
      assert text =~ "P1 task 1"
    end

    test "only the plan of the LAST phase of a software project carries the delivery package (R-Z53)",
         %{project: project, phase: phase} do
      File.write!(Path.join(project.path, "serve.mjs"), "const p = process.env.PORT;
")
      needle = script([plan_answer("P2")])

      {:ok, :planned, _} =
        Phases.close_phase(project, phase, needle: needle, milestone: &passed/2)

      [request] = Fake.seen(needle)
      text = inspect(request.messages, limit: :infinity, printable_limit: :infinity)
      assert text =~ "<delivery-package>"
      assert text =~ "declares PORT (read by the code)"
    end

    test "the plan of a generic track carries no delivery package (R-Z53)", %{
      project: project,
      phase: phase
    } do
      {:ok, _} = project |> Project.changeset(%{domain: "presentation"}) |> Repo.update()
      needle = script([plan_answer("P2")])

      {:ok, :planned, _} =
        Phases.close_phase(project, phase, needle: needle, milestone: &passed/2)

      [request] = Fake.seen(needle)
      refute inspect(request.messages, limit: :infinity) =~ "delivery-package"
    end

    test "the closing job is unique per phase", %{project: project, phase: phase} do
      task = hd(tasks_of(project, "P1 "))
      assert {:ok, 1} = Phases.maybe_enqueue(task)
      assert {:ok, 0} = Phases.maybe_enqueue(task)
      assert [_one] = all_enqueued(worker: Worker, args: %{phase_id: phase.id})
    end

    test "a failed milestone does not trigger the planner", %{project: project, phase: phase} do
      needle = script([plan_answer("P2")])

      assert {:ok, :milestone_failed} =
               Phases.close_phase(project, phase, needle: needle, milestone: &failed/2)

      assert tasks_of(project, "P2 ") == []
      assert Fake.seen(needle) == []
      assert Phases.state(project)["phases"]["P1"]["milestone_failures"] == 1
    end

    # R-Z49 (FAB-407.5): only the row `fix/3` writes marks a corrective; the plan's row does not.
    test "a failed milestone's corrective row is marked and a planned task's is not", %{
      project: project,
      phase: phase
    } do
      assert {:ok, :milestone_failed} =
               Phases.close_phase(project, phase, needle: script([]), milestone: &failed/2)

      corrective =
        Repo.one!(
          from(t in Task, where: t.project_id == ^project.id and like(t.title, "P1 fix%"))
        )

      # "P1 fix: ..." also matches "P1 " and the DB order is not guaranteed: never pick the corrective.
      planned = project |> tasks_of("P1 ") |> Enum.reject(&(&1.id == corrective.id)) |> hd()

      row = Repo.get_by!(Factory.Projects.Milestone, task_code: corrective.code)
      assert row.corrective

      Repo.insert!(%Factory.Projects.Milestone{
        phase_id: phase.id,
        title: "plan",
        task_code: planned.code,
        position: 99
      })

      assert Phases.milestone_corrective?(corrective)
      refute Phases.milestone_corrective?(planned)
    end
  end

  describe "the real milestone command (FAB-407.5)" do
    setup %{project: project, dir: dir} do
      win? = match?({:win32, _}, :os.type())
      bin = Path.join(project.path, if(win?, do: ".venv/Scripts", else: ".venv/bin"))
      File.mkdir_p!(bin)

      if win? do
        File.write!(Path.join(bin, "pytest.cmd"), "@echo off\r\necho fake-ok\r\nexit /b 0\r\n")
      else
        exe = Path.join(bin, "pytest")
        File.write!(exe, "#!/bin/sh\necho fake-ok\nexit 0\n")
        File.chmod!(exe, 0o755)
      end

      roadmap = roadmap(["P1", "P2"])

      roadmap =
        update_in(roadmap, ["phases", Access.at(0), "milestone", "command"], fn _ ->
          "pytest fake-ok"
        end)

      File.write!(Path.join(dir, "roadmap.json"), Jason.encode!(roadmap))
      approved = approve!(project)
      {:ok, _} = Phases.plan_phase(approved, "P1", needle: script([plan_answer("P1")]))
      %{approved: approved, phase: finish!(approved, "P1")}
    end

    test "a tool that lives only in the project's .venv passes the milestone", ctx do
      needle = script([plan_answer("P2")])

      assert {:ok, :planned, _} =
               Phases.close_phase(ctx.approved, ctx.phase, needle: needle)
    end

    test "a failed milestone records command, exit status and output tail", ctx do
      File.write!(
        Path.join(ctx.dir, "roadmap.json"),
        Jason.encode!(
          update_in(
            roadmap(["P1", "P2"]),
            ["phases", Access.at(0), "milestone", "command"],
            fn _ ->
              "pytest --not-a-real-flag"
            end
          )
        )
      )

      # the fake tool of the setup now fails for real (a missing tool would be inconclusive)
      if match?({:win32, _}, :os.type()) do
        File.write!(
          Path.join(ctx.approved.path, ".venv/Scripts/pytest.cmd"),
          "@echo off
echo 1 failed
exit /b 1
"
        )
      else
        File.write!(Path.join(ctx.approved.path, ".venv/bin/pytest"), "#!/bin/sh
echo 1 failed
exit 1
")
      end

      needle = script([plan_answer("P2")])

      assert {:ok, :milestone_failed} =
               Phases.close_phase(ctx.approved, ctx.phase, needle: needle)

      record = Phases.state(ctx.approved)["phases"]["P1"]["last_milestone_failure"]
      assert record["command"] == "pytest --not-a-real-flag"
      assert is_binary(record["output_tail"]) and record["output_tail"] != ""
      assert Map.has_key?(record, "exit_status")
      assert record["at"] =~ ~r/^\d{4}-\d\d-\d\dT/
    end

    test "a command refused by the allowlist is recorded with the reason", ctx do
      File.write!(
        Path.join(ctx.dir, "roadmap.json"),
        Jason.encode!(
          update_in(
            roadmap(["P1", "P2"]),
            ["phases", Access.at(0), "milestone", "command"],
            fn _ ->
              "curl http://example"
            end
          )
        )
      )

      assert {:ok, :milestone_inconclusive} =
               Phases.close_phase(ctx.approved, ctx.phase, needle: script([]))

      record = Phases.state(ctx.approved)["phases"]["P1"]["last_milestone_inconclusive"]
      assert record["output_tail"] =~ "binary_not_allowed"
    end
  end

  describe "FAB-503.5 · the milestone in worktree isolation runs with the main's dependencies" do
    # A Node project whose main tree never had an install (in `:worktree` only the system writes
    # there, by fast-forward), and a milestone tool that passes only when the installer's product
    # is in the main tree.
    setup %{project: project, dir: dir} do
      root = project.path
      git = &System.cmd("git", &1, cd: root, stderr_to_stdout: true)
      {_, 0} = git.(["init", "-b", "main"])
      {_, 0} = git.(["config", "user.email", "factory@test.local"])
      {_, 0} = git.(["config", "user.name", "Factory Test"])
      File.write!(Path.join(root, ".gitignore"), "node_modules/\n.venv/\n_build/\n")
      File.write!(Path.join(root, "package.json"), ~s({"name": "x"}\n))
      File.write!(Path.join(root, "package-lock.json"), ~s({"lockfileVersion": 3}\n))
      {_, 0} = git.(["add", ".gitignore", "package.json", "package-lock.json"])
      {_, 0} = git.(["commit", "-m", "node project"])

      win? = match?({:win32, _}, :os.type())
      bin = Path.join(root, if(win?, do: ".venv/Scripts", else: ".venv/bin"))
      File.mkdir_p!(bin)

      if win? do
        File.write!(
          Path.join(bin, "pytest.cmd"),
          "@echo off\r\nif exist node_modules\\pkg-a\\index.js (echo deps-ok\r\nexit /b 0)\r\n" <>
            "echo no pkg-a\r\nexit /b 1\r\n"
        )
      else
        exe = Path.join(bin, "pytest")

        File.write!(
          exe,
          "#!/bin/sh\nif [ -f node_modules/pkg-a/index.js ]; then echo deps-ok; exit 0; fi\n" <>
            "echo no pkg-a\nexit 1\n"
        )

        File.chmod!(exe, 0o755)
      end

      roadmap =
        update_in(roadmap(["P1", "P2"]), ["phases", Access.at(0), "milestone", "command"], fn _ ->
          "pytest deps"
        end)

      File.write!(Path.join(dir, "roadmap.json"), Jason.encode!(roadmap))
      approved = approve!(project)
      {:ok, _} = Phases.plan_phase(approved, "P1", needle: script([plan_answer("P1")]))

      wt = Path.join(System.tmp_dir!(), "phases-wt-#{System.unique_integer([:positive])}")
      on_exit(fn -> File.rm_rf(wt) end)
      %{approved: approved, phase: finish!(approved, "P1"), wt: wt}
    end

    # Like `npm ci`: builds `node_modules` where it is called, and counts its calls.
    defp npm_double do
      {:ok, log} = Agent.start_link(fn -> [] end)

      runner = fn dir, program, args ->
        Agent.update(log, &(&1 ++ [{dir, program, args}]))
        file = Path.join(dir, "node_modules/pkg-a/index.js")
        File.mkdir_p!(Path.dirname(file))
        File.write!(file, "module.exports = 1\n")
        {:ok, %{code: 0, stdout: ""}}
      end

      {runner, fn -> Agent.get(log, & &1) end}
    end

    test "1. the milestone sees the dependencies, installed once", ctx do
      {runner, runs} = npm_double()

      assert {:ok, :planned, _} =
               Phases.close_phase(ctx.approved, ctx.phase,
                 needle: script([plan_answer("P2")]),
                 isolation: :worktree,
                 worktree_base: ctx.wt,
                 setup_runner: runner
               )

      assert length(runs.()) == 1
      assert File.exists?(Path.join(ctx.approved.path, "node_modules/pkg-a/index.js"))
    end
  end

  describe "the end of the roadmap" do
    test "the last phase closed plans nothing and marks the project ready", %{project: project} do
      approved = approve!(project)
      {:ok, _} = Phases.plan_phase(approved, "P1", needle: script([plan_answer("P1")]))
      p1 = finish!(approved, "P1")
      needle = script([plan_answer("P2")])
      {:ok, :planned, _} = Phases.close_phase(approved, p1, needle: needle, milestone: &passed/2)
      p2 = finish!(approved, "P2")
      listen([:factory, :roadmap, :delivery_ready])

      idle = script([])

      assert {:ok, :delivery_ready} =
               Phases.close_phase(approved, p2,
                 needle: idle,
                 milestone: &passed/2,
                 delivery: &delivered/1
               )

      assert Fake.seen(idle) == []
      assert Repo.get!(Project, project.id).conception_state == "delivery_ready"
      assert Phases.state(project)["delivery"] == "ready"
      assert_received {:event, [:factory, :roadmap, :delivery_ready], _}
    end
  end

  describe "FAB-407.6 · the last milestone checks the delivery package" do
    setup %{project: project} do
      approved = approve!(project)
      p1_needle = script([plan_answer("P1")])
      {:ok, _} = Phases.plan_phase(approved, "P1", needle: p1_needle)
      p1 = finish!(approved, "P1")
      p2_needle = script([plan_answer("P2")])

      {:ok, :planned, _} =
        Phases.close_phase(approved, p1, needle: p2_needle, milestone: &passed/2)

      %{
        project: approved,
        p1_request: hd(Fake.seen(p1_needle)),
        p2_request: hd(Fake.seen(p2_needle)),
        p2: finish!(approved, "P2")
      }
    end

    defp missing_stripe(root) do
      send(self(), {:delivery_checked, root})
      {:failed, [%{item: :env_example, detail: ".env.example does not declare STRIPE_KEY"}]}
    end

    defp checked(root) do
      send(self(), {:delivery_checked, root})
      :ok
    end

    defp delivery_fixes(project) do
      Repo.all(
        from(t in Task,
          where: t.project_id == ^project.id and t.title == "P2 fix: delivery package",
          preload: [:areas, :criteria]
        )
      )
    end

    test "a variable the code reads and .env.example lacks fails the last milestone",
         %{project: project, p2: p2} do
      listen([:factory, :roadmap, :delivery_ready])

      assert {:ok, :milestone_failed} =
               Phases.close_phase(project, p2, milestone: &passed/2, delivery: &missing_stripe/1)

      assert_received {:delivery_checked, root}
      assert root == project.path
      assert Repo.get!(Project, project.id).conception_state == "approved"
      refute_received {:event, [:factory, :roadmap, :delivery_ready], _}

      state = Phases.state(project)
      refute state["delivery"] == "ready"
      refute state["phases"]["P2"]["status"] == "done"
      assert state["phases"]["P2"]["milestone_failures"] == 1
      failure = state["phases"]["P2"]["last_milestone_failure"]
      assert failure["gate"] == "delivery"
      assert failure["output_tail"] =~ "STRIPE_KEY"
    end

    test "the package's corrective task inspects each problem and owns the package files",
         %{project: project, p2: p2} do
      two = fn _root ->
        {:failed,
         [
           %{item: :env_example, detail: ".env.example does not declare STRIPE_KEY"},
           %{item: :ci, detail: "no CI"}
         ]}
      end

      {:ok, :milestone_failed} =
        Phases.close_phase(project, p2, milestone: &passed/2, delivery: two)

      assert [fix] = delivery_fixes(project)
      assert fix.status == :ready
      assert fix.priority == :high
      assert length(fix.criteria) == 2
      assert Enum.all?(fix.criteria, &(&1.level == :inspected and is_nil(&1.command)))
      assert Enum.any?(fix.criteria, &(&1.text =~ "STRIPE_KEY"))
      paths = Enum.map(fix.areas, & &1.path)
      assert ".env.example" in paths
      assert "DEPLOY.md" in paths
      assert ".github/workflows/ci.yml" in paths
      assert "lib/p2_1.ex" in paths
      assert fix.context =~ "STRIPE_KEY"

      phase = Repo.get_by!(Phase, project_id: project.id, version: "P2")

      assert Repo.exists?(
               from(m in Factory.Projects.Milestone,
                 where: m.phase_id == ^phase.id and m.task_code == ^fix.code
               )
             )
    end

    test "with the package complete the project is ready for delivery",
         %{project: project, p2: p2} do
      listen([:factory, :roadmap, :delivery_ready])

      assert {:ok, :delivery_ready} =
               Phases.close_phase(project, p2, milestone: &passed/2, delivery: &checked/1)

      assert_received {:delivery_checked, _root}
      assert Repo.get!(Project, project.id).conception_state == "delivery_ready"
      assert_received {:event, [:factory, :roadmap, :delivery_ready], _}
    end

    test "the package is not checked when the milestone itself fails",
         %{project: project, p2: p2} do
      assert {:ok, :milestone_failed} =
               Phases.close_phase(project, p2, milestone: &failed/2, delivery: &checked/1)

      refute_received {:delivery_checked, _root}
    end

    test "the planner of the last phase is asked for the package, the one of P1 is not",
         %{p1_request: p1_request, p2_request: p2_request} do
      seen = &inspect(&1.messages, limit: :infinity, printable_limit: :infinity)
      assert seen.(p2_request) =~ "delivery package"
      refute seen.(p1_request) =~ "delivery package"
    end
  end

  describe "FAB-407.6 · the package is checked only at the end of a software roadmap" do
    test "closing P1 (not the last) does not check it and plans P2", %{project: project} do
      approved = approve!(project)
      {:ok, _} = Phases.plan_phase(approved, "P1", needle: script([plan_answer("P1")]))
      p1 = finish!(approved, "P1")
      flunk_package = fn _root -> flunk("the package is checked only by the last phase") end

      assert {:ok, :planned, %{phase: "P2"}} =
               Phases.close_phase(approved, p1,
                 needle: script([plan_answer("P2")]),
                 milestone: &passed/2,
                 delivery: flunk_package
               )
    end

    test "a project of a generic domain is ready without the check", %{project: project} do
      {:ok, project} = project |> Project.changeset(%{domain: "presentation"}) |> Repo.update()
      approved = approve!(project)
      {:ok, _} = Phases.plan_phase(approved, "P1", needle: script([plan_answer("P1")]))
      p1 = finish!(approved, "P1")

      {:ok, :planned, _} =
        Phases.close_phase(approved, p1,
          needle: script([plan_answer("P2")]),
          milestone: &passed/2
        )

      p2 = finish!(approved, "P2")
      flunk_package = fn _root -> flunk("a generic track has no delivery package") end

      assert {:ok, :delivery_ready} =
               Phases.close_phase(approved, p2, milestone: &passed/2, delivery: flunk_package)
    end
  end

  describe "FAB-407.6 · the conception doctrine describes the package" do
    test "concept.md asks for the package in the last phase" do
      concept = File.read!(Application.app_dir(:factory, "priv/doctrine/conception/concept.md"))
      assert concept =~ "DEPLOY.md"
      assert concept =~ ".env.example"
      assert concept =~ "CHECKLIST.md"
    end
  end

  describe "the living roadmap" do
    setup %{project: project, dir: dir} do
      File.write!(Path.join(dir, "roadmap.json"), Jason.encode!(roadmap(["P1", "P2", "P3"])))
      approved = approve!(project)
      {:ok, _} = Phases.plan_phase(approved, "P1", needle: script([plan_answer("P1")]))
      %{project: approved, phase: finish!(approved, "P1")}
    end

    test "2 failed milestones reassess ONLY the phases not yet planned", %{
      project: project,
      phase: phase,
      dir: dir
    } do
      rewritten = Map.put(entry("P2", ["P1"]), "objective", "new objective")
      needle = script([critic([rewritten, entry("P3", ["P2"])], false)])

      assert {:ok, :milestone_failed} =
               Phases.close_phase(project, phase, needle: needle, milestone: &failed/2)

      assert Fake.seen(needle) == []

      assert {:ok, :milestone_failed} =
               Phases.close_phase(project, phase, needle: needle, milestone: &failed/2)

      assert :ok = run_reassess!(project, needle)
      assert [%{model: "opus-5"}] = Fake.seen(needle)
      {:ok, road} = Phases.roadmap(project)
      assert Enum.map(road["phases"], & &1["id"]) == ["P1", "P2", "P3"]
      assert Enum.find(road["phases"], &(&1["id"] == "P1")) == entry("P1", [])
      assert Enum.find(road["phases"], &(&1["id"] == "P2"))["objective"] == "new objective"
      assert Enum.any?(File.ls!(dir), &String.starts_with?(&1, "roadmap-reassess-raw-"))
      refute Phases.state(project)["scope_review"]
    end

    test "a changed scope calls the human and blocks the next phase", %{
      project: project,
      phase: phase
    } do
      needle =
        script([critic([entry("P2", ["P1"]), entry("P3", ["P2"])], true), plan_answer("P2")])

      listen([:factory, :roadmap, :scope_review])

      assert {:ok, %{scope_changed: true}} =
               Phases.reassess(project, "P1", "test", needle: needle)

      assert Phases.state(project)["scope_review"] == "pending"
      assert_received {:event, [:factory, :roadmap, :scope_review], _}

      assert {:error, :scope_review_pending} =
               Phases.close_phase(project, phase, needle: needle, milestone: &passed/2)

      :ok = Phases.confirm_scope(project)

      assert {:ok, :planned, _} =
               Phases.close_phase(project, phase, needle: needle, milestone: &passed/2)
    end

    test "a critic that rewrites a frozen phase is refused, nothing written", %{
      project: project,
      dir: dir
    } do
      before = File.read!(Path.join(dir, "roadmap.json"))
      other = Map.put(entry("P1", []), "objective", "changed")
      needle = script([critic([other, entry("P3", ["P1"])], false)])
      assert {:error, _reason} = Phases.reassess(project, "P1", "test", needle: needle)
      assert File.read!(Path.join(dir, "roadmap.json")) == before
    end

    test "2 replanned tasks of a phase enqueue the reassessment once", %{project: project} do
      ids = project |> tasks_of("P1 ") |> Enum.take(2) |> Enum.map(& &1.id)
      from(t in Task, where: t.id in ^ids) |> Repo.update_all(set: [status: :cancelled])

      assert {:ok, 1} = Phases.maybe_enqueue_reassess(project.id)
      assert {:ok, 0} = Phases.maybe_enqueue_reassess(project.id)
      assert_enqueued(worker: Worker, args: %{project_id: project.id, reassess: "P1"})
    end
  end

  describe "FAB-407.5 · a phase plan must declare its roadmap phase (F1)" do
    setup %{project: project}, do: %{project: approve!(project)}

    defp seen_text(needle, index) do
      request = needle |> Fake.seen() |> Enum.at(index)
      inspect(request.messages, limit: :infinity, printable_limit: :infinity)
    end

    test "a plan with no phases goes back to the planner and the second answer is written", ctx do
      needle = script([plan_answer("P1", %{}, :omit), plan_answer("P1")])

      assert {:ok, %{phase: "P1"}} = Phases.plan_phase(ctx.project, "P1", needle: needle)
      assert length(Fake.seen(needle)) == 2
      assert seen_text(needle, 1) =~ "exactly ONE"
      assert seen_text(needle, 1) =~ "P1"
      assert Repo.get_by(Phase, project_id: ctx.project.id, version: "P1")
    end

    test "a plan that keeps the wrong version is refused and writes nothing", ctx do
      wrong = [
        %{"version" => "v1", "title" => "t", "milestones" => [%{"title" => "m", "task" => 1}]}
      ]

      needle = script([plan_answer("P1", %{}, wrong), plan_answer("P1", %{}, wrong)])

      assert {:error, {:phase_not_declared, "P1"}} =
               Phases.plan_phase(ctx.project, "P1", needle: needle)

      assert tasks_of(ctx.project, "P1 ") == []
      assert Phases.state(ctx.project)["phases"] == %{}
    end

    test "a declared phase with no milestone is refused", ctx do
      empty = [%{"version" => "P1", "title" => "t", "milestones" => []}]
      needle = script([plan_answer("P1", %{}, empty), plan_answer("P1", %{}, empty)])

      assert {:error, {:phase_not_declared, "P1"}} =
               Phases.plan_phase(ctx.project, "P1", needle: needle)
    end

    test "the refusal is not rerun cold by the job", ctx do
      assert Factory.Planner.refusal?({:phase_not_declared, "P1"})
      assert ctx.project.id != nil
    end
  end

  describe "FAB-407.5 · the stack is decided by the user's request, once (F2)" do
    setup %{project: project, dir: dir} do
      File.write!(Path.join(dir, "request.md"), "A habit tracker website")
      management = Path.join(project.path, "_management")
      File.mkdir_p!(management)
      File.write!(Path.join(management, "MAP.md"), "The scripts run on Node 20.")
      %{project: approve!(project)}
    end

    test "a technology named only in the map does not fix the stack", %{project: project} do
      needle = script([plan_answer("P1", %{}, nil, "web")])
      assert {:ok, _} = Phases.plan_phase(project, "P1", needle: needle)

      # FAB-407.16: the phase planner gets the map the generator writes (`MAP.md`).
      [%{messages: [%{content: message}]} | _] = Fake.seen(needle)
      assert message =~ "<map>\nThe scripts run on Node 20.\n</map>"

      reloaded = Repo.get!(Project, project.id)
      refute reloaded.stack_fixed
      assert "fastify" in reloaded.stack
    end

    test "a technology named in the user's request still fixes it", %{project: project, dir: dir} do
      File.write!(Path.join(dir, "request.md"), "A habit tracker in Python")
      needle = script([plan_answer("P1", %{}, nil, "data")])
      assert {:ok, _} = Phases.plan_phase(project, "P1", needle: needle)

      assert Repo.get!(Project, project.id).stack_fixed
    end

    test "a later phase does not rewrite a stack already defined", %{project: project} do
      {:ok, _} =
        Phases.plan_phase(project, "P1", needle: script([plan_answer("P1", %{}, nil, "web")]))

      stack = Repo.get!(Project, project.id).stack
      assert stack != []
      phase = finish!(project, "P1")

      needle = script([plan_answer("P2", %{}, nil, "api")])

      assert {:ok, :planned, _} =
               Phases.close_phase(project, phase, needle: needle, milestone: &passed/2)

      reloaded = Repo.get!(Project, project.id)
      assert reloaded.stack == stack
      assert reloaded.type == "web"
    end
  end

  describe "FAB-407.5 · confirm_scope resumes the roadmap (F9)" do
    setup %{project: project, dir: dir} do
      File.write!(Path.join(dir, "roadmap.json"), Jason.encode!(roadmap(["P1", "P2", "P3"])))
      approved = approve!(project)
      {:ok, _} = Phases.plan_phase(approved, "P1", needle: script([plan_answer("P1")]))
      %{project: approved, phase: finish!(approved, "P1")}
    end

    test "after the human confirms, the next eligible phase is queued even if its job was cancelled",
         %{project: project, phase: phase} do
      needle = script([critic([entry("P2", ["P1"]), entry("P3", ["P2"])], true)])

      assert {:ok, %{scope_changed: true}} =
               Phases.reassess(project, "P1", "test", needle: needle)

      assert {:error, :scope_review_pending} =
               Phases.close_phase(project, phase, milestone: &passed/2)

      {:ok, job} = Oban.insert(Worker.plan_job(project.id, "P2"))

      assert {:cancel, :scope_review_pending} =
               perform_job(Worker, %{"project_id" => project.id, "plan" => "P2"})

      Repo.update_all(from(j in Oban.Job, where: j.id == ^job.id), set: [state: "cancelled"])

      assert :ok = Phases.confirm_scope(project)
      assert_enqueued(worker: Worker, args: %{project_id: project.id, plan: "P2"})
      refute_enqueued(worker: Worker, args: %{project_id: project.id, plan: "P3"})
    end
  end

  describe "FAB-407.5 · closing a phase queues every phase it frees (F10)" do
    setup %{project: project, dir: dir} do
      parallel = %{"phases" => [entry("P1", []), entry("P2", ["P1"]), entry("P3", ["P1"])]}
      File.write!(Path.join(dir, "roadmap.json"), Jason.encode!(parallel))
      approved = approve!(project)
      {:ok, _} = Phases.plan_phase(approved, "P1", needle: script([plan_answer("P1")]))
      %{project: approved, phase: finish!(approved, "P1")}
    end

    test "two phases that depend only on the closed one are both released",
         %{project: project, phase: phase} do
      needle = script([plan_answer("P2")])

      assert {:ok, :planned, %{phase: "P2"}} =
               Phases.close_phase(project, phase, needle: needle, milestone: &passed/2)

      assert_enqueued(worker: Worker, args: %{project_id: project.id, plan: "P3"})
      refute_enqueued(worker: Worker, args: %{project_id: project.id, plan: "P2"})
    end
  end

  describe "FAB-407.5 · a failed milestone does not freeze the phase (Q12b-a)" do
    setup %{project: project} do
      approved = approve!(project)
      {:ok, _} = Phases.plan_phase(approved, "P1", needle: script([plan_answer("P1")]))
      %{project: approved, phase: finish!(approved, "P1")}
    end

    defp boom(_project, _entry) do
      {:failed,
       %{
         command: "mix test test/x_test.exs",
         output: "line one\nBOOM-TAIL",
         exit_status: 1,
         refusal: nil
       }}
    end

    defp fixes(project) do
      Repo.all(
        from(t in Task,
          where: t.project_id == ^project.id and like(t.title, "P1 fix%"),
          preload: [:areas, :criteria]
        )
      )
    end

    test "failure, corrective task, refresh of the phase, approval, next phase",
         %{project: project, phase: phase} do
      first = hd(tasks_of(project, "P1 "))
      assert {:ok, 1} = Phases.maybe_enqueue(first)

      assert {:ok, :milestone_failed} = Phases.close_phase(project, phase, milestone: &boom/2)

      assert [fix] = fixes(project)
      assert fix.status == :ready
      assert fix.context =~ "BOOM-TAIL"
      assert fix.context =~ "mix test test/x_test.exs"
      assert fix.areas != []
      assert [%{command: "mix test test/x_test.exs", needs_app: false}] = fix.criteria
      assert Audit.closed_phases(fix) == []

      {1, _} = Repo.update_all(from(t in Task, where: t.id == ^fix.id), set: [status: :done])
      done = Repo.get!(Task, fix.id)
      assert {:ok, 1} = Phases.maybe_enqueue(done)
      assert_enqueued(worker: Worker, args: %{phase_id: phase.id, attempt: 1})

      needle = script([plan_answer("P2")])

      assert {:ok, :planned, %{phase: "P2"}} =
               Phases.close_phase(project, phase, needle: needle, milestone: &passed/2)
    end

    test "a second failure reassesses and does not create a second corrective",
         %{project: project, phase: phase} do
      needle = script([critic([entry("P2", ["P1"])], false)])

      assert {:ok, :milestone_failed} = Phases.close_phase(project, phase, milestone: &boom/2)

      assert {:ok, :milestone_failed} =
               Phases.close_phase(project, phase, needle: needle, milestone: &boom/2)

      assert :ok = run_reassess!(project, needle)
      assert [_only] = fixes(project)
      assert [%{model: "opus-5"}] = Fake.seen(needle)
    end

    test "a discarded job can be enqueued again; a completed one still blocks",
         %{project: project} do
      for build <- [
            fn -> Worker.plan_job(project.id, "P2") end,
            fn -> Worker.reassess_job(project.id, "P1") end
          ] do
        {:ok, job} = Oban.insert(build.())
        Repo.update_all(from(j in Oban.Job, where: j.id == ^job.id), set: [state: "discarded"])

        {:ok, again} = Oban.insert(build.())
        refute again.conflict?

        Repo.update_all(from(j in Oban.Job, where: j.id == ^again.id), set: [state: "completed"])
        {:ok, third} = Oban.insert(build.())
        assert third.conflict?
      end
    end
  end

  describe "FAB-407.5 · an inconclusive milestone is not a failed one (gates 9)" do
    setup %{project: project} do
      approved = approve!(project)
      {:ok, _} = Phases.plan_phase(approved, "P1", needle: script([plan_answer("P1")]))
      %{project: approved, phase: finish!(approved, "P1")}
    end

    test "it counts no failure, makes no corrective and asks to try again",
         %{project: project, phase: phase} do
      inconclusive = fn _project, _entry ->
        {:inconclusive,
         %{command: "mix test", output: "timed out", exit_status: nil, refusal: nil}}
      end

      for _ <- 1..3 do
        assert {:ok, :milestone_inconclusive} =
                 Phases.close_phase(project, phase, milestone: inconclusive)
      end

      entry = Phases.state(project)["phases"]["P1"]
      assert entry["milestone_failures"] == 0
      assert entry["last_milestone_inconclusive"]["output_tail"] =~ "timed out"
      assert Repo.all(from(t in Task, where: like(t.title, "P1 fix%"))) == []
    end

    test "the job snoozes it, and gives up after a few tries", %{project: project, phase: phase} do
      File.write!(
        Path.join(Conception.directory(project), "roadmap.json"),
        Jason.encode!(
          update_in(
            roadmap(["P1", "P2"]),
            ["phases", Access.at(0), "milestone", "command"],
            fn _ ->
              "curl http://example"
            end
          )
        )
      )

      args = %{"project_id" => project.id, "phase_id" => phase.id}
      assert {:snooze, seconds} = perform_job(Worker, args, attempt: 1, meta: %{"snoozed" => 0})
      assert seconds > 0

      # Oban's snooze gives the attempt back (`inc: [attempt: -1]`) and counts in
      # `meta["snoozed"]`: a job that snoozed five times still runs as attempt 1, and this sixth
      # undecided run is the one that gives up (FAB-407.15).
      assert {:cancel, :milestone_inconclusive} =
               perform_job(Worker, args, attempt: 1, meta: %{"snoozed" => 5})
    end

    test "a milestone that outlives its stage timeout is inconclusive, not failed",
         %{project: project, phase: phase} do
      win? = match?({:win32, _}, :os.type())
      bin = Path.join(project.path, if(win?, do: ".venv/Scripts", else: ".venv/bin"))
      File.mkdir_p!(bin)

      if win? do
        File.write!(
          Path.join(bin, "pytest.cmd"),
          "@echo off\r\nping -n 6 127.0.0.1 >nul\r\nexit /b 0\r\n"
        )
      else
        exe = Path.join(bin, "pytest")
        File.write!(exe, "#!/bin/sh\nsleep 5\nexit 0\n")
        File.chmod!(exe, 0o755)
      end

      File.write!(
        Path.join(Conception.directory(project), "roadmap.json"),
        Jason.encode!(
          update_in(
            roadmap(["P1", "P2"]),
            ["phases", Access.at(0), "milestone", "command"],
            fn _ ->
              "pytest slow"
            end
          )
        )
      )

      File.mkdir_p!(Path.join(project.path, "_management"))

      File.write!(
        Path.join(project.path, "_management/ci.json"),
        Jason.encode!(%{
          "stages" => [%{"name" => "slow", "command" => "pytest slow", "timeout_ms" => 300}]
        })
      )

      assert {:ok, :milestone_inconclusive} = Phases.close_phase(project, phase)
      assert Phases.state(project)["phases"]["P1"]["milestone_failures"] == 0
    end
  end

  describe "a refused plan is not rerun cold (FAB-407.12)" do
    defmodule CyclePlanProvider do
      @moduledoc false
      def chat(_request, _opts) do
        tasks =
          for id <- 1..8 do
            %{
              "id" => id,
              "title" => "task #{id}",
              "goal" => "part #{id}",
              "context" => "c",
              "areas" => ["lib/x_#{id}.ex", "test/x_#{id}_test.exs"],
              "criteria" => [%{"text" => "ok", "command" => "mix test test/x_#{id}_test.exs"}],
              "dependencies" => if(id == 1, do: [2], else: if(id == 2, do: [1], else: []))
            }
          end

        text = "```json
#{Jason.encode!(%{"tasks" => tasks})}
```"
        {:ok, Fake.response(blocks: [%{type: :text, text: text}])}
      end
    end

    defmodule DownProvider do
      @moduledoc false
      def chat(_request, _opts), do: {:error, :overloaded}
    end

    # The quota wall, as ClaudeCLI and MessagesAPI report it: it reopens in one hour.
    defmodule QuotaProvider do
      @moduledoc false
      def chat(_request, _opts),
        do: {:error, {:quota, DateTime.add(DateTime.utc_now(), 3600, :second)}}
    end

    # A quota wall with no readable reopening time.
    defmodule BlindQuotaProvider do
      @moduledoc false
      def chat(_request, _opts), do: {:error, {:quota, nil}}
    end

    # A valid plan, taken from the app env (the configured provider takes no parameter).
    defmodule AnswerProvider do
      @moduledoc false
      def chat(_request, _opts),
        do: {:ok, Application.fetch_env!(:factory, :phases_test_answer)}
    end

    defp with_provider(module) do
      original = Application.fetch_env(:factory, :provider)
      Application.put_env(:factory, :provider, module)

      on_exit(fn ->
        case original do
          {:ok, value} -> Application.put_env(:factory, :provider, value)
          :error -> Application.delete_env(:factory, :provider)
        end
      end)
    end

    test "a plan the validation refuses cancels the job", %{project: project} do
      approved = approve!(project)
      with_provider(CyclePlanProvider)

      assert {:cancel, {:dependency_cycle, [1, 2, 1]}} =
               perform_job(Worker, %{project_id: approved.id, plan: "P1"})
    end

    test "a provider failure stays a retryable error", %{project: project} do
      approved = approve!(project)
      with_provider(DownProvider)

      assert {:error, {:provider, :overloaded}} =
               perform_job(Worker, %{project_id: approved.id, plan: "P1"})
    end

    defp rearm_quota_on_exit do
      on_exit(fn -> if Factory.Quota.hit?(), do: :ok = Factory.Quota.rearm() end)
    end

    test "a quota hit while planning waits for the quota instead of dropping the plan",
         %{project: project} do
      approved = approve!(project)
      with_provider(QuotaProvider)
      rearm_quota_on_exit()
      refute Factory.Quota.hit?()

      assert {:snooze, seconds} = perform_job(Worker, %{project_id: approved.id, plan: "P1"})
      assert seconds in 3600..(3600 + div(Factory.Quota.margin(), 1000))
      assert Factory.Quota.hit?()
    end

    test "a quota hit with no readable time waits the floor", %{project: project} do
      approved = approve!(project)
      with_provider(BlindQuotaProvider)
      rearm_quota_on_exit()

      assert {:snooze, 60} = perform_job(Worker, %{project_id: approved.id, plan: "P1"})
    end

    test "a quota hit past the snooze ceiling stays an error", %{project: project} do
      approved = approve!(project)
      with_provider(QuotaProvider)
      rearm_quota_on_exit()

      assert {:error, {:provider, {:quota, _at}}} =
               perform_job(Worker, %{project_id: approved.id, plan: "P1"},
                 meta: %{"snoozed" => 11}
               )
    end

    test "a valid plan the database refuses cancels the job", %{project: project} do
      approved = approve!(project)
      # the phase row already exists: the plan passes validation and its write breaks the
      # unique constraint of `{project_id, version}`, a changeset error a cold rerun repeats
      Repo.insert!(%Phase{project_id: approved.id, version: "P1", title: "taken", position: 1})
      Application.put_env(:factory, :phases_test_answer, plan_answer("P1"))
      on_exit(fn -> Application.delete_env(:factory, :phases_test_answer) end)
      with_provider(AnswerProvider)

      assert {:cancel, {:write_failed, _step, %Ecto.Changeset{}}} =
               perform_job(Worker, %{project_id: approved.id, plan: "P1"})
    end
  end

  describe "FAB-407.15 · the closing reconciler covers the current attempt" do
    setup %{project: project} do
      approved = approve!(project)
      {:ok, _} = Phases.plan_phase(approved, "P1", needle: script([plan_answer("P1")]))
      %{project: approved, phase: finish!(approved, "P1")}
    end

    defp closing_jobs(phase, attempt) do
      Repo.all(
        from(j in Oban.Job,
          where:
            j.worker == ^inspect(Worker) and
              fragment("?->>'phase_id' = ?", j.args, ^to_string(phase.id)) and
              fragment("?->>'attempt' = ?", j.args, ^to_string(attempt))
        )
      )
    end

    defp closing!(phase, attempt, state) do
      job = Oban.insert!(Worker.close_job(phase, attempt))
      Repo.update_all(from(j in Oban.Job, where: j.id == ^job.id), set: [state: state])
      job
    end

    defp kill_open(phase, attempt) do
      for %{state: state} = job <- closing_jobs(phase, attempt), state != "discarded" do
        Repo.update_all(from(j in Oban.Job, where: j.id == ^job.id), set: [state: "discarded"])
      end
    end

    test "after a failed milestone the next attempt is enqueued once", %{
      project: project,
      phase: phase
    } do
      closing!(phase, 0, "completed")
      assert {:ok, :milestone_failed} = Phases.close_phase(project, phase, milestone: &failed/2)
      assert Phases.state(project)["phases"]["P1"]["milestone_failures"] == 1

      from(t in Task, where: t.project_id == ^project.id)
      |> Repo.update_all(set: [status: :done])

      assert closing_jobs(phase, 1) == []
      assert {:ok, 1} = Phases.reconcile_closing(project.id)
      assert [_one] = closing_jobs(phase, 1)
      assert {:ok, 0} = Phases.reconcile_closing(project.id)
      assert [_one] = closing_jobs(phase, 1)
    end

    test "a closing that died is reopened, at most twice", %{project: project, phase: phase} do
      wall = {:error, {:quota, DateTime.add(DateTime.utc_now(), 3600, :second)}}

      assert {:error, _quota} =
               Phases.close_phase(project, phase, needle: script([wall]), milestone: &passed/2)

      assert Phases.state(project)["phases"]["P1"]["status"] == "done"
      refute Map.has_key?(Phases.state(project)["phases"], "P2")

      closing!(phase, 0, "discarded")
      assert {:ok, 1} = Phases.reconcile_closing(project.id)
      assert {:ok, 0} = Phases.reconcile_closing(project.id)

      kill_open(phase, 0)
      assert {:ok, 1} = Phases.reconcile_closing(project.id)

      kill_open(phase, 0)
      assert length(closing_jobs(phase, 0)) == 3
      assert {:ok, 0} = Phases.reconcile_closing(project.id)
    end

    test "a cancelled closing stays closed", %{project: project, phase: phase} do
      closing!(phase, 0, "cancelled")
      assert {:ok, 0} = Phases.reconcile_closing(project.id)
      assert [_only] = closing_jobs(phase, 0)
    end
  end

  describe "FAB-407.15 · a failed milestone counts only after its corrective exists (R-Z27)" do
    setup %{project: project} do
      approved = approve!(project)
      {:ok, _} = Phases.plan_phase(approved, "P1", needle: script([plan_answer("P1")]))
      %{project: approved, phase: finish!(approved, "P1")}
    end

    # Reports, synchronously from the process that writes it, the phase's failure count at the
    # instant a `milestones` row is inserted.
    defp watch_milestone_insert(project) do
      id = "phases-test-#{System.unique_integer([:positive])}"
      pid = self()

      handler = fn _n, _m, meta, _c ->
        if meta.source == "milestones" and String.starts_with?(meta.query, "INSERT") do
          send(
            pid,
            {:failures_at_insert, Phases.state(project)["phases"]["P1"]["milestone_failures"]}
          )
        end
      end

      :telemetry.attach(id, [:factory, :repo, :query], handler, nil)
      on_exit(fn -> :telemetry.detach(id) end)
    end

    test "a. the corrective is written before the failure counts", %{
      project: project,
      phase: phase
    } do
      closing!(phase, 0, "completed")
      watch_milestone_insert(project)
      assert {:ok, :milestone_failed} = Phases.close_phase(project, phase, milestone: &boom/2)

      assert_received {:failures_at_insert, failures}
      assert (failures || 0) == 0
      assert [%{status: :ready}] = fixes(project)
      assert Phases.state(project)["phases"]["P1"]["milestone_failures"] == 1
      assert {:ok, 0} = Phases.reconcile_closing(project.id)
    end

    test "b. the whole sequence: corrective, its done, second failure at the limit", %{
      project: project,
      phase: phase
    } do
      closing!(phase, 0, "completed")
      assert {:ok, :milestone_failed} = Phases.close_phase(project, phase, milestone: &boom/2)
      assert [fix] = fixes(project)

      {:ok, fix} = fix |> Ecto.Changeset.change(status: :done) |> Repo.update()
      assert {:ok, 1} = Phases.maybe_enqueue(fix)
      assert [_one] = closing_jobs(phase, 1)

      assert {:ok, :milestone_failed} = Phases.close_phase(project, phase, milestone: &boom/2)
      assert Phases.state(project)["phases"]["P1"]["milestone_failures"] == 2
      assert [_only] = fixes(project)
      assert_enqueued(worker: Worker, args: %{project_id: project.id, reassess: "P1"})

      assert {:ok, 0} = Phases.reconcile_closing(project.id)
      assert closing_jobs(phase, 2) == []
    end
  end

  describe "FAB-407.15 · a phase at the milestone failure limit waits for the human" do
    setup %{project: project} do
      approved = approve!(project)
      {:ok, _} = Phases.plan_phase(approved, "P1", needle: script([plan_answer("P1")]))
      %{project: approved, phase: finish!(approved, "P1")}
    end

    # Two failed milestones: the second one enqueues the reassessment (the critic answers once).
    defp two_failures!(project, phase) do
      closing!(phase, 0, "completed")
      assert {:ok, :milestone_failed} = Phases.close_phase(project, phase, milestone: &boom/2)
      closing!(phase, 1, "completed")
      needle = script([critic([entry("P2", ["P1"])], false)])

      assert {:ok, :milestone_failed} =
               Phases.close_phase(project, phase, needle: needle, milestone: &boom/2)

      assert :ok = run_reassess!(project, needle)

      from(t in Task, where: t.project_id == ^project.id)
      |> Repo.update_all(set: [status: :done])

      assert Phases.state(project)["phases"]["P1"]["reassessed"] == true
    end

    defp planning_runs(project),
      do: Repo.all(from(r in PlanningRun, where: r.project_id == ^project.id))

    test "1. the reconciler does not close it again", %{project: project, phase: phase} do
      two_failures!(project, phase)
      assert {:ok, 0} = Phases.reconcile_closing(project.id)
      assert closing_jobs(phase, 2) == []
    end

    test "2. a task of the phase reaching done runs the milestone again", %{
      project: project,
      phase: phase
    } do
      two_failures!(project, phase)
      assert {:ok, 1} = Phases.maybe_enqueue(hd(tasks_of(project, "P1 task 1")))
      assert [_one] = closing_jobs(phase, 2)
    end

    test "3. a third failure pays no second reassessment and makes no corrective", %{
      project: project,
      phase: phase
    } do
      two_failures!(project, phase)
      needle = script([])

      assert {:ok, :milestone_failed} =
               Phases.close_phase(project, phase, needle: needle, milestone: &boom/2)

      assert Fake.seen(needle) == []
      assert Phases.state(project)["phases"]["P1"]["milestone_failures"] == 3
      assert [_only] = fixes(project)
    end

    test "3b. the 2nd failure with a quota wall: the reassessment waits in the queue (FAB-407.15)",
         %{project: project, phase: phase} do
      wall = {:error, {:quota, DateTime.add(DateTime.utc_now(), 3600, :second)}}
      needle = script([wall, wall])
      assert {:ok, :milestone_failed} = Phases.close_phase(project, phase, milestone: &boom/2)

      assert {:ok, :milestone_failed} =
               Phases.close_phase(project, phase, needle: needle, milestone: &boom/2)

      assert_enqueued(worker: Worker, args: %{project_id: project.id, reassess: "P1"})
      refute Phases.state(project)["phases"]["P1"]["reassessed"]

      rearm_quota_on_exit()
      assert {:snooze, _seconds} = run_reassess!(project, needle)
      refute Phases.state(project)["phases"]["P1"]["reassessed"]
    end

    test "3c. the queued reassessment with a good critic marks the phase, once (FAB-407.15)",
         %{project: project, phase: phase} do
      assert {:ok, :milestone_failed} = Phases.close_phase(project, phase, milestone: &boom/2)
      assert {:ok, :milestone_failed} = Phases.close_phase(project, phase, milestone: &boom/2)
      # a third failure before the job ran enqueues no second one
      assert {:ok, :milestone_failed} = Phases.close_phase(project, phase, milestone: &boom/2)
      assert [_one] = all_enqueued(worker: Worker, args: %{reassess: "P1"})

      needle = script([critic([entry("P2", ["P1"])], false)])
      assert :ok = run_reassess!(project, needle)
      assert [_once] = Fake.seen(needle)
      assert Phases.state(project)["phases"]["P1"]["reassessed"] == true
    end

    test "4. stop_detail names the phase waiting for the human; a dead job comes first", %{
      project: project,
      phase: phase
    } do
      two_failures!(project, phase)
      line = Phases.stop_detail(project.id)
      assert line =~ "P1"
      assert line =~ "2 failed milestones"
      assert String.length(line) <= 200

      closing!(phase, 2, "discarded")

      assert Phases.stop_detail(project.id) =~
               "close (phase #{phase.id}, attempt 2) job discarded"
    end

    test "5. the critic's spend is a planning run, readable answer or not", %{project: project} do
      needle = script([critic([entry("P2", ["P1"])], false)])

      assert {:ok, %{scope_changed: false}} =
               Phases.reassess(project, "P1", "test", needle: needle)

      assert [%PlanningRun{reason: "roadmap reassessment, phase P1", responses: 1} = run] =
               planning_runs(project)

      assert run.model == "opus-5"
      assert Decimal.compare(run.cost_usd, 0) == :gt

      garbage = Fake.response(blocks: [%{type: :text, text: "no json here"}])

      assert {:error, {:unreadable, :critic}} =
               Phases.reassess(project, "P1", "test", needle: script([garbage]))

      assert length(planning_runs(project)) == 2
    end
  end

  describe "FAB-407.26 · a phase at the milestone limit goes back to the factory by the operator's door" do
    setup %{project: project} do
      approved = approve!(project)
      {:ok, _} = Phases.plan_phase(approved, "P1", needle: script([plan_answer("P1")]))
      phase = finish!(approved, "P1")
      two_failures!(approved, phase)
      %{project: approved, phase: phase}
    end

    defp failures(project), do: Phases.state(project)["phases"]["P1"]["milestone_failures"]
    defp reassess_jobs, do: all_enqueued(worker: Worker, args: %{reassess: "P1"})

    defp all_done!(project),
      do:
        Repo.update_all(from(t in Task, where: t.project_id == ^project.id), set: [status: :done])

    test "a. the door enqueues the closing of the current attempt and lifts the limit line", %{
      project: project,
      phase: phase
    } do
      assert Phases.stop_detail(project.id) =~ "2 failed milestones"
      assert {:ok, 0} = Phases.reconcile_closing(project.id)

      assert {:ok, 1} = Phases.retry_phase(project, "P1")
      assert [_one] = closing_jobs(phase, 2)
      assert Phases.state(project)["phases"]["P1"]["milestone_allowance"] == 2
      assert Phases.stop_detail(project.id) == nil
    end

    test "b. after the door a failed milestone makes its corrective, whose done closes again", %{
      project: project,
      phase: phase
    } do
      assert {:ok, 1} = Phases.retry_phase(project, "P1")
      assert {:ok, :milestone_failed} = Phases.close_phase(project, phase, milestone: &boom/2)

      assert [_first, fix] = Enum.sort_by(fixes(project), & &1.id)
      assert fix.status == :ready
      assert fix.context =~ "BOOM-TAIL"
      assert failures(project) == 3

      {:ok, fix} = fix |> Ecto.Changeset.change(status: :done) |> Repo.update()
      assert {:ok, 1} = Phases.maybe_enqueue(fix)
      assert [_one] = closing_jobs(phase, 3)
    end

    test "c. the next failure is at the new limit: no corrective, no second reassessment", %{
      project: project,
      phase: phase
    } do
      assert {:ok, 1} = Phases.retry_phase(project, "P1")
      assert {:ok, :milestone_failed} = Phases.close_phase(project, phase, milestone: &boom/2)
      all_done!(project)
      assert {:ok, :milestone_failed} = Phases.close_phase(project, phase, milestone: &boom/2)

      assert [_, _] = fixes(project)
      assert [_once] = reassess_jobs()
      assert failures(project) == 4
      assert Phases.stop_detail(project.id) =~ "4 failed milestones"

      all_done!(project)
      assert {:ok, 1} = Phases.retry_phase(project, "P1")
      assert [_one] = closing_jobs(phase, 4)
    end

    test "d. refusals leave the state file and the jobs as they were", %{
      project: project,
      dir: dir
    } do
      file = Path.join(dir, "roadmap-state.json")
      state = Phases.state(project)
      p1 = state["phases"]["P1"]

      for {entry, id, reason} <- [
            {Map.put(p1, "status", "done"), "P1", :phase_done},
            {Map.put(p1, "milestone_failures", 1), "P1", :not_at_limit},
            {p1, "P9", :unknown_phase}
          ] do
        File.write!(file, Jason.encode!(put_in(state, ["phases", "P1"], entry)))
        before = File.read!(file)
        jobs = Repo.aggregate(Oban.Job, :count)

        assert {:error, ^reason} = Phases.retry_phase(project, id)
        assert File.read!(file) == before
        assert Repo.aggregate(Oban.Job, :count) == jobs
      end
    end

    test "e. a second door with no milestone in between is refused", %{
      project: project,
      phase: phase,
      dir: dir
    } do
      assert {:ok, 1} = Phases.retry_phase(project, "P1")
      before = File.read!(Path.join(dir, "roadmap-state.json"))

      assert {:error, :not_at_limit} = Phases.retry_phase(project, "P1")
      assert File.read!(Path.join(dir, "roadmap-state.json")) == before
      assert [_one] = closing_jobs(phase, 2)
    end

    test "f. the limit line names the door and fits with a 60-letter project name", %{
      project: project
    } do
      name = String.duplicate("a", 60)
      {:ok, project} = project |> Ecto.Changeset.change(name: name) |> Repo.update()

      line = Phases.stop_detail(project.id)
      assert line =~ "mix factory.roadmap --project #{name} --retry P1"
      refute line =~ "reopen one of its tasks"
      assert String.length(line) <= 200
    end
  end

  describe "FAB-705.3 · the milestone of an interface phase runs the quality gates" do
    @describetag timeout: 300_000

    @quality %{
      "contrast" => "AA",
      "axe" => "no serious or critical",
      "performance" => %{"metric" => "lcp_ms", "limit" => 2500},
      "widths" => [375, 768, 1280],
      "pages" => ["/"],
      "flows" => ["sign up and see the dashboard"]
    }

    @quality_gates ~w(contrast axe perf overflow e2e visual)

    defp free_port do
      {:ok, socket} = :gen_tcp.listen(0, ip: {127, 0, 0, 1})
      {:ok, port} = :inet.port(socket)
      :gen_tcp.close(socket)
      port
    end

    defp answers?(port) do
      case :gen_tcp.connect({127, 0, 0, 1}, port, [], 500) do
        {:ok, socket} ->
          :gen_tcp.close(socket)
          true

        {:error, _} ->
          false
      end
    end

    # A gate (or the roadmap command) that logs its run and fails when `<name>.fail` exists,
    # printing the file's content as the violation.
    defp write_check(gates, name, log?) do
      log =
        if log?,
          do:
            "File.write!(#{inspect(Path.join(gates, "ran.log"))}, #{inspect(name <> "\n")}, [:append])",
          else: ""

      File.write!(Path.join(gates, "#{name}.exs"), """
      #{log}
      case File.read(#{inspect(Path.join(gates, name <> ".fail"))}) do
        {:ok, text} ->
          IO.puts(text)
          System.halt(1)

        _none ->
          System.halt(0)
      end
      """)
    end

    defp write_server(gates) do
      File.write!(Path.join(gates, "serve.exs"), """
      File.write!(#{inspect(Path.join(gates, "server.pid"))}, System.pid())
      port = String.to_integer(System.get_env("PORT"))
      {:ok, _socket} = :gen_tcp.listen(port, [:binary, ip: {127, 0, 0, 1}])
      IO.puts("listening")
      Process.sleep(:infinity)
      """)
    end

    defp fail!(project, name, text),
      do: File.write!(Path.join([project.path, "gates", name <> ".fail"]), text)

    defp ran(project) do
      case File.read(Path.join([project.path, "gates", "ran.log"])) do
        {:ok, text} -> String.split(text, "\n", trim: true)
        _none -> []
      end
    end

    defp server_pid(project) do
      with {:ok, text} <- File.read(Path.join([project.path, "gates", "server.pid"])),
           {pid, _} <- Integer.parse(String.trim(text)) do
        pid
      else
        _ -> nil
      end
    end

    setup %{project: project, dir: dir} do
      root = project.path
      git!(root, ["init"])
      File.write!(Path.join(root, ".gitignore"), "_build/\n")
      git!(root, ["add", ".gitignore"])
      git!(root, ["commit", "-m", "init"])

      gates = Path.join(root, "gates")
      File.mkdir_p!(gates)
      write_server(gates)
      write_check(gates, "roadmap", false)
      Enum.each(@quality_gates, &write_check(gates, &1, true))

      port = free_port()

      stages =
        [
          %{"name" => "tests", "command" => "mix test"},
          %{"name" => "serve", "command" => "elixir gates/serve.exs", "port" => port}
        ] ++
          Enum.map(
            @quality_gates,
            &%{"name" => "gate:#{&1}", "command" => "elixir gates/#{&1}.exs"}
          )

      File.mkdir_p!(Path.join(root, "_management"))
      File.write!(Path.join(root, "_management/ci.json"), Jason.encode!(%{"stages" => stages}))

      p1 =
        entry("P1", [])
        |> Map.put("interface", true)
        |> put_in(["milestone", "command"], "elixir gates/roadmap.exs")

      roadmap = %{"quality" => @quality, "phases" => [p1, entry("P2", ["P1"])]}
      File.write!(Path.join(dir, "roadmap.json"), Jason.encode!(roadmap))

      on_exit(fn ->
        case server_pid(project) do
          nil -> :ok
          pid -> ProcessTree.kill(pid)
        end
      end)

      approved = approve!(project)
      {:ok, _} = Phases.plan_phase(approved, "P1", needle: script([plan_answer("P1")]))
      %{project: approved, phase: finish!(approved, "P1"), port: port}
    end

    test "a violated contrast fails the milestone with ONE corrective, and the app is down",
         ctx do
      fail!(ctx.project, "contrast", "contrast 3.1:1 < 4.5:1 on /")

      assert {:ok, :milestone_failed} =
               Phases.close_phase(ctx.project, ctx.phase, needle: script([]))

      assert [fix] = fixes(ctx.project)

      assert [%{command: "elixir gates/contrast.exs", level: :executed, needs_app: true}] =
               fix.criteria

      assert fix.context =~ "contrast 3.1:1 < 4.5:1 on /"

      state = Phases.state(ctx.project)["phases"]["P1"]
      assert state["milestone_failures"] == 1
      assert state["status"] == "planned"
      assert [%{"gate" => "contrast"}] = state["last_milestone_failure"]["failures"]
      assert state["last_milestone_failure"]["command"] == "elixir gates/contrast.exs"

      refute answers?(ctx.port)
      assert is_integer(server_pid(ctx.project)), "the app never started"
      refute ProcessTree.alive?(server_pid(ctx.project))
    end

    # One closing for two facts: each closing boots eight Elixir VMs (~3 s each on Windows).
    # The milestone reviewer (R-E3c) runs after the gates: a capture seam and an approval.
    test "every gate passing leaves the phase done; the scripts' contract is committed", ctx do
      approved = "```json
{\"verdict\": \"approved\", \"scores\": {\"1\": 4, \"2\": 4, \"3\": 4, \"4\": 4, \"5\": 4, \"6\": 4, \"7\": 4, \"10\": 4, \"11\": 4}, \"findings\": []}
```"

      needle =
        script([Fake.response(blocks: [%{type: :text, text: approved}]), plan_answer("P2")])

      capture = fn _url, png, _opts -> {File.write!(png, "PNG"), png} end

      assert {:ok, :planned, %{phase: "P2"}} =
               Phases.close_phase(ctx.project, ctx.phase, needle: needle, capture: capture)

      assert [%{role: "reviewer"}, %{role: "planner"}] = Fake.seen(needle)

      assert Phases.state(ctx.project)["phases"]["P1"]["status"] == "done"
      assert Enum.sort(ran(ctx.project)) == Enum.sort(@quality_gates)

      path = Path.join(Conception.directory(ctx.project), "quality-gates.json")
      contract = path |> File.read!() |> Jason.decode!()
      assert contract["url"] == "http://127.0.0.1:#{ctx.port}"
      assert contract["widths"] == [375, 768, 1280]
      assert contract["limits"]["performance"]["limit"] == 2500

      root = ctx.project.path
      assert git!(root, ["status", "--porcelain", "--", "_management/conception"]) == ""
      assert git!(root, ["ls-files", "_management/conception"]) =~ "quality-gates.json"
    end

    test "a failed roadmap command runs no gate", ctx do
      fail!(ctx.project, "roadmap", "1 failed")

      assert {:ok, :milestone_failed} =
               Phases.close_phase(ctx.project, ctx.phase, needle: script([]))

      assert ran(ctx.project) == []
      assert [fix] = fixes(ctx.project)
      assert [%{command: "elixir gates/roadmap.exs"}] = fix.criteria
    end

    test "two violated gates: two correctives, one failure; the second failure reassesses",
         ctx do
      fail!(ctx.project, "contrast", "contrast 3.1:1 < 4.5:1 on /")
      fail!(ctx.project, "e2e", "flow sign up broke at step 2")

      assert {:ok, :milestone_failed} =
               Phases.close_phase(ctx.project, ctx.phase, needle: script([]))

      commands =
        ctx.project |> fixes() |> Enum.flat_map(& &1.criteria) |> Enum.map(& &1.command)

      assert Enum.sort(commands) == ["elixir gates/contrast.exs", "elixir gates/e2e.exs"]
      state = Phases.state(ctx.project)["phases"]["P1"]
      assert state["milestone_failures"] == 1
      assert length(state["last_milestone_failure"]["failures"]) == 2

      needle = script([critic([entry("P2", ["P1"])], false)])

      assert {:ok, :milestone_failed} =
               Phases.close_phase(ctx.project, ctx.phase, needle: needle)

      assert :ok = run_reassess!(ctx.project, needle)
      assert length(fixes(ctx.project)) == 2
      assert [%{model: "opus-5"}] = Fake.seen(needle)
      assert Phases.state(ctx.project)["phases"]["P1"]["milestone_failures"] == 2
    end

    test "a gate the foundation did not declare fails, with a corrective that declares it",
         ctx do
      ci = Path.join(ctx.project.path, "_management/ci.json")
      %{"stages" => stages} = ci |> File.read!() |> Jason.decode!()
      stages = Enum.reject(stages, &(&1["name"] == "gate:perf"))
      File.write!(ci, Jason.encode!(%{"stages" => stages}))

      assert {:ok, :milestone_failed} =
               Phases.close_phase(ctx.project, ctx.phase, needle: script([]))

      assert [fix] = fixes(ctx.project)
      assert [%{command: nil, level: :inspected, text: text}] = fix.criteria
      assert text =~ "gate:perf" and text =~ "_management/ci.json"
      assert "_management/ci.json" in Enum.map(fix.areas, & &1.path)
    end
  end

  describe "FAB-705.8 · the milestone replays the usage script with the app up" do
    @describetag timeout: 300_000

    @usage_driver Path.expand("../../../priv/simulated_users/driver.mjs", __DIR__)

    defp put_file(root, path, content) do
      absolute = Path.join(root, path)
      File.mkdir_p!(Path.dirname(absolute))
      File.write!(absolute, content)
    end

    defp usage!(root, entries),
      do: put_file(root, "_management/simulated_users/tasks.json", Jason.encode!(entries))

    defp usage_entry(id, success) do
      %{
        "id" => id,
        "goal" => "reach #{success}",
        "start_path" => "/",
        "reference" => [%{"kind" => "click", "role" => "button", "name" => "Go"}],
        "success" => %{"role" => "heading", "name" => success}
      }
    end

    defp order(root) do
      case File.read(Path.join(root, "order.log")) do
        {:ok, text} -> String.split(text, ~r/ ?\r?\n/, trim: true)
        _none -> []
      end
    end

    defp ci!(root, stages),
      do: put_file(root, "_management/ci.json", Jason.encode!(%{"stages" => stages}))

    defp usage_fixes(project) do
      Repo.all(
        from(t in Task,
          where: t.project_id == ^project.id and like(t.title, "P1 fix%"),
          preload: [:areas, :criteria]
        )
      )
    end

    defp usage_roadmap!(dir, p1, p2),
      do: File.write!(Path.join(dir, "roadmap.json"), Jason.encode!(%{"phases" => [p1, p2]}))

    defp marked(id, deps), do: put_in(entry(id, deps), ["milestone", "command"], "node mark.js")

    setup %{project: project, dir: dir} do
      root = project.path

      put_file(root, "app.js", """
      require("fs").writeFileSync("app.pid", String(process.pid));
      require("http")
        .createServer((request, response) =>
          response.end(request.url === "/done" ? "<h1>Done</h1>" : "<h1>Start</h1>"),
        )
        .listen(Number(process.env.PORT), "127.0.0.1");
      """)

      put_file(root, "mark.js", ~s|require("fs").appendFileSync("order.log", "milestone\\n");|)
      put_file(root, "ok.js", "")

      put_file(
        root,
        "node_modules/playwright/package.json",
        ~s({"name": "playwright", "main": "index.js"})
      )

      # A stand-in for Playwright that logs which replay ran and the URL it was given; the page
      # is the HTML the app really serves, and a click goes to /done, so the success shows only
      # after the step. With `slow.txt`, the browser never opens.
      put_file(root, "node_modules/playwright/index.js", """
      const fs = require("fs");
      fs.appendFileSync("order.log", `replay ${process.argv[3]} ${process.env.FACTORY_APP_URL}\\n`);
      let html = "";
      let base = "";
      const locator = (name) => ({
        first: () => locator(name),
        or: () => locator(name),
        click: async () => { html = await (await fetch(new URL("/done", base))).text(); },
        fill: async () => {},
        focus: async () => {},
        count: async () => (html.includes(name) ? 1 : 0),
        waitFor: async () => { if (!html.includes(name)) throw new Error("timeout"); },
      });
      const page = {
        goto: async (url) => { base = url; html = await (await fetch(url)).text(); },
        getByRole: (_role, options) => locator(options.name),
        getByLabel: (name) => locator(name),
        getByText: (name) => locator(name),
        keyboard: { press: async () => {}, type: async () => {} },
        on: () => {},
      };
      exports.chromium = {
        launch: async () => {
          if (fs.existsSync("slow.txt")) await new Promise((r) => setTimeout(r, 60000));
          return { newPage: async () => page, close: async () => {} };
        },
      };
      """)

      port = free_port()

      serve = %{
        "name" => "serve",
        "command" => "node app.js",
        "port" => port,
        "ready_timeout_ms" => 30_000
      }

      ci!(root, [%{"name" => "tests", "command" => "mix test"}, serve])
      usage_roadmap!(dir, marked("P1", []), entry("P2", ["P1"]))

      on_exit(fn ->
        with {:ok, text} <- File.read(Path.join(root, "app.pid")),
             {pid, _} <- Integer.parse(String.trim(text)),
             do: ProcessTree.kill(pid)
      end)

      approved = approve!(project)
      {:ok, _} = Phases.plan_phase(approved, "P1", needle: script([plan_answer("P1")]))
      %{project: approved, phase: finish!(approved, "P1"), port: port, serve: serve}
    end

    test "d. every entry replays inside the server, with its URL, after the command", ctx do
      root = ctx.project.path
      usage!(root, [usage_entry("P1-U1", "Done"), usage_entry("P1-U2", "Done")])

      assert {:ok, :planned, %{phase: "P2"}} =
               Phases.close_phase(ctx.project, ctx.phase, needle: script([plan_answer("P2")]))

      url = "http://127.0.0.1:#{ctx.port}"
      assert order(root) == ["milestone", "replay P1-U1 #{url}", "replay P1-U2 #{url}"]
      assert Phases.state(ctx.project)["phases"]["P1"]["status"] == "done"

      assert File.read!(Path.join(root, "_management/simulated_users/driver.mjs")) ==
               File.read!(@usage_driver)
    end

    test "e. a replay that does not arrive fails with ONE corrective, before the paid review",
         ctx do
      root = ctx.project.path
      usage!(root, [usage_entry("P1-U1", "Done"), usage_entry("P1-U2", "Nowhere")])

      # An interface phase whose gates pass: only the replay stands between it and the review.
      p1 = Map.put(marked("P1", []), "interface", true)

      File.write!(
        Path.join(ctx.dir, "roadmap.json"),
        Jason.encode!(%{"quality" => @quality, "phases" => [p1, entry("P2", ["P1"])]})
      )

      gates = Enum.map(@quality_gates, &%{"name" => "gate:#{&1}", "command" => "node ok.js"})
      ci!(root, [ctx.serve | gates])

      needle = script([])
      assert {:ok, :milestone_failed} = Phases.close_phase(ctx.project, ctx.phase, needle: needle)
      assert Fake.seen(needle) == []

      assert [fix] = usage_fixes(ctx.project)
      assert fix.title == "P1 fix: usage P1-U2"
      replay = Factory.SimulatedUsers.replay_command("P1-U2")
      passed = Factory.SimulatedUsers.replay_command("P1-U1")

      # R-U27 c: its own replay once, then the replay of the entry that passed.
      assert [
               %{command: ^replay, level: :executed, needs_app: true},
               %{command: ^passed, level: :executed, needs_app: true}
             ] = in_order(fix)

      assert fix.goal =~ "P1-U2" and fix.goal =~ "reach Nowhere"
      assert fix.context =~ "P1-U2" and fix.context =~ "_management/simulated_users/tasks.json"
      refute fix.context =~ "ci.json" or fix.context =~ "gate:usage"
      assert "_management/simulated_users/tasks.json" in Enum.map(fix.areas, & &1.path)
      milestone_titles = Repo.all(from(m in Factory.Projects.Milestone, select: m.title))
      assert "fix: usage P1-U2" in milestone_titles

      state = Phases.state(ctx.project)["phases"]["P1"]
      assert state["milestone_failures"] == 1
      assert state["last_milestone_failure"]["command"] == replay
    end

    test "f. without tasks.json, or without a serve stage, nothing replays", ctx do
      root = ctx.project.path

      assert {:ok, :planned, %{phase: "P2"}} =
               Phases.close_phase(ctx.project, ctx.phase, needle: script([plan_answer("P2")]))

      assert order(root) == ["milestone"]
      refute File.exists?(Path.join(root, "_management/simulated_users/driver.mjs"))

      p2 = finish!(ctx.project, "P2")
      File.rm!(Path.join(root, "order.log"))
      usage!(root, [usage_entry("P2-U1", "Done")])
      ci!(root, [%{"name" => "tests", "command" => "mix test"}])
      usage_roadmap!(ctx.dir, marked("P1", []), marked("P2", ["P1"]))

      assert {:ok, _closed} = Phases.close_phase(ctx.project, p2, delivery: &delivered/1)
      assert order(root) == ["milestone"]
      assert Phases.state(ctx.project)["phases"]["P2"]["status"] == "done"
    end

    test "f2. a tasks.json that does not read fails the milestone, naming the file", ctx do
      put_file(ctx.project.path, "_management/simulated_users/tasks.json", "{not json")

      assert {:ok, :milestone_failed} =
               Phases.close_phase(ctx.project, ctx.phase, needle: script([]))

      assert [fix] = usage_fixes(ctx.project)
      assert fix.title == "P1 fix: usage script file"
      assert [%{text: text, level: :inspected}] = fix.criteria
      assert text =~ "_management/simulated_users/tasks.json"
      assert text =~ "invalid_json"
      refute fix.title =~ "delivery package" or fix.context =~ "delivery package"
      assert fix.context =~ "_management/simulated_users/tasks.json"
      areas = Enum.map(fix.areas, & &1.path)
      assert "_management/simulated_users/tasks.json" in areas
      refute "DEPLOY.md" in areas
    end

    # A done task of P1 whose executed criteria replayed `ids` (`status` of that task).
    defp replayed!(project, ids, status) do
      [task | _] = tasks_of(project, "P1 ")

      for id <- ids do
        Repo.insert!(
          Criterion.changeset(%Criterion{}, %{
            task_id: task.id,
            text: "replay #{id}",
            command: Factory.SimulatedUsers.replay_command(id),
            level: :executed
          })
        )
      end

      Repo.update_all(from(t in Task, where: t.id == ^task.id), set: [status: status])
    end

    test "c. an entry a done task replayed and the file lost fails the milestone, naming it",
         ctx do
      root = ctx.project.path
      replayed!(ctx.project, ["P1-U1", "P1-U2"], :done)
      usage!(root, [usage_entry("P1-U1", "Done")])

      assert {:ok, :milestone_failed} =
               Phases.close_phase(ctx.project, ctx.phase, needle: script([]))

      assert order(root) == ["milestone", "replay P1-U1 http://127.0.0.1:#{ctx.port}"]
      assert [fix] = usage_fixes(ctx.project)
      assert fix.title == "P1 fix: usage script file"
      u1 = Factory.SimulatedUsers.replay_command("P1-U1")
      assert [%{text: text, level: :inspected}, %{command: ^u1, level: :executed}] = in_order(fix)
      assert text =~ "P1-U2" and text =~ "put them back"
      refute text =~ "P1-U1"
    end

    test "c. an entry only a cancelled task replayed is not claimed", ctx do
      replayed!(ctx.project, ["P1-U1", "P1-U2"], :cancelled)
      usage!(ctx.project.path, [usage_entry("P1-U1", "Done")])

      assert {:ok, :planned, %{phase: "P2"}} =
               Phases.close_phase(ctx.project, ctx.phase, needle: script([plan_answer("P2")]))

      assert usage_fixes(ctx.project) == []
    end

    test "h. an inconclusive replay leaves the milestone unproven, no failure counted", ctx do
      root = ctx.project.path
      usage!(root, [usage_entry("P1-U1", "Done")])
      File.write!(Path.join(root, "slow.txt"), "")

      replay = %{
        "name" => "replay",
        "command" => Factory.SimulatedUsers.replay_command("P1-U1"),
        "timeout_ms" => 3000
      }

      ci!(root, [%{"name" => "tests", "command" => "mix test"}, ctx.serve, replay])

      assert {:ok, :milestone_inconclusive} =
               Phases.close_phase(ctx.project, ctx.phase, needle: script([]))

      state = Phases.state(ctx.project)["phases"]["P1"]
      assert state["milestone_failures"] == 0
      assert state["status"] == "planned"
      assert usage_fixes(ctx.project) == []
    end

    # R-U27: an interface phase whose gates pass; `gate_command` is the contrast gate's command.
    defp interface_p1!(ctx, gate_command \\ "node ok.js") do
      p1 = Map.put(marked("P1", []), "interface", true)
      roadmap = %{"quality" => @quality, "phases" => [p1, entry("P2", ["P1"])]}
      File.write!(Path.join(ctx.dir, "roadmap.json"), Jason.encode!(roadmap))

      gates =
        Enum.map(@quality_gates, fn gate ->
          command = if gate == "contrast", do: gate_command, else: "node ok.js"
          %{"name" => "gate:#{gate}", "command" => command}
        end)

      ci!(ctx.project.path, [ctx.serve | gates])
    end

    # The review rejects the interface phase with one anchored visual finding.
    defp visual_review_fix!(ctx, scores \\ %{}) do
      interface_p1!(ctx)

      finding = %{
        "kind" => "visual",
        "page" => "/",
        "width" => 375,
        "what" => "the title overflows",
        "anchor" => "rubric: coherence between widths",
        "fix" => "let it wrap"
      }

      body =
        Jason.encode!(%{
          "verdict" => "rejected",
          "findings" => [finding],
          "scores" => Map.merge(Map.new([1, 2, 3, 4, 5, 6, 7, 10, 11], &{"#{&1}", 4}), scores)
        })

      needle = script([Fake.response(blocks: [%{type: :text, text: "```json\n#{body}\n```"}])])

      capture = fn _url, png, _opts ->
        File.write!(png, "PNG")
        {:ok, png}
      end

      assert {:ok, :milestone_failed} =
               Phases.close_phase(ctx.project, ctx.phase, needle: needle, capture: capture)

      assert [fix] = usage_fixes(ctx.project)
      assert fix.title == "P1 fix: visual review"
      fix
    end

    defp in_order(fix), do: Enum.sort_by(fix.criteria, & &1.id)

    @tasks_json "_management/simulated_users/tasks.json"

    test "a finding of no page is anchored to every screen, never to an empty page", ctx do
      fix = visual_review_fix!(ctx, %{"5" => 2})
      assert fix.context =~ "- every screen: rubric 5"
      assert fix.context =~ "- `/` at 375 px: the title overflows"
      refute fix.context =~ "- ``"
    end

    test "R-U27 a. a rejected review's corrective replays every entry after its findings", ctx do
      usage!(ctx.project.path, [usage_entry("P1-U1", "Done"), usage_entry("P1-U2", "Done")])
      fix = visual_review_fix!(ctx)
      u1 = Factory.SimulatedUsers.replay_command("P1-U1")
      u2 = Factory.SimulatedUsers.replay_command("P1-U2")

      assert [
               %{level: :judged, command: nil},
               %{level: :executed, command: ^u1, needs_app: true, text: text},
               %{level: :executed, command: ^u2, needs_app: true}
             ] = in_order(fix)

      assert text == "usage script: reach Done (P1-U1)"
      assert @tasks_json in Enum.map(fix.areas, & &1.path)
      assert fix.context =~ @tasks_json and fix.context =~ "never deleted"
    end

    test "R-U27 b. a terminal replay joins without the app, a page replay with it", ctx do
      usage!(ctx.project.path, [terminal_entry("P1-U1", "got a"), usage_entry("P1-U2", "Done")])

      assert {:ok, :milestone_failed} =
               Phases.close_phase(ctx.project, ctx.phase,
                 needle: script([]),
                 milestone: &failed/2
               )

      assert [fix] = usage_fixes(ctx.project)
      terminal = Factory.SimulatedUsers.replay_command("P1-U1", :terminal)
      page = Factory.SimulatedUsers.replay_command("P1-U2")

      assert [
               _milestone,
               %{command: ^terminal, needs_app: false},
               %{command: ^page, needs_app: true}
             ] =
               in_order(fix)
    end

    test "R-U27 d. the gate's corrective replays the entry that passed, not the one that failed",
         ctx do
      root = ctx.project.path
      put_file(root, "fail.js", "process.exit(1);")
      usage!(root, [usage_entry("P1-U1", "Nowhere"), usage_entry("P1-U2", "Done")])
      interface_p1!(ctx, "node fail.js")

      assert {:ok, :milestone_failed} =
               Phases.close_phase(ctx.project, ctx.phase, needle: script([]))

      fixes = usage_fixes(ctx.project)
      gate = Enum.find(fixes, &(&1.title =~ "fix: gate"))
      usage = Enum.find(fixes, &(&1.title == "P1 fix: usage P1-U1"))
      u1 = Factory.SimulatedUsers.replay_command("P1-U1")
      u2 = Factory.SimulatedUsers.replay_command("P1-U2")

      assert [%{command: "node fail.js"}, %{command: ^u2}] = in_order(gate)
      assert Enum.map(in_order(usage), & &1.command) == [u1, u2]
    end

    test "R-U27 e. without tasks.json the review's corrective is today's, byte for byte", ctx do
      fix = visual_review_fix!(ctx)

      assert [%{level: :judged}] = fix.criteria
      refute @tasks_json in Enum.map(fix.areas, & &1.path)

      assert String.ends_with?(
               fix.context,
               "## Rubric\n- rubric: coherence between widths: the title overflows\n"
             )
    end

    test "R-U27 f. a page entry in a project without serve adds no replay", ctx do
      root = ctx.project.path
      ci!(root, [%{"name" => "tests", "command" => "mix test"}])
      usage!(root, [usage_entry("P1-U1", "Done")])

      assert {:ok, :milestone_failed} =
               Phases.close_phase(ctx.project, ctx.phase,
                 needle: script([]),
                 milestone: &failed/2
               )

      assert [fix] = usage_fixes(ctx.project)
      assert [%{level: :executed, command: command}] = fix.criteria
      assert command == "node mark.js"
      refute @tasks_json in Enum.map(fix.areas, & &1.path)
    end
  end

  describe "FAB-705.9 · the milestone replays the terminal entries, with or without a server" do
    @describetag timeout: 300_000
    @describetag if System.find_executable("uv") && match?({:win32, _}, :os.type()),
                   do: [],
                   else: [skip: "needs uv on Windows: the driver drives a Windows pseudoconsole"]

    # A console program: logs that it ran, draws, and shows the key it reads.
    @console_app ~S"""
    import msvcrt, sys, time
    with open("order.log", "a", newline="") as log:
        log.write("replay " + sys.argv[1] + "\n")
    sys.stdout.write("ready " + sys.argv[1])
    sys.stdout.flush()
    key = msvcrt.getwch()
    sys.stdout.write("\r\ngot " + key)
    sys.stdout.flush()
    time.sleep(60)
    """

    defp terminal_entry(id, success) do
      %{
        "id" => id,
        "goal" => "show #{success}",
        "command" => ["python", "console_app.py", id],
        "success" => %{"text" => success},
        "reference" => [%{"kind" => "type", "value" => "a"}]
      }
    end

    setup %{project: project, dir: dir} do
      root = project.path
      put_file(root, "mark.js", ~s|require("fs").appendFileSync("order.log", "milestone\\n");|)
      put_file(root, "console_app.py", @console_app)
      ci!(root, [%{"name" => "tests", "command" => "mix test"}])
      usage_roadmap!(dir, marked("P1", []), entry("P2", ["P1"]))

      approved = approve!(project)
      {:ok, _} = Phases.plan_phase(approved, "P1", needle: script([plan_answer("P1")]))
      %{project: approved, phase: finish!(approved, "P1")}
    end

    test "f. with no serve stage both terminal entries replay after the command", ctx do
      root = ctx.project.path
      usage!(root, [terminal_entry("P1-U1", "got a"), terminal_entry("P1-U2", "got a")])

      assert {:ok, :planned, %{phase: "P2"}} =
               Phases.close_phase(ctx.project, ctx.phase, needle: script([plan_answer("P2")]))

      assert order(root) == ["milestone", "replay P1-U1", "replay P1-U2"]
      assert Phases.state(ctx.project)["phases"]["P1"]["status"] == "done"

      driver = Application.app_dir(:factory, "priv/simulated_users/terminal.py")

      assert File.read!(Path.join(root, "_management/simulated_users/terminal.py")) ==
               File.read!(driver)
    end

    test "f. an entry that exits 1 fails the milestone, its corrective without the app", ctx do
      root = ctx.project.path
      usage!(root, [terminal_entry("P1-U1", "got a"), terminal_entry("P1-U2", "got z")])

      assert {:ok, :milestone_failed} =
               Phases.close_phase(ctx.project, ctx.phase, needle: script([]))

      assert order(root) == ["milestone", "replay P1-U1", "replay P1-U2"]
      assert [fix] = usage_fixes(ctx.project)
      replay = Factory.SimulatedUsers.replay_command("P1-U2", :terminal)
      passed = Factory.SimulatedUsers.replay_command("P1-U1", :terminal)

      assert [
               %{command: ^replay, level: :executed, needs_app: false},
               %{command: ^passed, level: :executed, needs_app: false}
             ] = in_order(fix)
    end

    test "d. with a serve stage, a terminal replay's corrective still runs without the app",
         ctx do
      root = ctx.project.path

      put_file(root, "app.js", """
      require("fs").writeFileSync("app.pid", String(process.pid));
      require("http").createServer((_q, r) => r.end("up")).listen(Number(process.env.PORT));
      """)

      on_exit(fn ->
        with {:ok, text} <- File.read(Path.join(root, "app.pid")),
             {pid, _} <- Integer.parse(String.trim(text)),
             do: ProcessTree.kill(pid)
      end)

      serve = %{"name" => "serve", "command" => "node app.js", "port" => free_port()}
      ci!(root, [%{"name" => "tests", "command" => "mix test"}, serve])
      usage!(root, [terminal_entry("P1-U1", "got z")])

      assert {:ok, :milestone_failed} =
               Phases.close_phase(ctx.project, ctx.phase, needle: script([]))

      assert [fix] = usage_fixes(ctx.project)
      assert fix.title == "P1 fix: usage P1-U1"
      replay = Factory.SimulatedUsers.replay_command("P1-U1", :terminal)
      assert [%{command: ^replay, level: :executed, needs_app: false}] = fix.criteria
      assert fix.context =~ "pseudoconsole"
    end

    test "f. a mixed tasks.json without a server replays only the terminal entries", ctx do
      root = ctx.project.path
      usage!(root, [usage_entry("P1-U1", "Done"), terminal_entry("P1-U2", "got a")])

      assert {:ok, :planned, %{phase: "P2"}} =
               Phases.close_phase(ctx.project, ctx.phase, needle: script([plan_answer("P2")]))

      assert order(root) == ["milestone", "replay P1-U2"]
      refute File.exists?(Path.join(root, "_management/simulated_users/driver.mjs"))
    end
  end

  describe "FAB-705.10 · inside the approved hours the milestone replays in a real window too" do
    @describetag timeout: 300_000
    @describetag if match?({:win32, _}, :os.type()),
                   do: [],
                   else: [skip: "the real window and this fake uv.cmd are Windows only"]

    # A stand-in for `uv` in the project's .venv: the pseudoconsole replay of `<id>` passes unless
    # `fail-<id>.txt` exists; the real window logs its ids and environment and exits with the
    # code in `window-exit.txt`. Nothing shows on the screen.
    @fake_uv ~S"""
    @echo off
    if "%~3"=="_management/simulated_users/window.py" goto window
    >>order.log echo replay %~5
    echo terminal-driver: started 1>&2
    if exist fail-%~5.txt exit /b 1
    exit /b 0
    :window
    >>order.log echo window %*
    >>order.log echo hours=%FACTORY_WINDOW_HOURS%
    >>order.log echo shots=%FACTORY_WINDOW_SHOTS%
    echo window-driver: started 1>&2
    set /p code=<window-exit.txt
    if "%code%"=="1" echo P1-U1: not reached
    if "%code%"=="2" echo window-driver: refused: the computer is in use 1>&2
    exit /b %code%
    """

    defp fake_uv!(root, window_exit) do
      put_file(root, ".venv/Scripts/uv.cmd", String.replace(@fake_uv, "\n", "\r\n"))
      put_file(root, "window-exit.txt", to_string(window_exit))
    end

    defp window_hours!(hours) do
      Application.put_env(:factory, :simulated_users, %{
        script: false,
        enabled: false,
        window_hours: hours
      })
    end

    defp span(from_min, to_min) do
      now = NaiveDateTime.local_now()
      at = &Calendar.strftime(NaiveDateTime.add(now, &1 * 60), "%Y-%m-%dT%H:%M")
      at.(from_min) <> "/" <> at.(to_min)
    end

    defp window_lines(ctx) do
      case File.read(Path.join(ctx.milestone, "window.md")) do
        {:ok, text} -> String.split(text, "\n", trim: true)
        _none -> []
      end
    end

    defp windows(root), do: Enum.filter(order(root), &String.starts_with?(&1, "window "))

    setup %{project: project, dir: dir} do
      root = project.path
      put_file(root, "mark.js", ~s|require("fs").appendFileSync("order.log", "milestone\\n");|)
      put_file(root, "ok.js", "")
      put_file(root, "console_app.py", @console_app)
      ci!(root, [%{"name" => "tests", "command" => "mix test"}])
      usage_roadmap!(dir, marked("P1", []), entry("P2", ["P1"]))
      previous = Application.get_env(:factory, :simulated_users)
      on_exit(fn -> Application.put_env(:factory, :simulated_users, previous) end)
      window_hours!([span(-60, 60)])

      approved = approve!(project)
      {:ok, _} = Phases.plan_phase(approved, "P1", needle: script([plan_answer("P1")]))

      %{
        project: approved,
        phase: finish!(approved, "P1"),
        dir: dir,
        milestone: Path.join([dir, "milestones", "P1"])
      }
    end

    test "e. both entries pass: ONE window call with both ids and the hours; its PNG reach the review",
         ctx do
      root = ctx.project.path
      fake_uv!(root, 0)
      usage!(root, [terminal_entry("P1-U1", "got a"), terminal_entry("P1-U2", "got a")])

      # A terminal phase whose stage screens are all there (none named): the review judges the
      # window's PNG alone.
      p1 = Map.put(marked("P1", []), "interface", true)
      quality = %{"screens" => "stage", "pages" => [], "flows" => ["show got a"]}

      File.write!(
        Path.join(ctx.dir, "roadmap.json"),
        Jason.encode!(%{
          "surface" => "terminal",
          "quality" => quality,
          "phases" => [p1, entry("P2", ["P1"])]
        })
      )

      gates = for g <- ~w(e2e screens), do: %{"name" => "gate:#{g}", "command" => "node ok.js"}
      ci!(root, [%{"name" => "tests", "command" => "mix test"} | gates])

      shots = Path.join(ctx.milestone, "window")
      for id <- ~w(P1-U1 P1-U2), do: put_file(shots, id <> ".png", "PNG")

      body =
        Jason.encode!(%{
          "verdict" => "approved",
          "findings" => [],
          "scores" => Map.new([1, 2, 3, 4, 5, 6, 7, 10, 11], &{"#{&1}", 4})
        })

      review = Fake.response(blocks: [%{type: :text, text: "```json\n#{body}\n```"}])
      needle = script([review, plan_answer("P2")])

      assert {:ok, :planned, %{phase: "P2"}} =
               Phases.close_phase(ctx.project, ctx.phase, needle: needle)

      assert [window] = windows(root)
      assert window =~ "_management/simulated_users/window.py replay P1-U1 P1-U2"
      assert ("hours=" <> SimulatedUsers.window_hours_now()) in order(root)
      assert ("shots=" <> shots) in order(root)

      assert [request, _planner] = Fake.seen(needle)
      [%{content: message}] = request.messages
      assert message =~ "screen `window:P1-U1`: " <> Path.join(shots, "P1-U1.png")
      assert message =~ "screen `window:P1-U2`: " <> Path.join(shots, "P1-U2.png")

      assert [line] = window_lines(ctx)
      assert line =~ "P1-U1 P1-U2: passed"

      assert File.read!(Path.join(root, "_management/simulated_users/window.py")) ==
               File.read!(Application.app_dir(:factory, "priv/simulated_users/window.py"))
    end

    test "f. no hours, or hours only in the past: no window call, the milestone as before", ctx do
      root = ctx.project.path
      fake_uv!(root, 0)
      usage!(root, [terminal_entry("P1-U1", "got a"), terminal_entry("P1-U2", "got a")])

      for hours <- [[], [span(-120, -60)]] do
        window_hours!(hours)
        assert SimulatedUsers.window_hours_now() == nil
      end

      assert {:ok, :planned, %{phase: "P2"}} =
               Phases.close_phase(ctx.project, ctx.phase, needle: script([plan_answer("P2")]))

      assert order(root) == ["milestone", "replay P1-U1", "replay P1-U2"]
      assert window_lines(ctx) == []
      refute File.exists?(Path.join(ctx.milestone, "window"))
      refute File.exists?(Path.join(root, "_management/simulated_users/window.py"))
    end

    test "g. a pseudoconsole replay fails: the window never runs", ctx do
      root = ctx.project.path
      fake_uv!(root, 0)
      put_file(root, "fail-P1-U2.txt", "")
      usage!(root, [terminal_entry("P1-U1", "got a"), terminal_entry("P1-U2", "got a")])

      assert {:ok, :milestone_failed} =
               Phases.close_phase(ctx.project, ctx.phase, needle: script([]))

      assert order(root) == ["milestone", "replay P1-U1", "replay P1-U2"]
      assert window_lines(ctx) == []
    end

    test "h. the window exits 1: one corrective proved by the pseudoconsole replays only", ctx do
      root = ctx.project.path
      fake_uv!(root, 1)
      usage!(root, [terminal_entry("P1-U1", "got a"), terminal_entry("P1-U2", "got a")])

      assert {:ok, :milestone_failed} =
               Phases.close_phase(ctx.project, ctx.phase, needle: script([]))

      assert [fix] = usage_fixes(ctx.project)
      assert fix.title == "P1 fix: usage in a real window"
      u1 = SimulatedUsers.replay_command("P1-U1", :terminal)
      u2 = SimulatedUsers.replay_command("P1-U2", :terminal)

      assert [
               %{command: ^u1, level: :executed, needs_app: false},
               %{command: ^u2, level: :executed, needs_app: false}
             ] = in_order(fix)

      assert fix.context =~ "P1-U1: not reached"
      assert fix.context =~ Path.join(ctx.milestone, "window")
      assert fix.context =~ "the real-window replay runs again at the next milestone"
      assert ["- " <> _ = line] = window_lines(ctx)
      assert line =~ "P1-U1 P1-U2: failed"
    end

    test "i. the window did not run, with no failure before: the milestone goes on, logged",
         ctx do
      root = ctx.project.path
      fake_uv!(root, 2)
      usage!(root, [terminal_entry("P1-U1", "got a"), terminal_entry("P1-U2", "got a")])

      assert {:ok, :planned, %{phase: "P2"}} =
               Phases.close_phase(ctx.project, ctx.phase, needle: script([plan_answer("P2")]))

      # Once: a refusal is not rerun (the warning would show twice).
      assert [_window] = windows(root)
      assert [line] = window_lines(ctx)
      assert line =~ "P1-U1 P1-U2: not run: window-driver: refused: the computer is in use"
      assert Phases.state(ctx.project)["phases"]["P1"]["status"] == "done"
    end

    test "j. the window did not run after it failed here: the milestone stays inconclusive",
         ctx do
      root = ctx.project.path
      fake_uv!(root, 2)
      usage!(root, [terminal_entry("P1-U1", "got a"), terminal_entry("P1-U2", "got a")])

      put_file(ctx.milestone, "window.md", """
      - 2026-11-27T21:00:00 P1-U1 P1-U2: failed
      - 2026-11-27T22:00:00 P1-U1 P1-U2: not run: window-driver: cancelled by the user
      """)

      assert {:ok, :milestone_inconclusive} =
               Phases.close_phase(ctx.project, ctx.phase, needle: script([]))

      state = Phases.state(ctx.project)["phases"]["P1"]
      assert state["milestone_failures"] == 0
      assert state["status"] == "planned"
      assert usage_fixes(ctx.project) == []
      assert length(window_lines(ctx)) == 3
    end

    # By hand, inside the approved hours: the warning shows and the keys go into a real window.
    @tag :window_pilot
    test "k. the milestone with uv, both drivers and a real console: the PNG is born", ctx do
      root = ctx.project.path
      window_hours!(String.split(System.get_env("FACTORY_WINDOW_HOURS", ""), ",", trim: true))
      usage!(root, [terminal_entry("P1-U1", "got a")])

      outcome = Phases.close_phase(ctx.project, ctx.phase, needle: script([plan_answer("P2")]))
      IO.puts("\n--- k: #{inspect(outcome)}\n#{Enum.join(window_lines(ctx), "\n")}")

      assert {:ok, :planned, %{phase: "P2"}} = outcome
      assert [line] = window_lines(ctx)
      assert line =~ "P1-U1: passed"

      <<_::binary-size(16), w::32, h::32, _::binary>> =
        File.read!(Path.join([ctx.milestone, "window", "P1-U1.png"]))

      assert w > 100 and h > 100, "PNG #{w}x#{h}"
    end
  end

  describe "FAB-705.3 · the critic neither changes nor loses the quality limits" do
    test "after a reassessment roadmap.json keeps the same quality", %{
      project: project,
      dir: dir
    } do
      quality = %{
        "contrast" => "AA",
        "axe" => "no serious or critical",
        "performance" => %{"metric" => "lcp_ms", "limit" => 2500},
        "widths" => [375, 768, 1280],
        "pages" => ["/"],
        "flows" => ["sign up"]
      }

      roadmap = Map.put(roadmap(["P1", "P2", "P3"]), "quality", quality)
      File.write!(Path.join(dir, "roadmap.json"), Jason.encode!(roadmap))
      approved = approve!(project)
      {:ok, _} = Phases.plan_phase(approved, "P1", needle: script([plan_answer("P1")]))

      body =
        Jason.encode!(%{
          "phases" => [entry("P2", ["P1"]), entry("P3", ["P2"])],
          "quality" => Map.put(quality, "contrast", "AAA"),
          "scope_changed" => false
        })

      needle = script([Fake.response(blocks: [%{type: :text, text: "```json\n#{body}\n```"}])])

      assert {:ok, %{scope_changed: false}} =
               Phases.reassess(approved, "P1", "test", needle: needle)

      {:ok, road} = Phases.roadmap(approved)
      assert road["quality"] == quality
    end
  end

  describe "FAB-404.9 · the JSON the factory writes ends in a newline" do
    test "roadmap-state.json and the reassessed roadmap.json end in a newline, same content", %{
      project: project,
      dir: dir
    } do
      approved = approve!(project)
      {:ok, _} = Phases.plan_phase(approved, "P1", needle: script([plan_answer("P1")]))

      state_text = File.read!(Path.join(dir, "roadmap-state.json"))
      assert String.ends_with?(state_text, "}\n")
      assert Jason.decode!(state_text) == Phases.state(approved)

      body = Jason.encode!(%{"phases" => [entry("P2", ["P1"])], "scope_changed" => false})
      needle = script([Fake.response(blocks: [%{type: :text, text: "```json\n#{body}\n```"}])])
      assert {:ok, _} = Phases.reassess(approved, "P1", "test", needle: needle)

      road_text = File.read!(Path.join(dir, "roadmap.json"))
      assert String.ends_with?(road_text, "}\n")
      assert {:ok, road} = Phases.roadmap(approved)
      assert Jason.decode!(road_text) == road
      assert Enum.map(road["phases"], & &1["id"]) == ["P1", "P2"]
    end
  end

  describe "FAB-705.3 · the doctrine asks for the limits and the gates" do
    test "planner.md asks the foundation for design tokens and the gate stages" do
      planner = File.read!(Application.app_dir(:factory, "priv/doctrine/planner.md"))
      assert planner =~ "design tokens"
      assert planner =~ "gate:contrast"
    end

    test "concept.md declares interface phases and the quality limits" do
      concept = File.read!(Application.app_dir(:factory, "priv/doctrine/conception/concept.md"))
      assert concept =~ ~s("interface")
      assert concept =~ ~s("quality")
    end
  end

  # FAB-707.37 (R-U3b): `plan_phase/3` gives the planner the phase's interface flag and the
  # roadmap's surface; the planner's own tests call it directly and would not see them go.
  describe "an interface phase planned through plan_phase" do
    test "the plan with no screen file goes back once, with the surface's rule", %{
      project: project,
      dir: dir
    } do
      roadmap = roadmap(["P1", "P2"])
      roadmap = put_in(roadmap, ["phases", Access.at(0), "interface"], true)

      File.write!(
        Path.join(dir, "roadmap.json"),
        Jason.encode!(Map.put(roadmap, "surface", "terminal"))
      )

      File.mkdir_p!(Path.join(project.path, "_management"))
      File.write!(Path.join(project.path, "_management/DESIGN.md"), "# Design
")

      %{blocks: [%{text: text}]} = first = plan_answer("P1")

      screen =
        Fake.response(
          blocks: [
            %{type: :text, text: String.replace(text, "lib/p1_1.ex", "internal/ui/list.go")}
          ]
        )

      needle = script([first, screen])

      assert {:ok, _} = Phases.plan_phase(approve!(project), "P1", needle: needle)

      assert [_first, second] = Fake.seen(needle)
      asked = second.messages |> List.last() |> Map.fetch!(:content)
      assert asked =~ "the phase has an interface and no task of the plan touches a screen file"
      assert asked =~ "On the terminal surface"

      areas = project |> tasks_of("P1") |> Repo.preload(:areas) |> Enum.flat_map(& &1.areas)
      assert "internal/ui/list.go" in Enum.map(areas, & &1.path)
    end

    # FAB-707.39: the sketches of the phase reach its planner, and a screen left out goes back.
    test "the sketched screens of the phase reach the planner; one left out goes back", %{
      project: project,
      dir: dir
    } do
      roadmap = roadmap(["P1", "P2"])
      roadmap = put_in(roadmap, ["phases", Access.at(0), "interface"], true)

      File.write!(
        Path.join(dir, "roadmap.json"),
        Jason.encode!(Map.put(roadmap, "surface", "web"))
      )

      File.mkdir_p!(Path.join(dir, "screens"))

      File.write!(
        Path.join(dir, "screens/screens.json"),
        Jason.encode!(%{
          "screens" => [
            %{"id" => "month-view", "title" => "Month", "phase" => "P1", "final" => true},
            %{"id" => "later-view", "title" => "Later", "phase" => "P2"}
          ]
        })
      )

      File.write!(Path.join(dir, "screens/month-view.html"), "<html></html>")
      needle = script([plan_answer("P1"), plan_answer("P1")])
      assert {:ok, _} = Phases.plan_phase(approve!(project), "P1", needle: needle)

      assert [first, second] = Fake.seen(needle)
      asked = hd(first.messages).content
      [_, block] = Regex.run(~r/<screens>(.*)<\/screens>/s, asked)
      assert block =~ "`month-view` Month"
      assert block =~ "`_management/conception/screens/month-view.html`"
      refute asked =~ "later-view"

      assert List.last(second.messages).content =~ "no task names the screen `month-view`"
    end
  end
end
