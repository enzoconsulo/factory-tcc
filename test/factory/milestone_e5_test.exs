defmodule Factory.MilestoneE5Test do
  @moduledoc """
  Milestone E5: three agents in flight at once, and killing one mid-run does not bring down
  the other two.

  Each piece (`Agents.Supervisor`, `Queue.Exclusion`, `Factory.Recovery`, `Factory.Quota`) has
  its own suite; this one proves the composition — three REAL agent processes in the same
  round, one killed with `Process.exit/2`, and what remains recovered by the same pieces a
  restart would use.

  async: false: the second test pauses/resumes the REAL Oban, and the first relies on the
  application's single `Factory.Agents.Supervisor`.
  """

  use Factory.DataCase, async: false

  @moduletag :capture_log

  alias Factory.Agents.Supervisor, as: AgentSupervisor
  alias Factory.Cost.Usage, as: CostUsage
  alias Factory.Projects.Project
  alias Factory.Provider.Usage, as: ReportedUsage
  alias Factory.Queue.Exclusion
  alias Factory.Queue.Worker
  alias Factory.Quota
  alias Factory.Recovery
  alias Factory.Tasks.Area
  alias Factory.Tasks.Cycle
  alias Factory.Tasks.Dispatch
  alias Factory.Tasks.Scheduler
  alias Factory.Tasks.Task
  alias Factory.Tasks.Transition
  alias Factory.Tasks.Usage
  alias Factory.Tools.Command

  defp unique, do: System.unique_integer([:positive])

  defp git_root do
    root = Path.join([File.cwd!(), "_build", "test", "tmp", "milestone-e5-#{unique()}"])

    File.mkdir_p!(root)
    {:ok, _} = git(root, ["init"])
    {:ok, _} = git(root, ["config", "user.email", "factory@test.local"])
    {:ok, _} = git(root, ["config", "user.name", "Test Factory"])

    on_exit(fn -> File.rm_rf(root) end)
    root
  end

  defp git(root, args), do: Command.run(root, "git", args)

  defp project!(attrs) do
    defaults = %{name: "project-#{unique()}", path: "C:/tmp/no-git-#{unique()}"}

    %Project{}
    |> Project.changeset(Map.merge(defaults, attrs))
    |> Repo.insert!()
  end

  defp task!(project, attrs) do
    defaults = %{
      project_id: project.id,
      code: "T-#{800 + unique()}",
      title: "a task",
      status: :ready
    }

    %Task{}
    |> Task.changeset(Map.merge(defaults, attrs))
    |> Repo.insert!()
    |> Repo.preload([:areas, :project, :dependencies])
  end

  defp area!(task, path) do
    %Area{}
    |> Area.changeset(%{task_id: task.id, path: path})
    |> Repo.insert!()

    Repo.preload(task, :areas, force: true)
  end

  defp write(root, path, content) do
    absolute = Path.join(root, path)
    File.mkdir_p!(Path.dirname(absolute))
    File.write!(absolute, content)
  end

  # `Cost.Usage.to_record/3` needs :dispatch_id, but the dispatch is only created inside the
  # Transition's Multi, which replaces the placeholder.
  defp usage_record(model, reported_attrs) do
    {:ok, record} =
      CostUsage.to_record(model, struct(ReportedUsage, reported_attrs),
        dispatch_id: 0,
        turn: 1
      )

    record
  end

  defp count_usages(task_id) do
    Usage
    |> join(:inner, [u], d in Dispatch, on: d.id == u.dispatch_id)
    |> join(:inner, [u, d], c in Cycle, on: c.id == d.cycle_id)
    |> where([u, d, c], c.task_id == ^task_id)
    |> Repo.aggregate(:count)
  end

  defp await(condition, attempts \\ 100) do
    cond do
      condition.() ->
        :ok

      attempts <= 0 ->
        flunk("condition did not become true in time")

      true ->
        Process.sleep(10)
        await(condition, attempts - 1)
    end
  end

  describe "three agents in flight, killing one, and recovery after a crash" do
    test "the Registry confirms three in flight; killing one returns it to the queue with a " <>
           "reason, losing no usage and leaving no ownerless file; restart reconciles and reports" do
      root = git_root()
      project = project!(%{path: root})

      t_a = task!(project, %{title: "builds a.txt"}) |> area!("a.txt")
      t_b = task!(project, %{title: "builds b.txt"}) |> area!("b.txt")
      t_c = task!(project, %{title: "builds c.txt"}) |> area!("c.txt")

      # The round only starts with disjoint `areas` CHECKED. `max_builders: 3` is explicit:
      # the milestone proves the mechanism handles 3 in flight, not what the default is.
      steps = Exclusion.batch([t_a, t_b, t_c], max_builders: 3)
      assert length(steps) == 3
      assert Enum.all?(steps, &(&1.role == :builder))

      for task <- [t_a, t_b, t_c] do
        assert {:ok, _} = Transition.apply(task, :in_progress)
      end

      owner = self()
      returned = fn task_id, reason -> send(owner, {:returned, task_id, reason}) end

      # A and B: block until :go, then report the finished cycle.
      normal_work = fn task, _file ->
        fn ->
          receive do
            :go ->
              usage =
                usage_record("sonnet-5", %{
                  input_tokens: 3_000,
                  cache_read_tokens: 2_000,
                  output_tokens: 400,
                  duration_ms: 8_000
                })

              {:ok, _} =
                Transition.apply(task, :in_testing,
                  role: "builder",
                  report: "done",
                  dispatch: %{provider: "claude_cli", model: "sonnet-5", turns: 1},
                  usages: [usage]
                )
          end
        end
      end

      # C: writes PARTIAL work to its own area and hangs — it never reports.
      partial_work = fn ->
        receive do
          :go ->
            write(root, "c.txt", "partial work of #{t_c.code}")

            receive do
              :never_arrives -> :ok
            end
        end
      end

      {:ok, pid_a} =
        AgentSupervisor.start_agent(t_a.id, :builder, normal_work.(t_a, "a.txt"),
          on_crash: returned
        )

      {:ok, pid_b} =
        AgentSupervisor.start_agent(t_b.id, :builder, normal_work.(t_b, "b.txt"),
          on_crash: returned
        )

      {:ok, pid_c} =
        AgentSupervisor.start_agent(t_c.id, :builder, partial_work, on_crash: returned)

      # Three agents in flight, confirmed by the Registry (all still blocked on :go).
      in_flight = AgentSupervisor.list() |> Enum.map(& &1.task_id) |> MapSet.new()
      assert MapSet.new([t_a.id, t_b.id, t_c.id]) |> MapSet.subset?(in_flight)

      send(pid_a, :go)
      send(pid_b, :go)
      send(pid_c, :go)

      await(fn -> Repo.get!(Task, t_a.id).status == :in_testing end)
      await(fn -> Repo.get!(Task, t_b.id).status == :in_testing end)
      await(fn -> File.exists?(Path.join(root, "c.txt")) end)

      # C wrote its partial work and hangs — kill it for real.
      assert :ok = AgentSupervisor.stop_agent(t_c.id)

      # Killing C does not affect A and B.
      assert Repo.get!(Task, t_a.id).status == :in_testing
      assert Repo.get!(Task, t_b.id).status == :in_testing
      refute Process.alive?(pid_a)
      refute Process.alive?(pid_b)

      # The dead one returns to the queue, with a reason.
      assert_receive {:returned, dead_task_id, reason}, 1000
      assert dead_task_id == t_c.id
      assert reason != nil
      refute Process.alive?(pid_c)

      orphan_c = Repo.get!(Task, t_c.id)
      # `in_progress` is already dispatchable as :builder — no new transition needed.
      assert orphan_c.status == :in_progress
      assert Scheduler.role_by_status()[orphan_c.status] == :builder

      # No usage row was lost; C never reported, so nothing half-written for it.
      assert count_usages(t_a.id) == 1
      assert count_usages(t_b.id) == 1
      assert count_usages(t_c.id) == 0

      # The file C wrote stays inside ITS area, exclusive by construction.
      assert File.exists?(Path.join(root, "c.txt"))

      c_areas = orphan_c |> Repo.preload(:areas, force: true) |> Map.fetch!(:areas)
      assert Enum.map(c_areas, & &1.path) == ["c.txt"]

      {:ok, %{stdout: status_before_crash}} =
        git(root, ["status", "--porcelain", "--", "c.txt"])

      assert String.trim(status_before_crash) != ""

      # Restart: no live agent, the same state `Factory.Recovery.reconcile/1` sees at boot.
      task_to_reconcile = Repo.preload(orphan_c, [:areas, :project], force: true)
      report = Recovery.reconcile(alive: [], tasks: [task_to_reconcile])

      refute report.nothing_to_do?
      assert [finding] = report.orphans
      assert finding.task_id == t_c.id
      assert finding.status_found == :in_progress
      assert finding.status_after == :in_progress
      # C's partial work was committed on its behalf: no ownerless file.
      assert finding.commit != nil

      {:ok, %{stdout: commit_message}} = git(root, ["log", "-1", "--pretty=%s"])
      assert commit_message =~ t_c.code
      assert commit_message =~ "recovery"

      {:ok, %{stdout: status_after_recovery}} = git(root, ["status", "--porcelain"])
      assert String.trim(status_after_recovery) == ""

      # The cleanup ALWAYS reports, even with nothing to do.
      empty_report = Recovery.reconcile(alive: [], tasks: [])
      assert empty_report.nothing_to_do?
      assert empty_report.orphans == []
    end
  end

  describe "an injected quota error pauses the queues without cancelling enqueued work" do
    test "hit/2 pauses, keeps the job available and schedules the rearm; rearm/1 resumes" do
      project = project!(%{path: "C:/tmp/milestone-e5-quota"})

      task = task!(project, %{title: "waiting for the quota"})

      {:ok, job} = Oban.insert(Worker.new_job(task.id, :builder))

      name = :"quota_milestone_e5_#{unique()}"
      start_supervised!({Quota, name: name})

      refute Quota.hit?(name)

      :ok =
        Quota.hit(name, {:error, {:quota, DateTime.add(DateTime.utc_now(), 3600, :second)}})

      # The hit happened and the enqueued job was NOT touched — still `available`.
      assert Quota.hit?(name)
      assert Repo.get!(Oban.Job, job.id).state == "available"

      # The rearm is scheduled.
      state = Quota.state(name)
      assert state.hit?
      assert state.reopens_at != nil
      assert state.next_attempt_at != nil

      # Rearming resumes the queues without cancelling anything that was waiting.
      :ok = Quota.rearm(name)
      refute Quota.hit?(name)
      assert Repo.get!(Oban.Job, job.id).state == "available"
    end
  end
end
