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
  alias Factory.Projects.Project
  alias Factory.Provider.Fake
  alias Factory.Publishing.Git
  alias Factory.Tasks.Task

  setup do
    root = Path.join(System.tmp_dir!(), "phases-#{System.unique_integer([:positive])}")
    File.mkdir_p!(root)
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
  defp plan_answer(version, deps \\ %{}) do
    tasks =
      for id <- 1..8 do
        %{
          "id" => id,
          "title" => "#{version} task #{id}",
          "goal" => "part #{id}",
          "context" => "c",
          "areas" => ["lib/#{String.downcase(version)}_#{id}.ex"],
          "criteria" => [%{"text" => "ok", "command" => "mix test test/x_#{id}_test.exs"}],
          "dependencies" => Map.get(deps, id, []),
          "reads" =>
            for(dep <- Map.get(deps, id, []), do: "lib/#{String.downcase(version)}_#{dep}.ex")
        }
      end

    phases = [
      %{
        "version" => version,
        "title" => "phase #{version}",
        "milestones" => [%{"title" => "m", "task" => 1}]
      }
    ]

    text = "```json\n#{Jason.encode!(%{"tasks" => tasks, "phases" => phases})}\n```"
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

  # Forwards the roadmap events of this test to the test process.
  defp listen(name) do
    id = "phases-test-#{System.unique_integer([:positive])}"
    pid = self()
    :telemetry.attach(id, name, fn n, _m, meta, _c -> send(pid, {:event, n, meta}) end, nil)
    on_exit(fn -> :telemetry.detach(id) end)
  end

  describe "the conception files are committed in the generated project (FAB-407.5)" do
    defp git!(root, args) do
      {out, 0} =
        System.cmd("git", ["-c", "user.name=t", "-c", "user.email=t@t"] ++ args,
          cd: root,
          stderr_to_stdout: true
        )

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

      assert {:ok, _} =
               Git.commit(project.path, ["lib/p1_1.ex"], "T-001: first")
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
      assert text =~ "tile 1"
      assert text =~ "P1 task 1"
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

      File.rm_rf!(Path.join(ctx.approved.path, ".venv"))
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

      assert {:ok, :milestone_failed} =
               Phases.close_phase(ctx.approved, ctx.phase, needle: script([]))

      record = Phases.state(ctx.approved)["phases"]["P1"]["last_milestone_failure"]
      assert record["output_tail"] =~ "binary_not_allowed"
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
               Phases.close_phase(approved, p2, needle: idle, milestone: &passed/2)

      assert Fake.seen(idle) == []
      assert Repo.get!(Project, project.id).conception_state == "delivery_ready"
      assert Phases.state(project)["delivery"] == "ready"
      assert_received {:event, [:factory, :roadmap, :delivery_ready], _}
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
              "areas" => ["lib/x_#{id}.ex"],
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
  end
end
