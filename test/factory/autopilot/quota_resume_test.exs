defmodule Factory.Autopilot.QuotaResumeTest do
  @moduledoc """
  FAB-707.24, end to end and without spending: "when the limit comes back, does anything resume
  by itself?" The autopilot is on, the first dispatch hits the quota wall, and we follow the
  whole chain: pause -> sleep -> rearm -> the SAME job runs again -> the work goes on.

  `async: false`: the global `Factory.Quota` and the configured provider are shared state.
  """

  use Factory.DataCase, async: false
  use Oban.Testing, repo: Factory.Repo

  import Ecto.Query, only: [from: 2]

  alias Factory.Autopilot.Server
  alias Factory.Projects.Project
  alias Factory.Provider.Fake
  alias Factory.Queue.Worker
  alias Factory.Quota
  alias Factory.Tasks.Cycle
  alias Factory.Tasks.Task

  # The first call hits the wall; every later one answers. Counts in an Agent whose pid is in
  # the app env (the configured provider takes no parameters).
  defmodule WallThenOk do
    @moduledoc false
    @behaviour Factory.Provider

    @impl Factory.Provider
    def chat(_request, _opts) do
      calls = Application.fetch_env!(:factory, :wall_then_ok_calls)

      case Agent.get_and_update(calls, &{&1, &1 + 1}) do
        0 -> {:error, {:quota, Application.fetch_env!(:factory, :wall_then_ok_reopens)}}
        _ -> {:ok, Fake.response()}
      end
    end
  end

  # A job that snoozes once, to prove what Oban does with `max_attempts: 1` + `{:snooze, _}`.
  defmodule SnoozeOnce do
    @moduledoc false
    use Oban.Worker, queue: :probe, max_attempts: 1

    @impl Oban.Worker
    def perform(_job) do
      calls = Application.fetch_env!(:factory, :snooze_once_calls)

      case Agent.get_and_update(calls, &{&1, &1 + 1}) do
        0 -> {:snooze, 1}
        _ -> :ok
      end
    end
  end

  setup do
    project =
      %Project{}
      |> Project.changeset(%{
        name: "resume-#{System.unique_integer([:positive])}",
        path: "C:/tmp/resume"
      })
      |> Repo.insert!()

    directory = Path.join(System.tmp_dir!(), "resume-test-#{System.unique_integer([:positive])}")
    provider_before = Application.get_env(:factory, :provider)
    {:ok, calls} = Agent.start_link(fn -> 0 end)

    reopens_at = DateTime.utc_now() |> DateTime.add(3600, :second) |> DateTime.truncate(:second)

    Application.put_env(:factory, :provider, WallThenOk)
    Application.put_env(:factory, :wall_then_ok_calls, calls)
    Application.put_env(:factory, :wall_then_ok_reopens, reopens_at)

    on_exit(fn ->
      if Process.whereis(Factory.Quota), do: :ok = Quota.rearm(Factory.Quota)

      case provider_before do
        nil -> Application.delete_env(:factory, :provider)
        module -> Application.put_env(:factory, :provider, module)
      end

      Application.delete_env(:factory, :wall_then_ok_calls)
      Application.delete_env(:factory, :wall_then_ok_reopens)
      File.rm_rf(directory)
    end)

    %{project: project, directory: directory, reopens_at: reopens_at, calls: calls}
  end

  @tag :capture_log
  test "wall -> sleep -> rearm -> the same job runs again, nothing discarded or counted",
       %{project: project, directory: directory, reopens_at: reopens_at, calls: calls} do
    task =
      %Task{}
      |> Task.changeset(%{project_id: project.id, code: "T-900", title: "t", status: :ready})
      |> Repo.insert!()

    {:ok, hit_events} = start_event_probe([:factory, :quota, :hit])
    {:ok, rearm_events} = start_event_probe([:factory, :quota, :rearm])

    {:ok, pid} = Server.start_link(project_id: project.id, dir: directory, name: nil)
    {:ok, _} = Server.enable(pid, 50.0, 10)
    assert Repo.get!(Task, task.id).status == :in_progress

    # The dispatch itself (ready -> in_progress) counts the attempt; the wall must add none.
    attempts_at_dispatch = Repo.get!(Task, task.id).attempts

    # 1. The job hits the wall: snoozed, not judged.
    assert {:snooze, seconds} = perform_job(Worker, %{task_id: task.id, role: "builder"})
    assert seconds > 0
    :sys.get_state(pid)

    # 2. The system is asleep: quota hit (queues paused by it), pilot sleeping_until.
    assert %{hit?: true, reopens_at: ^reopens_at} = Quota.state(Factory.Quota)
    assert Agent.get(hit_events, & &1) == [reopens_at]
    public = Server.state(pid)
    assert public.enabled?
    assert public.stop_reason == nil
    assert public.sleeping_until == reopens_at

    # 3. The work was neither judged nor counted: same status, no attempt, no cycle.
    reloaded = Repo.get!(Task, task.id)
    assert reloaded.status == :in_progress
    assert reloaded.attempts == attempts_at_dispatch
    assert Repo.aggregate(from(c in Cycle, where: c.task_id == ^task.id), :count) == 0

    # 4. The limit comes back: the rearm reaches the pilot, which leaves the sleep by itself.
    :ok = Quota.rearm(Factory.Quota)
    :sys.get_state(pid)
    assert Agent.get(rearm_events, & &1) == [:rearmed]
    refute Quota.hit?(Factory.Quota)
    after_rearm = Server.state(pid)
    assert after_rearm.enabled?
    refute after_rearm.sleeping_until
    assert after_rearm.stop_reason == nil

    # 5. The snoozed job (same task, same role) runs again as Oban would and the work goes on.
    assert :ok = perform_job(Worker, %{task_id: task.id, role: "builder"})
    assert Agent.get(calls, & &1) >= 2
    assert Repo.get!(Task, task.id).status == :in_testing
    :sys.get_state(pid)
    assert Server.state(pid).enabled?
    assert Server.state(pid).stop_reason == nil
  end

  test "a snoozed job survives a paused queue with max_attempts: 1 and runs once it resumes" do
    name = :"oban_probe_#{System.unique_integer([:positive])}"
    {:ok, calls} = Agent.start_link(fn -> 0 end)
    Application.put_env(:factory, :snooze_once_calls, calls)
    on_exit(fn -> Application.delete_env(:factory, :snooze_once_calls) end)

    {:ok, _} =
      start_supervised(
        {Oban,
         name: name,
         repo: Repo,
         testing: :disabled,
         notifier: Oban.Notifiers.PG,
         peer: Oban.Peers.Global,
         plugins: [],
         shutdown_grace_period: 0,
         queues: [probe: 1]},
        restart: :temporary
      )

    {:ok, job} = Oban.insert(name, SnoozeOnce.new(%{}))
    wait_until(fn -> Repo.get!(Oban.Job, job.id).state == "scheduled" end)

    # The wall: queues paused while the job waits for its snooze to expire.
    :ok = Oban.pause_queue(name, queue: :probe)
    Process.sleep(1_500)
    assert Repo.get!(Oban.Job, job.id).state in ["scheduled", "available"]

    :ok = Oban.resume_queue(name, queue: :probe)
    wait_until(fn -> Repo.get!(Oban.Job, job.id).state == "completed" end)
    assert Agent.get(calls, & &1) == 2
    :ok = stop_supervised(name)
  end

  defp wait_until(fun, tries \\ 100) do
    cond do
      fun.() ->
        :ok

      tries == 0 ->
        flunk("condition never became true")

      true ->
        Process.sleep(50)
        wait_until(fun, tries - 1)
    end
  end

  # An Agent collecting what the quota events carry.
  defp start_event_probe(event) do
    {:ok, agent} = Agent.start_link(fn -> [] end)
    id = {__MODULE__, make_ref()}

    :telemetry.attach(
      id,
      event,
      fn _event, _measurements, metadata, _config ->
        Agent.update(agent, &(&1 ++ [Map.get(metadata, :reopens_at, :rearmed)]))
      end,
      nil
    )

    on_exit(fn -> :telemetry.detach(id) end)
    {:ok, agent}
  end
end
