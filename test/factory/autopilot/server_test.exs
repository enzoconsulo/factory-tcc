defmodule Factory.Autopilot.ServerTest do
  @moduledoc """
  The end of a round starts the next one when the decision says continue, the round is built
  by the same path from both entry points, and the state survives a restart.

  `async: false`: the server queries the `Repo` from its own process, which needs the
  sandbox's shared mode.
  """

  use Factory.DataCase, async: false
  use Oban.Testing, repo: Factory.Repo

  import Ecto.Query, only: [from: 2]

  alias Factory.Autopilot.Server
  alias Factory.Projects.Project
  alias Factory.Quota
  alias Factory.Tasks.Area
  alias Factory.Tasks.Task

  # How long "a heartbeat takes out a task that left in_progress" waits for each round
  # (`reconcile_ms: 30`; `retry_ms: 60_000` is the only other wake-up): measured on Windows over 26
  # runs of the three R-CI11 tests (12 repeats each, with `mix test test/factory/queue` and then
  # also `test/factory/autopilot test/factory/publishing` running beside them in the same
  # partition), the first round came 16-392 ms after `enable/3` and the heartbeat's 37-288 ms after
  # the task left in_progress, past ExUnit's 100 ms default. 3x the worst.
  @heartbeat_ms 1_200

  # Quota-wall provider double: returns the exact signal ClaudeCLI and MessagesAPI return on
  # a real hit. It is the CONFIGURED provider because the queue job takes none by parameter.
  defmodule WallProvider do
    @moduledoc false
    @behaviour Factory.Provider

    @impl Factory.Provider
    def chat(_request, _opts),
      do: {:error, {:quota, Application.fetch_env!(:factory, :test_reopens_at_wall)}}
  end

  setup do
    project =
      %Project{}
      |> Project.changeset(%{
        name: "autopilot-#{System.unique_integer([:positive])}",
        path: "C:/tmp/autopilot"
      })
      |> Repo.insert!()

    directory =
      Path.join(System.tmp_dir!(), "autopilot-test-#{System.unique_integer([:positive])}")

    on_exit(fn -> File.rm_rf!(directory) end)

    %{project: project, directory: directory}
  end

  defp task!(project, attrs) do
    defaults = %{
      project_id: project.id,
      code: "T-#{100 + System.unique_integer([:positive])}",
      title: "a task"
    }

    %Task{}
    |> Task.changeset(Map.merge(defaults, attrs))
    |> Repo.insert!()
  end

  defp autopilot!(project, directory, opts \\ []) do
    defaults = [project_id: project.id, dir: directory, name: nil]
    {:ok, pid} = Server.start_link(Keyword.merge(defaults, opts))
    pid
  end

  defp area!(task, path) do
    %Area{}
    |> Area.changeset(%{task_id: task.id, path: path})
    |> Repo.insert!()
  end

  # A ready task with its own area, so batches of these are disjoint.
  defp ready!(project, n, attrs \\ %{}) do
    task = task!(project, Map.merge(%{status: :ready, code: "T-7#{n}"}, attrs))
    area!(task, "lib/batch_#{n}.ex")
    task
  end

  defp finish!(task), do: task |> Task.changeset(%{status: :done}) |> Repo.update!()

  describe "build_round/2 — the same path as the Work button" do
    test "dispatches the ready task to in_progress through Factory.Queue.Worker",
         %{project: project} do
      task = task!(project, %{status: :ready})

      assert {:ok, [moved]} = Server.build_round(project.id)
      assert moved.id == task.id
      assert moved.status == :in_progress
      assert Repo.get!(Task, task.id).status == :in_progress

      assert_enqueued(
        worker: Factory.Queue.Worker,
        args: %{task_id: task.id, role: "builder"}
      )
    end

    # FAB-407.4: the gate must be what holds the task back. `build_round/1` swallows the
    # gate's error into `:no_work`, so the proof is on the task and the queue: the ready task
    # of a project awaiting approval stays `ready` and no job is enqueued. Removing the
    # `ensure_plannable` guard makes this test fail.
    for state <- ["awaiting_approval", "in_progress"] do
      test "a ready task of a project #{state} is not dispatched", %{project: project} do
        task = task!(project, %{status: :ready})
        project |> Project.changeset(%{conception_state: unquote(state)}) |> Repo.update!()

        assert Server.build_round(project.id) == :no_work
        assert Repo.get!(Task, task.id).status == :ready
        refute_enqueued(worker: Factory.Queue.Worker)

        project |> Project.changeset(%{conception_state: "approved"}) |> Repo.update!()
        assert {:ok, [moved]} = Server.build_round(project.id)
        assert moved.id == task.id
        assert moved.status == :in_progress
      end
    end

    test "without a ready task, returns :no_work", %{project: project} do
      task!(project, %{status: :backlog})

      assert Server.build_round(project.id) == :no_work
    end

    test "two ready tasks with overlapping areas: only the first (priority, then code) goes",
         %{project: project} do
      _first = task!(project, %{status: :ready, code: "T-200", priority: :high})
      second = task!(project, %{status: :ready, code: "T-201", priority: :low})

      assert {:ok, [moved]} = Server.build_round(project.id)
      assert moved.code == "T-200"
      assert Repo.get!(Task, second.id).status == :ready
    end
  end

  describe "build_round/2 dispatches the whole parallel batch (FAB-407.5)" do
    test "two ready tasks with disjoint areas: both go, each with a builder job",
         %{project: project} do
      a = ready!(project, 10)
      b = ready!(project, 11)

      assert {:ok, tasks} = Server.build_round(project.id)
      assert Enum.sort(Enum.map(tasks, & &1.id)) == Enum.sort([a.id, b.id])

      for t <- [a, b] do
        assert Repo.get!(Task, t.id).status == :in_progress
        assert_enqueued(worker: Factory.Queue.Worker, args: %{task_id: t.id, role: "builder"})
      end
    end

    test "areas that cross: only one goes", %{project: project} do
      project |> task!(%{status: :ready, code: "T-720"}) |> area!("lib/same.ex")
      project |> task!(%{status: :ready, code: "T-721"}) |> area!("lib/same.ex")

      assert {:ok, [_one]} = Server.build_round(project.id)
    end

    test "four disjoint tasks: :limit 1 sends one, then the cap (3) leaves room for 2",
         %{project: p} do
      for n <- 30..33, do: ready!(p, n)

      assert {:ok, [_]} = Server.build_round(p.id, limit: 1)
      assert {:ok, tasks} = Server.build_round(p.id)
      assert length(tasks) == 2
    end

    test "four disjoint tasks without :limit: 3 (the default cap)", %{project: p} do
      for n <- 40..43, do: ready!(p, n)

      assert {:ok, tasks} = Server.build_round(p.id)
      assert length(tasks) == 3
    end

    test "one already in progress counts toward the cap: only 2 of 3 ready go", %{project: p} do
      p |> task!(%{status: :in_progress, code: "T-750"}) |> area!("lib/busy.ex")
      for n <- 51..53, do: ready!(p, n)

      assert {:ok, tasks} = Server.build_round(p.id)
      assert length(tasks) == 2
    end

    test "two running tasks with the same areas do not crash the round; no overlapping ready goes",
         %{project: p} do
      p |> task!(%{status: :in_progress, code: "T-760"}) |> area!("lib/twin.ex")
      p |> task!(%{status: :in_progress, code: "T-761"}) |> area!("lib/twin.ex")
      p |> task!(%{status: :ready, code: "T-762"}) |> area!("lib/twin.ex")
      ready!(p, 63)

      assert {:ok, [launched]} = Server.build_round(p.id)
      assert launched.code == "T-763"
    end

    test "nothing dispatchable: :no_work", %{project: project} do
      assert Server.build_round(project.id, limit: 2) == :no_work
    end
  end

  describe "the server follows a SET in flight (FAB-407.5)" do
    test "enabling takes the whole batch; one stop frees only its own slot and refills it",
         %{project: project, directory: directory} do
      a = ready!(project, 60)
      b = ready!(project, 61)

      pid = autopilot!(project, directory)
      {:ok, _} = Server.enable(pid, 50.0, 10)
      assert :sys.get_state(pid).in_flight == MapSet.new([a.id, b.id])

      c = ready!(project, 62)
      finish!(a)

      Factory.Events.dispatch_stop(%{
        task_id: a.id,
        outcome: :end_turn,
        turns: 1,
        spent_usd: 0.1
      })

      state = :sys.get_state(pid)
      assert Server.state(pid).rounds_done == 1
      assert state.in_flight == MapSet.new([b.id, c.id])
      assert Repo.get!(Task, c.id).status == :in_progress
    end

    test "max_rounds counts what is in flight: 2 of 3 ready", %{
      project: project,
      directory: directory
    } do
      for n <- 70..72, do: ready!(project, n)

      pid = autopilot!(project, directory)
      {:ok, _} = Server.enable(pid, 50.0, 2)

      assert MapSet.size(:sys.get_state(pid).in_flight) == 2
      assert Repo.aggregate(from(t in Task, where: t.status == :in_progress), :count) == 2
    end

    test "budget: the cap fits one estimate; with it in flight the decision holds, then stops",
         %{project: project, directory: directory} do
      ready!(project, 80)
      ready!(project, 81)

      pid = autopilot!(project, directory)
      {:ok, public} = Server.enable(pid, 0.5, 10)
      assert public.enabled?
      assert MapSet.size(:sys.get_state(pid).in_flight) == 1
      first = Repo.one!(from(t in Task, where: t.status == :in_progress))

      send(pid, :retry)
      held = Server.state(pid)
      assert held.enabled?
      refute held.stop_reason
      assert MapSet.size(:sys.get_state(pid).in_flight) == 1

      finish!(first)

      Factory.Events.dispatch_stop(%{
        task_id: first.id,
        outcome: :end_turn,
        turns: 1,
        spent_usd: 0.3
      })

      done = Server.state(pid)
      refute done.enabled?
      assert done.stop_reason == :budget
    end

    test "persists in_flight as a list and reads the old in_flight_task_id", %{
      project: project,
      directory: directory
    } do
      a = ready!(project, 90)
      b = ready!(project, 91)

      pid = autopilot!(project, directory)
      {:ok, _} = Server.enable(pid, 50.0, 10)

      saved = directory |> Path.join("#{project.id}.json") |> File.read!() |> Jason.decode!()
      assert Enum.sort(saved["in_flight"]) == Enum.sort([a.id, b.id])
      refute Map.has_key?(saved, "in_flight_task_id")
      GenServer.stop(pid)

      # Restart with `a` out of in_progress: it leaves the set, `b` stays.
      finish!(a)
      pid2 = autopilot!(project, directory)
      assert :sys.get_state(pid2).in_flight == MapSet.new([b.id])
      GenServer.stop(pid2)

      old = %{
        "enabled?" => true,
        "spend_cap" => 50.0,
        "max_rounds" => 10,
        "in_flight_task_id" => b.id
      }

      File.write!(Path.join(directory, "#{project.id}.json"), Jason.encode!(old))
      pid3 = autopilot!(project, directory)
      assert :sys.get_state(pid3).in_flight == MapSet.new([b.id])
    end

    test "W6: the spend of a task of ANOTHER project does not enter task_spend", %{
      project: project,
      directory: directory
    } do
      ready!(project, 95)

      other =
        %Project{}
        |> Project.changeset(%{
          name: "w6-#{System.unique_integer([:positive])}",
          path: "C:/tmp/w6"
        })
        |> Repo.insert!()

      foreign = task!(other, %{status: :in_progress, code: "T-796"})

      pid = autopilot!(project, directory)
      {:ok, _} = Server.enable(pid, 50.0, 10)

      Factory.Events.dispatch_stop(%{
        task_id: foreign.id,
        outcome: :end_turn,
        turns: 1,
        spent_usd: 9.0
      })

      assert :sys.get_state(pid).task_spend == %{}
    end

    @tag :capture_log
    test "W8: a build_round that fails schedules a new attempt instead of freezing", %{
      project: project,
      directory: directory
    } do
      ready!(project, 97)
      test_pid = self()

      build_fun = fn _id, _opts ->
        send(test_pid, :built)
        {:error, :boom}
      end

      pid = autopilot!(project, directory, build_fun: build_fun, retry_ms: 20)
      {:ok, public} = Server.enable(pid, 50.0, 10)

      assert public.enabled?
      assert_receive :built
      assert_receive :built, 500
    end
  end

  describe "the autopilot and the button call the SAME path" do
    test "dispatching manually (build_round/2) and through the enabled autopilot has the same effect",
         %{project: project, directory: directory} do
      manual = task!(project, %{status: :ready, code: "T-300"})
      automatic = task!(project, %{status: :ready, code: "T-999", priority: :low})
      # Disjoint areas, so the mutex lets both go and the test compares the paths.
      area!(manual, "lib/one.ex")
      area!(automatic, "lib/two.ex")

      # "Click the button": call build_round/2 directly, no autopilot running.
      assert {:ok, [%{status: :in_progress}]} = Server.build_round(project.id, limit: 1)
      assert Repo.get!(Task, manual.id).status == :in_progress

      assert_enqueued(
        worker: Factory.Queue.Worker,
        args: %{task_id: manual.id, role: "builder"}
      )

      # The enabled autopilot starts the next round by the SAME path.
      pid = autopilot!(project, directory)
      assert {:ok, public} = Server.enable(pid, 50.0, 10)
      assert public.enabled?

      assert Repo.get!(Task, automatic.id).status == :in_progress

      assert_enqueued(
        worker: Factory.Queue.Worker,
        args: %{task_id: automatic.id, role: "builder"}
      )
    end
  end

  describe "enable/3" do
    test "refuses without both brakes, delegating to Factory.Autopilot.Decision.enable/2", %{
      project: project,
      directory: directory
    } do
      pid = autopilot!(project, directory)

      assert {:error, [:no_spend_cap, :no_max_rounds]} = Server.enable(pid, nil, nil)
      refute Server.state(pid).enabled?
    end

    test "with no ready task, enables and immediately stops with :no_ready_task", %{
      project: project,
      directory: directory
    } do
      pid = autopilot!(project, directory)

      assert {:ok, public} = Server.enable(pid, 50.0, 10)
      refute public.enabled?
      assert public.stop_reason == :no_ready_task
    end
  end

  describe "the end of a round consults the decision and starts the next when it says continue" do
    test "round_finished/2 with finished?: true and another ready task starts the next", %{
      project: project,
      directory: directory
    } do
      first = task!(project, %{status: :ready, code: "T-400"})
      second = task!(project, %{status: :backlog, code: "T-401"})

      pid = autopilot!(project, directory)
      {:ok, _} = Server.enable(pid, 50.0, 10)
      assert Repo.get!(Task, first.id).status == :in_progress

      # The second becomes ready during the first's round; the first leaves `in_progress`.
      second |> Task.changeset(%{status: :ready}) |> Repo.update!()
      finish!(first)

      public = Server.round_finished(pid, %{finished?: true, spent: 3.5})

      assert public.enabled?
      assert public.rounds_done == 1
      assert public.rounds_without_progress == 0
      assert_in_delta public.total_spent, 3.5, 0.0001
      assert Repo.get!(Task, second.id).status == :in_progress
    end

    test "two consecutive rounds without finishing stop the autopilot (stalled)", %{
      project: project,
      directory: directory
    } do
      task!(project, %{status: :ready, code: "T-410"})
      task!(project, %{status: :ready, code: "T-411"})
      task!(project, %{status: :ready, code: "T-412"})

      pid = autopilot!(project, directory)
      {:ok, _} = Server.enable(pid, 50.0, 10)

      Server.round_finished(pid, %{finished?: false})
      public = Server.round_finished(pid, %{finished?: false})

      refute public.enabled?
      assert public.stop_reason == :stalled
    end

    test "with no ready task left, stops with :no_ready_task instead of continuing", %{
      project: project,
      directory: directory
    } do
      task = task!(project, %{status: :ready, code: "T-420"})

      pid = autopilot!(project, directory)
      {:ok, _} = Server.enable(pid, 50.0, 10)

      # As in production, the worker transitions the task before emitting the stop event.
      finish!(task)

      public = Server.round_finished(pid, %{finished?: true})

      refute public.enabled?
      assert public.stop_reason == :no_ready_task
    end

    test "the [:factory, :dispatch, :stop] event of the in-flight task also starts the next round",
         %{project: project, directory: directory} do
      first = task!(project, %{status: :ready, code: "T-430"})
      second = task!(project, %{status: :ready, code: "T-431", priority: :low})

      pid = autopilot!(project, directory)
      {:ok, _} = Server.enable(pid, 50.0, 10)
      assert Repo.get!(Task, first.id).status == :in_progress
      finish!(first)

      Factory.Events.dispatch_stop(%{
        task_id: first.id,
        outcome: :end_turn,
        turns: 3,
        spent_usd: 1.2
      })

      # The event arrives by message; wait for it to be processed.
      :sys.get_state(pid)

      assert Repo.get!(Task, second.id).status == :in_progress
      public = Server.state(pid)
      assert public.rounds_done == 1
      assert_in_delta public.total_spent, 1.2, 0.0001
    end

    test "a dispatch_stop event of ANOTHER task is ignored", %{
      project: project,
      directory: directory
    } do
      task!(project, %{status: :ready, code: "T-440"})

      pid = autopilot!(project, directory)
      {:ok, _} = Server.enable(pid, 50.0, 10)

      Factory.Events.dispatch_stop(%{
        task_id: -1,
        outcome: :end_turn,
        turns: 1,
        spent_usd: 9.0
      })

      :sys.get_state(pid)

      public = Server.state(pid)
      assert public.rounds_done == 0
    end
  end

  describe "the autopilot sees rework the queue re-enqueues on its own" do
    test "an in_progress task with the rest in backlog: enabled does not stop for lack of work",
         %{project: project, directory: directory} do
      task!(project, %{status: :in_progress, code: "T-560"})
      task!(project, %{status: :backlog, code: "T-561"})

      pid = autopilot!(project, directory)
      {:ok, public} = Server.enable(pid, 50.0, 10)

      assert public.enabled?
      refute public.stop_reason
    end

    test "with only backlog, blocked and done: enabled stops with :no_ready_task", %{
      project: project,
      directory: directory
    } do
      # The backlog task waits for a blocked one: a free backlog task is promoted (FAB-704.5).
      blocked = task!(project, %{status: :blocked, code: "T-563"})
      waiting = task!(project, %{status: :backlog, code: "T-562"})

      Repo.insert!(%Factory.Tasks.Dependency{task_id: waiting.id, depends_on_id: blocked.id})
      task!(project, %{status: :done, code: "T-564"})

      pid = autopilot!(project, directory)
      {:ok, public} = Server.enable(pid, 50.0, 10)

      refute public.enabled?
      assert public.stop_reason == :no_ready_task
    end
  end

  describe "the spend of ANY dispatch of the project hits the cap, not only the autopilot's own" do
    test "a dispatch_stop of another task of the SAME project adds to total_spent", %{
      project: project,
      directory: directory
    } do
      rework = task!(project, %{status: :in_progress, code: "T-570"})
      task!(project, %{status: :backlog, code: "T-571"})

      pid = autopilot!(project, directory)
      {:ok, initial} = Server.enable(pid, 50.0, 10)
      assert initial.enabled?
      refute initial.stop_reason

      Factory.Events.dispatch_stop(%{
        task_id: rework.id,
        outcome: :end_turn,
        turns: 2,
        spent_usd: 4.25
      })

      :sys.get_state(pid)

      public = Server.state(pid)
      assert_in_delta public.total_spent, 4.25, 0.0001
      assert public.rounds_done == 0
    end

    test "a dispatch_stop of a task of ANOTHER project adds nothing", %{
      project: project,
      directory: directory
    } do
      task!(project, %{status: :ready, code: "T-572"})

      other_project =
        %Project{}
        |> Project.changeset(%{
          name: "other-project-#{System.unique_integer([:positive])}",
          path: "C:/tmp/other-project"
        })
        |> Repo.insert!()

      other_task = task!(other_project, %{status: :in_progress, code: "T-573"})

      pid = autopilot!(project, directory)
      {:ok, _} = Server.enable(pid, 50.0, 10)

      Factory.Events.dispatch_stop(%{
        task_id: other_task.id,
        outcome: :end_turn,
        turns: 1,
        spent_usd: 99.0
      })

      :sys.get_state(pid)

      public = Server.state(pid)
      assert_in_delta public.total_spent, 0.0, 0.0001
    end
  end

  describe "a quota wall does not count as a round without progress" do
    test "wall + empty round + wall does not lead to {:stop, :stalled}", %{
      project: project,
      directory: directory
    } do
      task!(project, %{status: :ready, code: "T-540"})
      task!(project, %{status: :ready, code: "T-541"})
      task!(project, %{status: :ready, code: "T-542"})

      pid = autopilot!(project, directory)
      {:ok, initial} = Server.enable(pid, 50.0, 10)
      assert initial.enabled?

      after_wall_1 = Server.round_finished(pid, %{wall?: true})
      assert after_wall_1.enabled?
      assert after_wall_1.rounds_without_progress == 0

      after_failure = Server.round_finished(pid, %{finished?: false})
      assert after_failure.enabled?
      assert after_failure.rounds_without_progress == 1

      after_wall_2 = Server.round_finished(pid, %{wall?: true})

      assert after_wall_2.enabled?
      refute after_wall_2.stop_reason
      assert after_wall_2.rounds_without_progress == 1
    end

    test "a [:factory, :dispatch, :stop] event with outcome {:wall, reason} does not increment either",
         %{project: project, directory: directory} do
      first = task!(project, %{status: :ready, code: "T-545"})
      task!(project, %{status: :ready, code: "T-546"})

      pid = autopilot!(project, directory)
      {:ok, _} = Server.enable(pid, 50.0, 10)
      assert Repo.get!(Task, first.id).status == :in_progress

      Factory.Events.dispatch_stop(%{
        task_id: first.id,
        outcome: {:wall, {:quota, DateTime.add(DateTime.utc_now(), 3600, :second)}},
        turns: 0,
        spent_usd: 0.0
      })

      :sys.get_state(pid)

      public = Server.state(pid)
      assert public.rounds_without_progress == 0
    end
  end

  describe "a free slot is refilled on the transition that freed it (FAB-704.4)" do
    alias Factory.Tasks.Transition

    # An autopilot with ONE task in flight and a spy builder: the first call takes `x`, the rest
    # find nothing. Returns the pid once the first round is in.
    defp with_one_in_flight!(project, directory) do
      test_pid = self()
      x = task!(project, %{status: :in_progress, code: "T-980"})
      {:ok, agent} = Agent.start_link(fn -> 0 end)

      build_fun = fn _id, _opts ->
        send(test_pid, :built)

        case Agent.get_and_update(agent, &{&1, &1 + 1}) do
          0 -> {:ok, [x]}
          _ -> :no_work
        end
      end

      pid =
        autopilot!(project, directory,
          build_fun: build_fun,
          retry_ms: 60_000,
          reconcile_ms: 60_000
        )

      {:ok, _} = Server.enable(pid, 50.0, 10)
      assert_receive :built
      assert :sys.get_state(pid).in_flight == MapSet.new([x.id])
      pid
    end

    test "a task of the project becoming ready re-decides once", %{
      project: project,
      directory: directory
    } do
      _pid = with_one_in_flight!(project, directory)
      task = task!(project, %{status: :backlog})

      assert {:ok, _} = Transition.apply(task, :ready)

      assert_receive :built
      refute_receive :built, 100
    end

    test "a burst of five transitions costs one round", %{project: project, directory: directory} do
      pid = with_one_in_flight!(project, directory)
      tasks = for _ <- 1..5, do: task!(project, %{status: :backlog})

      :sys.suspend(pid)
      for task <- tasks, do: {:ok, _} = Transition.apply(task, :ready)
      :sys.resume(pid)

      assert_receive :built
      refute_receive :built, 150
    end

    test "a transition of another project wakes nobody", %{project: project, directory: directory} do
      pid = with_one_in_flight!(project, directory)

      other =
        %Project{}
        |> Project.changeset(%{
          name: "other-#{System.unique_integer([:positive])}",
          path: "C:/tmp/o"
        })
        |> Repo.insert!()

      assert {:ok, _} = other |> task!(%{status: :backlog}) |> Transition.apply(:ready)

      :sys.get_state(pid)
      refute_receive :built, 100
    end

    test "a task becoming done does not re-decide: its dependents are not promoted yet", %{
      project: project,
      directory: directory
    } do
      _pid = with_one_in_flight!(project, directory)
      task = task!(project, %{status: :in_review})

      assert {:ok, _} = Transition.apply(task, :done)

      refute_receive :built, 150
    end

    test "a sleeping or disabled autopilot ignores the transition", %{
      project: project,
      directory: directory
    } do
      pid = with_one_in_flight!(project, directory)

      :sys.replace_state(pid, &%{&1 | sleeping_until: DateTime.add(DateTime.utc_now(), 3600)})
      assert {:ok, _} = project |> task!(%{status: :backlog}) |> Transition.apply(:ready)
      :sys.get_state(pid)
      refute_receive :built, 100

      :sys.replace_state(pid, &%{&1 | sleeping_until: nil, enabled?: false})
      assert {:ok, _} = project |> task!(%{status: :backlog}) |> Transition.apply(:ready)
      :sys.get_state(pid)
      refute_receive :built, 100
    end
  end

  describe "the in-flight set does not depend on never losing an event (FAB-704.3)" do
    test "a heartbeat takes out a task that left in_progress without an event and decides again",
         %{project: project, directory: directory} do
      task = task!(project, %{status: :in_progress, code: "T-960"})
      test_pid = self()
      {:ok, agent} = Agent.start_link(fn -> 0 end)

      build_fun = fn _id, _opts ->
        send(test_pid, :built)

        case Agent.get_and_update(agent, &{&1, &1 + 1}) do
          0 -> {:ok, [task]}
          _ -> :no_work
        end
      end

      pid =
        autopilot!(project, directory, build_fun: build_fun, retry_ms: 60_000, reconcile_ms: 30)

      {:ok, _} = Server.enable(pid, 50.0, 10)
      assert_receive :built, @heartbeat_ms
      assert :sys.get_state(pid).in_flight == MapSet.new([task.id])

      task |> Task.changeset(%{status: :in_testing}) |> Repo.update!()

      assert_receive :built, @heartbeat_ms
      assert :sys.get_state(pid).in_flight == MapSet.new()
      assert Server.state(pid).rounds_done == 1
    end

    test "a heartbeat gives an in_progress task without a job its job back", %{
      project: project,
      directory: directory
    } do
      task = task!(project, %{status: :in_progress, code: "T-961"})
      refute_enqueued(worker: Factory.Queue.Worker, args: %{task_id: task.id})

      pid =
        autopilot!(project, directory,
          build_fun: fn _id, _opts -> {:ok, [task]} end,
          retry_ms: 60_000,
          reconcile_ms: 30
        )

      {:ok, _} = Server.enable(pid, 50.0, 10)
      assert :sys.get_state(pid).in_flight == MapSet.new([task.id])

      Enum.find(1..100, fn _ ->
        Process.sleep(20)
        :sys.get_state(pid)
        [] != all_enqueued(worker: Factory.Queue.Worker, args: %{task_id: task.id})
      end)

      assert_enqueued(worker: Factory.Queue.Worker, args: %{task_id: task.id, role: "builder"})
      assert :sys.get_state(pid).in_flight == MapSet.new([task.id])
    end

    test "a wall keeps its task in the set and counts no round; the real end counts one", %{
      project: project,
      directory: directory
    } do
      tasks = for n <- 62..64, do: ready!(project, n)
      [a | _] = tasks

      pid = autopilot!(project, directory)
      {:ok, _} = Server.enable(pid, 50.0, 10)
      assert MapSet.size(:sys.get_state(pid).in_flight) == 3

      Factory.Events.dispatch_stop(%{
        task_id: a.id,
        outcome: {:wall, {:quota, DateTime.add(DateTime.utc_now(), 3600, :second)}},
        turns: 0,
        spent_usd: 0.2
      })

      state = :sys.get_state(pid)
      assert MapSet.size(state.in_flight) == 3
      assert state.rounds_done == 0
      assert_in_delta state.total_spent, 0.2, 1.0e-9

      finish!(a)

      Factory.Events.dispatch_stop(%{task_id: a.id, outcome: :end_turn, turns: 1, spent_usd: 0.1})

      state = :sys.get_state(pid)
      refute MapSet.member?(state.in_flight, a.id)
      assert state.rounds_done == 1
    end

    @tag :capture_log
    test "three build_round errors in a row stop the autopilot; a :no_work in between resets",
         %{project: project, directory: directory} do
      ready!(project, 65)
      {:ok, agent} = Agent.start_link(fn -> [:boom, :boom, :no_work, :boom, :boom, :boom] end)

      build_fun = fn _id, _opts ->
        Agent.get_and_update(agent, fn
          [:no_work | rest] -> {:no_work, rest}
          [:boom | rest] -> {{:error, :boom}, rest}
          [] -> {{:error, :boom}, []}
        end)
      end

      pid = autopilot!(project, directory, build_fun: build_fun, retry_ms: 10)
      {:ok, _} = Server.enable(pid, 50.0, 10)

      public = wait_until_stopped(pid)
      assert public.stop_reason == :failure
      assert public.stop_detail =~ "boom"
      assert Agent.get(agent, & &1) == []
    end

    defp wait_until_stopped(pid, tries \\ 100) do
      public = Server.state(pid)

      cond do
        not public.enabled? -> public
        tries == 0 -> flunk("autopilot never stopped")
        true -> Process.sleep(20) && wait_until_stopped(pid, tries - 1)
      end
    end
  end

  describe "disabling does not cut the round in flight" do
    test "disable only changes enabled?; the end of the in-flight round finds enabled?: false", %{
      project: project,
      directory: directory
    } do
      task!(project, %{status: :ready, code: "T-450"})

      pid = autopilot!(project, directory)
      {:ok, _} = Server.enable(pid, 50.0, 10)

      :ok = Server.disable(pid)
      refute Server.state(pid).enabled?

      public = Server.round_finished(pid, %{finished?: true})
      refute public.enabled?
      assert public.stop_reason == :disabled
    end
  end

  describe "a task whose agent died does not stay without a job (FAB-505.1)" do
    # What `{:dead, _}` leaves behind: the task `in_progress` and no job for it.
    test "build_round/2 puts the builder job of an orphaned in_progress task back", %{
      project: project
    } do
      task = task!(project, %{status: :in_progress, code: "T-950"})
      refute_enqueued(worker: Factory.Queue.Worker, args: %{task_id: task.id})

      assert Server.build_round(project.id) == :no_work

      assert_enqueued(worker: Factory.Queue.Worker, args: %{task_id: task.id, role: "builder"})
      assert Repo.get!(Task, task.id).status == :in_progress
    end
  end

  describe "replanning, task spend and wall attempts survive a restart (FAB-505.1)" do
    test "they are persisted and reloaded, task_spend with integer keys", %{
      project: project,
      directory: directory
    } do
      task = task!(project, %{status: :in_progress, code: "T-960"})
      other = task!(project, %{status: :backlog, code: "T-961"})

      pid = autopilot!(project, directory, build_fun: fn _id, _opts -> {:ok, [task]} end)
      {:ok, _} = Server.enable(pid, 50.0, 10)

      send(
        pid,
        {:factory, [:factory, :task, :replan], %{},
         %{project_id: project.id, task_id: other.id, phase: :requested}}
      )

      send(
        pid,
        {:factory, [:factory, :dispatch, :stop], %{},
         %{task_id: task.id, outcome: :end_turn, spent_usd: 1.25}}
      )

      _ = Server.state(pid)
      GenServer.stop(pid)

      data = directory |> Path.join("#{project.id}.json") |> File.read!() |> Jason.decode!()
      assert data["replanning"] == [other.id]
      assert data["task_spend"] == %{"#{task.id}" => 1.25}
      assert Map.has_key?(data, "wall_attempts")

      reloaded = :sys.get_state(autopilot!(project, directory))
      assert reloaded.replanning == [other.id]
      assert reloaded.task_spend == %{task.id => 1.25}
    end

    test "wall_attempts is reloaded", %{project: project, directory: directory} do
      File.mkdir_p!(directory)

      File.write!(
        Path.join(directory, "#{project.id}.json"),
        Jason.encode!(%{"enabled?" => false, "wall_attempts" => 3})
      )

      assert :sys.get_state(autopilot!(project, directory)).wall_attempts == 3
    end
  end

  describe "the state survives an application restart" do
    test "a new process with the same project_id and directory reloads what was persisted",
         %{project: project, directory: directory} do
      task!(project, %{status: :ready, code: "T-460"})
      task!(project, %{status: :backlog, code: "T-461"})

      pid = autopilot!(project, directory)
      {:ok, before} = Server.enable(pid, 42.0, 7)
      _ = Server.round_finished(pid, %{finished?: true, spent: 2.0})

      GenServer.stop(pid)

      after_pid = autopilot!(project, directory)
      after_state = Server.state(after_pid)

      assert after_state.spend_cap == before.spend_cap
      assert after_state.max_rounds == before.max_rounds
      assert after_state.rounds_done == 1
      assert_in_delta after_state.total_spent, 2.0, 0.0001
    end

    test "with a round genuinely IN FLIGHT (task still in_progress), the new process does not stop claiming no ready task",
         %{project: project, directory: directory} do
      task = task!(project, %{status: :ready, code: "T-470"})

      pid = autopilot!(project, directory)
      {:ok, _} = Server.enable(pid, 50.0, 10)
      assert Repo.get!(Task, task.id).status == :in_progress

      GenServer.stop(pid)

      after_pid = autopilot!(project, directory)
      after_state = Server.state(after_pid)

      assert after_state.enabled?
      refute after_state.stop_reason
      assert Repo.get!(Task, task.id).status == :in_progress
    end

    test "if the in-flight round ended while the process was down, the restart evaluates normally and dispatches the next",
         %{project: project, directory: directory} do
      first = task!(project, %{status: :ready, code: "T-480"})
      second = task!(project, %{status: :ready, code: "T-481", priority: :low})

      pid = autopilot!(project, directory)
      {:ok, _} = Server.enable(pid, 50.0, 10)
      assert Repo.get!(Task, first.id).status == :in_progress

      GenServer.stop(pid)

      # While the process was down, the verifier finished the in-flight task.
      finish!(first)

      after_pid = autopilot!(project, directory)
      after_state = Server.state(after_pid)

      assert after_state.enabled?
      assert Repo.get!(Task, second.id).status == :in_progress
    end

    defp write_persisted_state(directory, project, sleeping_until) do
      File.mkdir_p!(directory)

      content =
        Jason.encode!(%{
          "enabled?" => true,
          "spend_cap" => 50.0,
          "max_rounds" => 10,
          "total_spent" => 0,
          "rounds_done" => 0,
          "rounds_without_progress" => 0,
          "sleeping_until" => sleeping_until && DateTime.to_iso8601(sleeping_until),
          "stop_reason" => nil,
          "in_flight_task_id" => nil
        })

      File.write!(Path.join(directory, "#{project.id}.json"), content)
    end

    test "sleeping_until persisted in the FUTURE: the restarted autopilot keeps sleeping, no dispatch",
         %{project: project, directory: directory} do
      task = task!(project, %{status: :ready, code: "T-551"})
      future = DateTime.utc_now() |> DateTime.add(3600, :second) |> DateTime.truncate(:second)

      write_persisted_state(directory, project, future)

      pid = autopilot!(project, directory)
      after_state = Server.state(pid)

      assert after_state.enabled?
      assert after_state.sleeping_until == future
      assert Repo.get!(Task, task.id).status == :ready
    end

    test "sleeping_until persisted in the PAST: the restarted autopilot follows the normal path and dispatches",
         %{project: project, directory: directory} do
      task = task!(project, %{status: :ready, code: "T-552"})
      past = DateTime.utc_now() |> DateTime.add(-10, :second) |> DateTime.truncate(:second)

      write_persisted_state(directory, project, past)

      pid = autopilot!(project, directory)
      after_state = Server.state(pid)

      refute after_state.sleeping_until
      assert after_state.enabled?
      assert Repo.get!(Task, task.id).status == :in_progress
    end
  end

  describe "a persisted stop_reason loads without converting to an atom that is not loaded" do
    defp write_state_with_reason(directory, project, reason_text) do
      File.mkdir_p!(directory)

      content =
        Jason.encode!(%{
          "enabled?" => false,
          "spend_cap" => 50.0,
          "max_rounds" => 10,
          "total_spent" => 0,
          "rounds_done" => 0,
          "rounds_without_progress" => 0,
          "sleeping_until" => nil,
          "stop_reason" => reason_text,
          "in_flight_task_id" => nil
        })

      File.write!(Path.join(directory, "#{project.id}.json"), content)
    end

    for reason <- [
          "disabled",
          "no_ready_task",
          "replanning",
          "stalled",
          "failure",
          "spend_cap",
          "max_rounds"
        ] do
      test "known reason #{reason} loads as the right atom", %{
        project: project,
        directory: directory
      } do
        write_state_with_reason(directory, project, unquote(reason))

        pid = autopilot!(project, directory)
        loaded = Server.state(pid)

        assert loaded.stop_reason == String.to_existing_atom(unquote(reason))
      end
    end

    @tag :capture_log
    test "an unknown reason loads as nil, without taking the process down", %{
      project: project,
      directory: directory
    } do
      write_state_with_reason(directory, project, "reason_that_never_existed_zzz")

      pid = autopilot!(project, directory)
      loaded = Server.state(pid)

      assert Process.alive?(pid)
      refute loaded.stop_reason
    end
  end

  describe "replanning stops the autopilot until the substitutes exist (FAB-405.3)" do
    defp announce(project, task, phase) do
      Factory.Events.task_replan(%{task_id: task.id, project_id: project.id, phase: phase})
    end

    defp eventually(fun, tries \\ 40) do
      cond do
        fun.() -> :ok
        tries == 0 -> flunk("condition never held")
        true -> Process.sleep(25) && eventually(fun, tries - 1)
      end
    end

    test "a replan event with the autopilot on and no round in flight stops it", %{
      project: project,
      directory: directory
    } do
      stuck = task!(project, %{status: :in_progress, code: "T-600"})
      pid = autopilot!(project, directory)
      {:ok, public} = Server.enable(pid, 50.0, 10)
      assert public.enabled?

      announce(project, stuck, :requested)

      eventually(fn -> Server.state(pid).stop_reason == :replanning end)
      refute Server.state(pid).enabled?
    end

    test "the stop holds while the planner is still working, and lifts when it is done", %{
      project: project,
      directory: directory
    } do
      stuck = task!(project, %{status: :in_progress, code: "T-601"})
      pid = autopilot!(project, directory)
      {:ok, _} = Server.enable(pid, 50.0, 10)
      announce(project, stuck, :requested)
      eventually(fn -> Server.state(pid).stop_reason == :replanning end)

      # Enabled again while the planner has not answered: stops again, for the same reason.
      {:ok, again} = Server.enable(pid, 50.0, 10)
      refute again.enabled?
      assert again.stop_reason == :replanning

      announce(project, stuck, :done)
      eventually(fn -> :sys.get_state(pid).replanning == [] end)

      {:ok, resumed} = Server.enable(pid, 50.0, 10)
      assert resumed.enabled?
    end

    test "the planner's end lifts the brake: the autopilot takes the substitutes on its own (FAB-405.4)",
         %{project: project, directory: directory} do
      # `blocked` while the planner runs; it cancels the original before `:done` (FAB-704.6).
      stuck = task!(project, %{status: :blocked, code: "T-610"})
      # Disjoint areas: a running task without areas may touch anything and holds the batch.
      area!(task!(project, %{status: :in_progress, code: "T-620"}), "lib/busy.ex")
      pid = autopilot!(project, directory)
      {:ok, _} = Server.enable(pid, 50.0, 10)
      announce(project, stuck, :requested)
      eventually(fn -> Server.state(pid).stop_reason == :replanning end)

      substitute = task!(project, %{status: :ready, code: "T-610a"})
      area!(substitute, "lib/substitute.ex")
      stuck |> Task.changeset(%{status: :cancelled}) |> Repo.update!()
      announce(project, stuck, :done)

      eventually(fn -> Repo.get!(Task, substitute.id).status == :in_progress end)
      state = Server.state(pid)
      assert state.enabled?
      assert state.stop_reason == nil
      assert {state.spend_cap, state.max_rounds} == {50.0, 10}
    end

    test "a refused replan (nothing dispatchable) also lifts the brake, then stops for lack of work",
         %{project: project, directory: directory} do
      stuck = task!(project, %{status: :blocked, code: "T-611"})
      busy = task!(project, %{status: :in_progress, code: "T-621"})
      pid = autopilot!(project, directory)
      {:ok, _} = Server.enable(pid, 50.0, 10)
      announce(project, stuck, :requested)
      eventually(fn -> Server.state(pid).stop_reason == :replanning end)
      finish!(busy)

      announce(project, stuck, :done)

      eventually(fn -> Server.state(pid).stop_reason == :no_ready_task end)
    end

    test "the user's disable during the replan cancels the automatic resume", %{
      project: project,
      directory: directory
    } do
      stuck = task!(project, %{status: :blocked, code: "T-612"})
      task!(project, %{status: :in_progress, code: "T-622"})
      pid = autopilot!(project, directory)
      {:ok, _} = Server.enable(pid, 50.0, 10)
      announce(project, stuck, :requested)
      eventually(fn -> Server.state(pid).stop_reason == :replanning end)
      :ok = Server.disable(pid)

      substitute = task!(project, %{status: :ready, code: "T-612a"})
      stuck |> Task.changeset(%{status: :cancelled}) |> Repo.update!()
      announce(project, stuck, :done)
      Process.sleep(150)

      refute Server.state(pid).enabled?
      assert Server.state(pid).stop_reason == :disabled
      assert Repo.get!(Task, substitute.id).status == :ready
    end

    test "a late re-evaluation does not overwrite the reason of the first stop (FAB-704.2)", %{
      project: project,
      directory: directory
    } do
      stuck = task!(project, %{status: :in_progress, code: "T-613"})
      pid = autopilot!(project, directory)
      {:ok, _} = Server.enable(pid, 50.0, 10)
      announce(project, stuck, :requested)
      eventually(fn -> Server.state(pid).stop_reason == :replanning end)

      send(pid, :retry)
      send(pid, :wake_up)

      public = Server.state(pid)
      refute public.enabled?
      assert public.stop_reason == :replanning
      assert :sys.get_state(pid).stop_reason == :replanning
    end

    test "a replan of ANOTHER project does not stop this autopilot", %{
      project: project,
      directory: directory
    } do
      stuck = task!(project, %{status: :in_progress, code: "T-602"})
      pid = autopilot!(project, directory)
      {:ok, _} = Server.enable(pid, 50.0, 10)

      Factory.Events.task_replan(%{task_id: stuck.id, project_id: -1, phase: :requested})
      Process.sleep(100)

      assert Server.state(pid).enabled?
    end
  end

  describe "a replan that died does not lock the autopilot, and a stop keeps counting (FAB-704.6)" do
    # An autopilot that stopped for `:replanning` with `ids` being split, as left on disk.
    defp write_replanning!(directory, project, ids, vm) do
      data = %{
        "enabled?" => false,
        "spend_cap" => 50.0,
        "max_rounds" => 10,
        "total_spent" => 0,
        "rounds_done" => 0,
        "stop_reason" => "replanning",
        "in_flight" => [],
        "replanning" => ids
      }

      data = if vm, do: Map.put(data, "vm", vm), else: data
      File.mkdir_p!(directory)
      File.write!(Path.join(directory, "#{project.id}.json"), Jason.encode!(data))
    end

    defp read_persisted(directory, project) do
      directory |> Path.join("#{project.id}.json") |> File.read!() |> Jason.decode!()
    end

    # A builder that reports the `limit:` it was asked for and finds nothing.
    defp limit_spy!(project, directory) do
      test_pid = self()

      build_fun = fn _id, opts ->
        send(test_pid, {:built, opts[:limit]})
        :no_work
      end

      autopilot!(project, directory, build_fun: build_fun, retry_ms: 60_000, reconcile_ms: 60_000)
    end

    # A replan still running: the original is `blocked`, with no `ladder` cycle yet.
    defp being_split!(project), do: task!(project, %{status: :blocked, code: "T-680"})

    for {label, vm} <- [{"another VM", "not-this-vm"}, {"a file without vm", nil}] do
      test "1: replanning written by #{label} is discarded: enable dispatches", %{
        project: project,
        directory: directory
      } do
        stuck = being_split!(project)
        ready!(project, 81)
        write_replanning!(directory, project, [stuck.id], unquote(vm))

        pid = limit_spy!(project, directory)
        assert :sys.get_state(pid).replanning == []

        {:ok, public} = Server.enable(pid, 50.0, 10)
        assert_receive {:built, _limit}
        assert public.enabled?
        assert public.stop_reason == nil
      end
    end

    for variant <- [:ladder_blocked, :cancelled, :missing] do
      test "2: same VM, the task is #{variant}: :retry clears replanning and resumes", %{
        project: project,
        directory: directory
      } do
        stuck_id =
          case unquote(variant) do
            :ladder_blocked ->
              stuck = being_split!(project)

              Repo.insert!(%Factory.Tasks.Cycle{
                task_id: stuck.id,
                number: 1,
                role: "ladder",
                outcome: "blocked",
                report: "replanning refused"
              })

              stuck.id

            :cancelled ->
              task!(project, %{status: :cancelled, code: "T-681"}).id

            :missing ->
              -1
          end

        ready!(project, 82)
        write_replanning!(directory, project, [stuck_id], System.pid())
        pid = limit_spy!(project, directory)
        assert :sys.get_state(pid).replanning == [stuck_id]

        send(pid, :retry)
        _ = :sys.get_state(pid)
        assert_received {:built, _limit}

        assert read_persisted(directory, project)["replanning"] == []
        public = Server.state(pid)
        assert public.enabled?
        assert public.stop_reason == nil
      end
    end

    test "3: same VM, the replan is still running (no ladder cycle): stays stopped", %{
      project: project,
      directory: directory
    } do
      stuck = being_split!(project)
      ready!(project, 83)
      write_replanning!(directory, project, [stuck.id], System.pid())
      pid = limit_spy!(project, directory)

      send(pid, :retry)
      public = Server.state(pid)

      refute_received {:built, _limit}
      refute public.enabled?
      assert public.stop_reason == :replanning
      assert read_persisted(directory, project)["replanning"] == [stuck.id]
    end

    test "4: the replanning stop keeps the set; what ends meanwhile counts; the resume sees it",
         %{project: project, directory: directory} do
      test_pid = self()
      [a, b, c] = for n <- 84..86, do: ready!(project, n)
      x = being_split!(project)

      build_fun = fn id, opts ->
        send(test_pid, {:built, opts[:limit]})
        Server.build_round(id, opts)
      end

      pid = autopilot!(project, directory, build_fun: build_fun, retry_ms: 60_000)
      {:ok, _} = Server.enable(pid, 50.0, 5)
      assert_receive {:built, 5}
      assert :sys.get_state(pid).in_flight == MapSet.new([a.id, b.id, c.id])

      announce(project, x, :requested)
      eventually(fn -> :sys.get_state(pid).replanning == [x.id] end)

      finish!(a)
      Factory.Events.dispatch_stop(%{task_id: a.id, outcome: :end_turn, turns: 1, spent_usd: 0.1})

      stopped = :sys.get_state(pid)
      assert stopped.stop_reason == :replanning
      assert stopped.in_flight == MapSet.new([b.id, c.id])
      assert stopped.rounds_done == 1

      finish!(b)
      Factory.Events.dispatch_stop(%{task_id: b.id, outcome: :end_turn, turns: 1, spent_usd: 0.5})

      counted = :sys.get_state(pid)
      assert_in_delta counted.total_spent, stopped.total_spent + 0.5, 1.0e-9
      assert counted.rounds_done == 2
      assert counted.in_flight == MapSet.new([c.id])
      assert counted.stop_reason == :replanning
      assert read_persisted(directory, project)["in_flight"] == [c.id]

      ready!(project, 87)
      announce(project, x, :done)

      # 5 rounds - 2 done - 1 still in flight (c): room for 2, not 3.
      assert_receive {:built, 2}, 1_000
      resumed = Server.state(pid)
      assert resumed.enabled?
      assert resumed.stop_reason == nil
    end
  end

  describe "the cost of planning counts toward the cap (FAB-407.8)" do
    test "enabling starts the total from what planning cost, once", %{
      project: project,
      directory: directory
    } do
      first = task!(project, %{status: :in_progress, code: "T-640"})
      cycle = Repo.insert!(%Factory.Tasks.Cycle{task_id: first.id, number: 1, role: "plan"})

      dispatch =
        Repo.insert!(%Factory.Tasks.Dispatch{cycle_id: cycle.id, provider: "p", model: "m"})

      Repo.insert!(%Factory.Tasks.Usage{
        dispatch_id: dispatch.id,
        turn: 1,
        cost_usd: Decimal.from_float(0.75)
      })

      pid = autopilot!(project, directory)
      {:ok, public} = Server.enable(pid, 50.0, 10)
      assert_in_delta public.total_spent, 0.75, 1.0e-9

      {:ok, again} = Server.enable(pid, 50.0, 10)
      assert_in_delta again.total_spent, 0.75, 1.0e-9
    end

    test "a plan dearer than the cap stops the autopilot at once", %{
      project: project,
      directory: directory
    } do
      first = task!(project, %{status: :ready, code: "T-641"})
      cycle = Repo.insert!(%Factory.Tasks.Cycle{task_id: first.id, number: 1, role: "plan"})

      dispatch =
        Repo.insert!(%Factory.Tasks.Dispatch{cycle_id: cycle.id, provider: "p", model: "m"})

      Repo.insert!(%Factory.Tasks.Usage{
        dispatch_id: dispatch.id,
        turn: 1,
        cost_usd: Decimal.from_float(2.0)
      })

      pid = autopilot!(project, directory)
      {:ok, public} = Server.enable(pid, 1.0, 10)

      refute public.enabled?
      assert public.stop_reason == :spend_cap
      assert Repo.get!(Task, first.id).status == :ready
    end
  end

  describe "what the project spends while the autopilot is off still counts (FAB-704.8)" do
    defp plan_usage!(task, cost) do
      cycle =
        Repo.insert!(%Factory.Tasks.Cycle{
          task_id: task.id,
          number: System.unique_integer([:positive]),
          role: "plan"
        })

      dispatch =
        Repo.insert!(%Factory.Tasks.Dispatch{cycle_id: cycle.id, provider: "p", model: "m"})

      Repo.insert!(%Factory.Tasks.Usage{
        dispatch_id: dispatch.id,
        turn: 1,
        cost_usd: Decimal.from_float(cost)
      })
    end

    # Stopped on `:spend_cap` at once: the plan (2.0) is dearer than the cap (1.0).
    defp stopped_on_cap!(project, directory) do
      ready = task!(project, %{status: :ready, code: "T-680"})
      plan_usage!(ready, 2.0)
      pid = autopilot!(project, directory)
      {:ok, public} = Server.enable(pid, 1.0, 10)
      assert public.stop_reason == :spend_cap
      {pid, ready}
    end

    test "a dispatch of a task of the project outside the set adds its spend with the autopilot stopped",
         %{project: project, directory: directory} do
      {pid, ready} = stopped_on_cap!(project, directory)
      reviewer = task!(project, %{status: :in_progress, code: "T-681"})

      Factory.Events.dispatch_stop(%{task_id: reviewer.id, outcome: :end_turn, spent_usd: 0.14})
      :sys.get_state(pid)

      public = Server.state(pid)
      assert_in_delta public.total_spent, 2.14, 1.0e-9
      assert public.rounds_done == 0
      refute public.enabled?
      assert Repo.get!(Task, ready.id).status == :ready
      assert MapSet.size(:sys.get_state(pid).in_flight) == 0
    end

    test "a dispatch of another project, or without task_id, adds nothing with the autopilot stopped",
         %{project: project, directory: directory} do
      {pid, _ready} = stopped_on_cap!(project, directory)

      other =
        %Project{}
        |> Project.changeset(%{name: "other-#{System.unique_integer([:positive])}", path: "C:/o"})
        |> Repo.insert!()

      other_task = task!(other, %{status: :in_progress, code: "T-682"})

      Factory.Events.dispatch_stop(%{task_id: other_task.id, outcome: :end_turn, spent_usd: 9.0})
      Factory.Events.dispatch_stop(%{task_id: nil, outcome: :end_turn, spent_usd: 9.0})
      :sys.get_state(pid)

      assert Process.alive?(pid)
      assert_in_delta Server.state(pid).total_spent, 2.0, 1.0e-9
    end

    test "planning paid while stopped joins the total on the first look after enabling again",
         %{project: project, directory: directory} do
      first = task!(project, %{status: :in_progress, code: "T-683"})
      plan_usage!(first, 0.75)
      pid = autopilot!(project, directory)
      {:ok, _} = Server.enable(pid, 50.0, 10)
      :ok = Server.disable(pid)

      plan_usage!(first, 0.134)

      {:ok, public} = Server.enable(pid, 50.0, 10)
      assert_in_delta public.total_spent, 0.884, 1.0e-9
    end

    test "planning paid while stopped joins the total across a restart",
         %{project: project, directory: directory} do
      first = task!(project, %{status: :in_progress, code: "T-684"})
      plan_usage!(first, 0.75)
      pid = autopilot!(project, directory)
      {:ok, _} = Server.enable(pid, 50.0, 10)
      :ok = Server.disable(pid)
      GenServer.stop(pid)

      plan_usage!(first, 0.134)

      after_pid = autopilot!(project, directory)
      {:ok, public} = Server.enable(after_pid, 50.0, 10)
      assert_in_delta public.total_spent, 0.884, 1.0e-9
    end
  end

  describe "wake_delay/2 — never schedules a delay <= 0" do
    test "time in the future: the delay is the real difference" do
      time = DateTime.add(DateTime.utc_now(), 10, :second)

      assert_in_delta Server.wake_delay(time, 1_000), 10_000, 50
    end

    test "time already past: uses the floor, never a delay <= 0" do
      time = DateTime.add(DateTime.utc_now(), -5, :second)

      assert Server.wake_delay(time, 1_000) == 1_000
    end

    test "time is right now: also uses the floor" do
      assert Server.wake_delay(DateTime.utc_now(), 2_000) == 2_000
    end
  end

  describe "quota hit with reopens_at in the past: no hot loop" do
    test "the autopilot sleeps with the configured floor instead of re-evaluating nonstop", %{
      project: project,
      directory: directory
    } do
      task!(project, %{status: :ready, code: "T-500"})
      past_reopens_at = DateTime.add(DateTime.utc_now(), -5, :second)

      :ok = Quota.hit(Factory.Quota, past_reopens_at)
      on_exit(fn -> if Quota.hit?(Factory.Quota), do: :ok = Quota.rearm(Factory.Quota) end)

      pid = autopilot!(project, directory, min_rewake_ms: 80)
      {:ok, public} = Server.enable(pid, 50.0, 10)

      assert public.enabled?
      assert public.sleeping_until == past_reopens_at

      Process.sleep(110)

      # With an 80ms floor in a 110ms window, at most one extra re-evaluation happens after
      # the first; without the floor it would be dozens.
      attempts = :sys.get_state(pid).wall_attempts

      assert attempts <= 2,
             "autopilot re-evaluated #{attempts} times in 110ms while sleeping - hot loop"
    end
  end

  describe "the [:factory, :quota, :rearm] event wakes a sleeping autopilot" do
    test "enabled and sleeping: the quota rearm wakes it and it dispatches the next ready task",
         %{project: project, directory: directory} do
      task = task!(project, %{status: :ready, code: "T-510"})
      reopens_at = DateTime.add(DateTime.utc_now(), 3600, :second)

      :ok = Quota.hit(Factory.Quota, reopens_at)
      on_exit(fn -> if Quota.hit?(Factory.Quota), do: :ok = Quota.rearm(Factory.Quota) end)

      pid = autopilot!(project, directory)
      {:ok, public} = Server.enable(pid, 50.0, 10)

      assert public.enabled?
      assert public.sleeping_until == reopens_at
      assert Repo.get!(Task, task.id).status == :ready

      :ok = Quota.rearm(Factory.Quota)
      :sys.get_state(pid)

      after_state = Server.state(pid)
      assert after_state.enabled?
      refute after_state.sleeping_until
      assert Repo.get!(Task, task.id).status == :in_progress
    end

    test "disabled: the rearm event does not make the autopilot react", %{
      project: project,
      directory: directory
    } do
      task!(project, %{status: :ready, code: "T-520"})
      pid = autopilot!(project, directory)

      Factory.Events.quota_rearm()
      :sys.get_state(pid)

      refute Server.state(pid).enabled?
    end

    test "enabled but NOT sleeping: the rearm event does not re-evaluate needlessly", %{
      project: project,
      directory: directory
    } do
      task!(project, %{status: :ready, code: "T-530"})
      pid = autopilot!(project, directory)

      {:ok, public} = Server.enable(pid, 50.0, 10)
      assert public.enabled?
      refute public.sleeping_until

      Factory.Events.quota_rearm()
      :sys.get_state(pid)

      assert Server.state(pid) == public
    end
  end

  describe "Factory.Quota in the application supervision tree" do
    test "starts as Factory.Quota, a child of Factory.Supervisor" do
      pid = Process.whereis(Factory.Quota)

      assert is_pid(pid), "Factory.Quota is not running with the application"
      assert Process.alive?(pid)

      # A child of the APPLICATION tree, not a loose process some test started.
      assert {Factory.Quota, ^pid, :worker, [Factory.Quota]} =
               List.keyfind(Supervisor.which_children(Factory.Supervisor), Factory.Quota, 0)
    end
  end

  describe "a real quota wall: the autopilot SLEEPS until reopening, it does not stop on failure" do
    # The whole production path with the GLOBAL `Factory.Quota`: the autopilot dispatches ->
    # the `Factory.Queue.Worker` job runs the loop with the configured provider -> the provider
    # hits the wall -> the loop notifies `Factory.Quota` -> the worker emits the stop event ->
    # the autopilot decides. Touches global state, so `on_exit` restores it.
    setup do
      provider_before = Application.get_env(:factory, :provider)

      reopens_at =
        DateTime.utc_now() |> DateTime.add(3600, :second) |> DateTime.truncate(:second)

      Application.put_env(:factory, :provider, WallProvider)
      Application.put_env(:factory, :test_reopens_at_wall, reopens_at)

      on_exit(fn ->
        if Process.whereis(Factory.Quota), do: :ok = Quota.rearm(Factory.Quota)

        case provider_before do
          nil -> Application.delete_env(:factory, :provider)
          module -> Application.put_env(:factory, :provider, module)
        end

        Application.delete_env(:factory, :test_reopens_at_wall)
      end)

      %{reopens_at: reopens_at}
    end

    @tag :capture_log
    test "the in-flight round ends at the wall: sleeping_until is the signal's time, enabled, no stop_reason",
         %{project: project, directory: directory, reopens_at: reopens_at} do
      task = task!(project, %{status: :ready, code: "T-490"})

      pid = autopilot!(project, directory)
      {:ok, _} = Server.enable(pid, 50.0, 10)
      assert Repo.get!(Task, task.id).status == :in_progress

      # The job the autopilot just enqueued, run as Oban would. A wall is not judged:
      # `perform/1` returns `{:snooze, seconds}`.
      assert {:snooze, seconds} =
               perform_job(Factory.Queue.Worker, %{task_id: task.id, role: "builder"})

      assert is_integer(seconds) and seconds > 0

      :sys.get_state(pid)

      public = Server.state(pid)

      assert public.stop_reason == nil,
             "the autopilot stopped (#{inspect(public.stop_reason)}) instead of sleeping at the wall"

      assert public.enabled?
      assert public.sleeping_until == reopens_at

      # The wall is recorded in the application's `Factory.Quota`, as the loop left it.
      assert %{hit?: true, reopens_at: ^reopens_at} = Quota.state(Factory.Quota)
    end
  end

  describe "the autopilot sees the work that is about to exist (FAB-704.5)" do
    alias Factory.Conception
    alias Factory.Conception.Phases.Worker, as: PhaseWorker
    alias Factory.Projects.Milestone
    alias Factory.Projects.Phase
    alias Factory.Tasks.Dependency
    alias Factory.Tasks.Transition

    # An autopilot held open by an `in_progress` anchor and a spy builder that finds nothing:
    # the test then arranges the database by hand and sends `:retry`.
    defp held!(project, directory, opts \\ []) do
      test_pid = self()
      anchor = task!(project, %{status: :in_progress, code: "T-900"})

      build_fun = fn _id, _opts ->
        send(test_pid, :built)
        :no_work
      end

      pid =
        autopilot!(
          project,
          directory,
          Keyword.merge([build_fun: build_fun, retry_ms: 60_000, reconcile_ms: 60_000], opts)
        )

      {:ok, _} = Server.enable(pid, 50.0, 10)
      assert_receive :built
      {pid, anchor}
    end

    # No anchor: the project starts with whatever the test already inserted.
    defp spy_autopilot!(project, directory, cap) do
      test_pid = self()

      build_fun = fn _id, _opts ->
        send(test_pid, :built)
        :no_work
      end

      pid =
        autopilot!(project, directory,
          build_fun: build_fun,
          retry_ms: 60_000,
          reconcile_ms: 60_000
        )

      {pid, Server.enable(pid, cap, 10)}
    end

    defp dependent!(project, on, status) do
      task = task!(project, %{status: status})
      Repo.insert!(%Dependency{task_id: task.id, depends_on_id: on.id})
      task
    end

    defp retry!(pid) do
      send(pid, :retry)
      :sys.get_state(pid)
      Server.state(pid)
    end

    defp flush_built do
      receive do
        :built -> flush_built()
      after
        0 -> :ok
      end
    end

    test "1: a dependent whose dependency is done is promoted before the decision", %{
      project: project,
      directory: directory
    } do
      {pid, anchor} = held!(project, directory)
      first = task!(project, %{status: :done, code: "T-001"})
      second = dependent!(project, first, :backlog)
      finish!(anchor)
      flush_built()

      public = retry!(pid)

      assert Repo.get!(Task, second.id).status == :ready
      assert_received :built
      assert public.enabled?
      assert public.stop_reason == nil
    end

    test "2: a dependent of a blocked task stays in backlog and the autopilot stops", %{
      project: project,
      directory: directory
    } do
      {pid, anchor} = held!(project, directory)
      first = task!(project, %{status: :blocked, code: "T-001"})
      second = dependent!(project, first, :backlog)
      finish!(anchor)

      public = retry!(pid)

      assert public.stop_reason == :no_ready_task
      assert Repo.get!(Task, second.id).status == :backlog
    end

    test "3: a lost promotion is cured while the project is moving", %{
      project: project,
      directory: directory
    } do
      {pid, anchor} = held!(project, directory)
      first = task!(project, %{status: :done, code: "T-001"})
      second = dependent!(project, first, :backlog)
      task!(project, %{status: :in_review, code: "T-003"})
      finish!(anchor)
      flush_built()

      _ = retry!(pid)

      assert Repo.get!(Task, second.id).status == :ready
      assert_received :built
    end

    test "3b: what was promoted in this very evaluation is pending work even if the rest is done",
         %{project: project, directory: directory} do
      {pid, anchor} = held!(project, directory, promote_fun: fn _tasks -> 1 end)
      finish!(anchor)
      flush_built()

      public = retry!(pid)

      assert_received :built
      assert public.enabled?
      assert public.stop_reason == nil
    end

    @tag :capture_log
    test "4: a promotion that raises does not take the evaluation down", %{
      project: project,
      directory: directory
    } do
      test_pid = self()

      promote_fun = fn _tasks ->
        send(test_pid, :promoted)
        raise "boom"
      end

      {pid, _anchor} = held!(project, directory, promote_fun: promote_fun)
      assert_received :promoted

      public = retry!(pid)
      assert_received :promoted

      assert Process.alive?(pid)
      assert public.enabled?
      assert public.stop_reason == nil
    end

    test "5: the phase boundary is pending work: holds, then dispatches the new ready task", %{
      project: project,
      directory: directory
    } do
      task!(project, %{status: :done, code: "T-001"})
      Oban.insert!(PhaseWorker.plan_job(project.id, "P2"))

      {pid, {:ok, _}} = spy_autopilot!(project, directory, 50.0)
      public = retry!(pid)

      assert public.enabled?
      assert public.stop_reason == nil
      assert public.rounds_done == 0

      flush_built()
      new = task!(project, %{status: :backlog, code: "T-002"})
      assert {:ok, _} = Transition.apply(new, :ready)
      assert_receive :built
    end

    for state <- [:cancelled, :discarded] do
      test "6: the ceiling is the job itself (#{state}): the autopilot stops", %{
        project: project,
        directory: directory
      } do
        task!(project, %{status: :done, code: "T-001"})
        job = Oban.insert!(PhaseWorker.plan_job(project.id, "P2"))

        from(j in Oban.Job, where: j.id == ^job.id)
        |> Repo.update_all(set: [state: unquote(Atom.to_string(state))])

        {_pid, {:ok, public}} = spy_autopilot!(project, directory, 50.0)

        assert public.stop_reason == :no_ready_task
      end
    end

    test "7: the plan written while waiting counts toward the cap", %{
      project: project,
      directory: directory
    } do
      first = task!(project, %{status: :done, code: "T-001"})
      Oban.insert!(PhaseWorker.plan_job(project.id, "P2"))

      {pid, {:ok, public}} = spy_autopilot!(project, directory, 1.0)
      assert public.enabled?

      cycle = Repo.insert!(%Factory.Tasks.Cycle{task_id: first.id, number: 1, role: "plan"})

      dispatch =
        Repo.insert!(%Factory.Tasks.Dispatch{cycle_id: cycle.id, provider: "p", model: "m"})

      Repo.insert!(%Factory.Tasks.Usage{
        dispatch_id: dispatch.id,
        turn: 1,
        cost_usd: Decimal.from_float(2.0)
      })

      public = retry!(pid)

      assert public.stop_reason == :spend_cap
    end

    test "8: a phase with every task done and no closing job gets exactly one", %{
      directory: root
    } do
      project =
        %Project{}
        |> Project.changeset(%{
          name: "recon-#{System.unique_integer([:positive])}",
          path: root,
          conception_state: "approved"
        })
        |> Repo.insert!()

      conception = Conception.directory(project)
      File.mkdir_p!(conception)

      File.write!(
        Path.join(conception, "roadmap.json"),
        Jason.encode!(%{"phases" => [%{"id" => "P1"}, %{"id" => "P2"}]})
      )

      phase =
        Repo.insert!(%Phase{project_id: project.id, version: "P1", title: "one", position: 1})

      done = task!(project, %{status: :done, code: "T-001"})
      Repo.insert!(%Milestone{phase_id: phase.id, title: "m", task_code: done.code, position: 1})

      {pid, anchor} = held!(project, root)
      finish!(anchor)

      _ = retry!(pid)
      assert [_one] = all_enqueued(worker: PhaseWorker, args: %{phase_id: phase.id})

      _ = retry!(pid)
      assert [_one] = all_enqueued(worker: PhaseWorker, args: %{phase_id: phase.id})
    end

    test "9: stopping at a phase boundary says which job ended the conveyor (FAB-407.15)", %{
      directory: root
    } do
      project =
        %Project{}
        |> Project.changeset(%{
          name: "detail-#{System.unique_integer([:positive])}",
          path: root,
          conception_state: "approved"
        })
        |> Repo.insert!()

      task!(project, %{status: :done, code: "T-001"})
      job = Oban.insert!(PhaseWorker.plan_job(project.id, "P2"))

      error =
        "** (Oban.PerformError) Factory.Conception.Phases.Worker failed with " <>
          "{:cancel, {:reads_cycle, [1, 2, 1]}}"

      from(j in Oban.Job, where: j.id == ^job.id)
      |> Repo.update_all(
        set: [state: "cancelled", errors: [%{"attempt" => 1, "at" => "now", "error" => error}]]
      )

      {pid, anchor} = held!(project, root)
      finish!(anchor)

      public = retry!(pid)

      assert public.stop_reason == :no_ready_task
      assert public.stop_detail =~ "reads_cycle"
      assert public.stop_detail =~ "cancelled"
      assert String.length(public.stop_detail) <= 200
      refute public.stop_detail =~ "\n"
    end

    test "a long {:several, ...} refusal still fits the stop detail (FAB-407.12)", %{
      directory: root
    } do
      project =
        %Project{}
        |> Project.changeset(%{
          name: "several-#{System.unique_integer([:positive])}",
          path: root,
          conception_state: "approved"
        })
        |> Repo.insert!()

      job = Oban.insert!(PhaseWorker.plan_job(project.id, "P2"))

      refusals =
        for id <- 1..10,
            do: %{task: id, criterion: "works\nwell", command: "npx jest --ci x", reason: :x}

      several = {:several, [{:criteria_refused, refusals}, {:reads_cycle, [3, 9, 3]}]}

      error =
        "** (Oban.PerformError) Factory.Conception.Phases.Worker failed with " <>
          inspect({:cancel, several})

      from(j in Oban.Job, where: j.id == ^job.id)
      |> Repo.update_all(
        set: [state: "cancelled", errors: [%{"attempt" => 1, "at" => "now", "error" => error}]]
      )

      detail = Conception.Phases.stop_detail(project.id)

      assert detail =~ "cancelled"
      assert detail =~ "reads_cycle"
      assert String.length(detail) <= 200
      refute detail =~ "\n"
    end
  end

  describe "the launch shrinks with free memory and quota utilisation (FAB-503.4)" do
    defp quiet_quota! do
      name = :"autopilot_quota_#{System.unique_integer([:positive])}"
      start_supervised!({Quota, name: name, pause: fn -> :ok end, resume: fn -> :ok end})
      name
    end

    defp windows(utilization) do
      resets = DateTime.utc_now() |> DateTime.add(3600) |> DateTime.to_unix()
      %{"five_hour" => %{"utilization" => utilization, "resetsAt" => resets}}
    end

    defp in_progress_count do
      Repo.aggregate(from(t in Task, where: t.status == :in_progress), :count)
    end

    test "utilisation 0.95: one task at a time, never none, and it is not a stop", %{
      project: project,
      directory: directory
    } do
      for n <- 30..32, do: ready!(project, n)
      quota = quiet_quota!()
      :ok = Quota.record_windows(quota, windows(0.95))

      pid = autopilot!(project, directory, quota: quota, retry_ms: 60_000)
      {:ok, public} = Server.enable(pid, 50.0, 10)

      assert public.enabled?
      refute public.stop_reason
      assert in_progress_count() == 1

      # With that one in flight nothing else is launched.
      send(pid, :retry)
      :sys.get_state(pid)
      assert in_progress_count() == 1

      :ok = Quota.record_windows(quota, windows(0.5))
      send(pid, :retry)
      :sys.get_state(pid)
      assert in_progress_count() == 3
    end

    # The raw reading of a served call: the 7-day window at 1.0, days from its reset. No session
    # would renew it if nothing were launched, and the autopilot would wait for the week to turn.
    test "a 7-day window at 1.0, far from its reset, does not leave the autopilot waiting", %{
      project: project,
      directory: directory
    } do
      for n <- 42..44, do: ready!(project, n)
      quota = quiet_quota!()
      now = DateTime.utc_now()

      :ok =
        Quota.record_windows(quota, %{
          "five_hour" => %{
            "utilization" => 0,
            "resetsAt" => now |> DateTime.add(3600) |> DateTime.to_unix()
          },
          "seven_day" => %{
            "utilization" => 1,
            "resetsAt" => now |> DateTime.add(5 * 86_400) |> DateTime.to_unix()
          }
        })

      pid = autopilot!(project, directory, quota: quota, retry_ms: 60_000)
      {:ok, public} = Server.enable(pid, 50.0, 10)

      assert public.enabled?
      refute public.stop_reason
      assert in_progress_count() == 1
    end

    test "without any utilisation reading the quota does not hold", %{
      project: project,
      directory: directory
    } do
      for n <- 33..35, do: ready!(project, n)

      pid = autopilot!(project, directory, quota: quiet_quota!())
      {:ok, _} = Server.enable(pid, 50.0, 10)

      assert in_progress_count() == 3
    end

    test "free memory for two more sessions launches two of three", %{
      project: project,
      directory: directory
    } do
      for n <- 36..38, do: ready!(project, n)

      # floor 1 000 MB + 2 sessions of 1 200 MB + change.
      pid = autopilot!(project, directory, free_memory: fn -> 3_500 end, quota: quiet_quota!())
      {:ok, _} = Server.enable(pid, 50.0, 10)

      assert in_progress_count() == 2
    end

    test "free memory below one session launches nothing and keeps waiting", %{
      project: project,
      directory: directory
    } do
      for n <- 39..40, do: ready!(project, n)

      pid =
        autopilot!(project, directory,
          free_memory: fn -> 1_500 end,
          quota: quiet_quota!(),
          retry_ms: 60_000
        )

      {:ok, public} = Server.enable(pid, 50.0, 10)

      assert public.enabled?
      refute public.stop_reason
      assert in_progress_count() == 0
    end

    test "after a wall: half the planned slots, then one more per finished task, up to the plan",
         %{project: project, directory: directory} do
      ready!(project, 41)
      test_pid = self()

      build_fun = fn _id, opts ->
        limit = Keyword.fetch!(opts, :limit)
        send(test_pid, {:limit, limit})
        {:ok, for(_ <- 1..min(limit, 3), do: %{id: System.unique_integer([:positive])})}
      end

      pid =
        autopilot!(project, directory,
          build_fun: build_fun,
          quota: quiet_quota!(),
          retry_ms: 60_000,
          reconcile_ms: 60_000
        )

      {:ok, _} = Server.enable(pid, 50.0, 100)
      assert_receive {:limit, first} when first > 3

      # The three sessions hit the wall; the plan here is 3 builders, so half is 1.
      for _ <- 1..3, do: Server.round_finished(pid, %{wall?: true})
      assert_receive {:limit, 1}
      refute_received {:limit, _}
      assert :sys.get_state(pid).elastic.limit == 1

      persisted = directory |> Path.join("#{project.id}.json") |> File.read!() |> Jason.decode!()
      assert persisted["wall_slots"] == 1

      [x] = MapSet.to_list(:sys.get_state(pid).in_flight)
      Factory.Events.dispatch_stop(%{task_id: x, outcome: :end_turn, turns: 1, spent_usd: 0.0})
      assert_receive {:limit, 2}

      [y | _] = MapSet.to_list(:sys.get_state(pid).in_flight)
      Factory.Events.dispatch_stop(%{task_id: y, outcome: :end_turn, turns: 1, spent_usd: 0.0})
      assert_receive {:limit, back} when back > 3
      assert :sys.get_state(pid).elastic.limit == nil
    end

    test "a wall seen on the stop event halves the slots too, and the slots survive a restart",
         %{project: project, directory: directory} do
      [a | _] = for n <- 42..44, do: ready!(project, n)
      quota = quiet_quota!()

      pid = autopilot!(project, directory, quota: quota, reconcile_ms: 60_000)
      {:ok, _} = Server.enable(pid, 50.0, 10)

      Factory.Events.dispatch_stop(%{
        task_id: a.id,
        outcome: {:wall, {:quota, DateTime.add(DateTime.utc_now(), 3600, :second)}},
        turns: 0,
        spent_usd: 0.0
      })

      assert :sys.get_state(pid).elastic.limit == 1
      GenServer.stop(pid)

      again = autopilot!(project, directory, quota: quota, reconcile_ms: 60_000)
      assert :sys.get_state(again).elastic.limit == 1
    end
  end

  describe "the elastic limit: down in a ladder, up by task or by memory (FAB-503.7)" do
    # The free memory the server reads, changed by the test between decisions.
    defp memory!(free) do
      memory = start_supervised!({Agent, fn -> free end}, id: :"memory_#{free}")
      {memory, fn -> Agent.get(memory, & &1) end}
    end

    defp limited_file!(project, directory, slots) do
      File.mkdir_p!(directory)

      File.write!(
        Path.join(directory, "#{project.id}.json"),
        Jason.encode!(%{"wall_slots" => slots})
      )
    end

    defp heartbeat(pid) do
      send(pid, :reconcile)
      :sys.get_state(pid)
    end

    @plenty 20_000

    test "plan 7: three walls in a row give 3, 1, 1, and three finished tasks then 2, 3, 4",
         %{project: project, directory: directory} do
      ready!(project, 51)

      build_fun = fn _id, opts ->
        {:ok, for(_ <- 1..Keyword.fetch!(opts, :limit), do: %{id: System.unique_integer()})}
      end

      pid =
        autopilot!(project, directory,
          plan: 7,
          build_fun: build_fun,
          quota: quiet_quota!(),
          retry_ms: 60_000,
          reconcile_ms: 60_000
        )

      {:ok, _} = Server.enable(pid, 50.0, 1_000)

      walls =
        for _ <- 1..3 do
          Server.round_finished(pid, %{wall?: true})
          :sys.get_state(pid).elastic.limit
        end

      assert walls == [3, 1, 1]
      assert Server.state(pid).capacity.text == "capacity 1 of 7 after 3 walls"

      grown =
        for _ <- 1..3 do
          Server.round_finished(pid, %{finished?: true})
          :sys.get_state(pid).elastic.limit
        end

      assert grown == [2, 3, 4]
      assert Server.state(pid).capacity.text == "growing: 4 of 7, a task finished"
    end

    test "room in three heartbeats in a row launches the second task while the first still runs",
         %{project: project, directory: directory} do
      for n <- 52..53, do: ready!(project, n)
      limited_file!(project, directory, 1)
      {memory, free_memory} = memory!(@plenty)

      pid =
        autopilot!(project, directory,
          free_memory: free_memory,
          quota: quiet_quota!(),
          retry_ms: 60_000,
          reconcile_ms: 60_000
        )

      {:ok, _} = Server.enable(pid, 50.0, 10)
      assert in_progress_count() == 1

      # Two with room and one without: the streak starts again.
      heartbeat(pid)
      heartbeat(pid)
      Agent.update(memory, fn _ -> 2_000 end)
      heartbeat(pid)
      Agent.update(memory, fn _ -> @plenty end)
      heartbeat(pid)
      heartbeat(pid)
      assert :sys.get_state(pid).elastic.limit == 1
      assert in_progress_count() == 1

      heartbeat(pid)
      assert in_progress_count() == 2, "the third reading in a row gives the slot back"
      assert Repo.aggregate(from(t in Task, where: t.status == :done), :count) == 0
      assert Server.state(pid).capacity.text == "growing: 2 of 3, memory has room"
    end

    test "memory below the floor with two in flight: nothing is cut, nothing new is launched",
         %{project: project, directory: directory} do
      for n <- 54..56, do: ready!(project, n)
      {memory, free_memory} = memory!(3_500)

      pid =
        autopilot!(project, directory,
          free_memory: free_memory,
          quota: quiet_quota!(),
          retry_ms: 60_000,
          reconcile_ms: 60_000
        )

      {:ok, _} = Server.enable(pid, 50.0, 10)
      assert in_progress_count() == 2

      Agent.update(memory, fn _ -> 500 end)
      send(pid, :retry)
      state = heartbeat(pid)

      assert in_progress_count() == 2
      assert MapSet.size(state.in_flight) == 2
      assert state.elastic.limit == 2
      assert Server.state(pid).capacity.text == "capacity 2 of 3: free memory 500 MB"
    end

    test "toggle off: neither a finished task nor room grows; Restore lifts; it survives a restart",
         %{project: project, directory: directory} do
      for n <- 57..58, do: ready!(project, n)
      limited_file!(project, directory, 1)
      {_memory, free_memory} = memory!(@plenty)
      opts = [free_memory: free_memory, quota: quiet_quota!(), reconcile_ms: 60_000]

      pid = autopilot!(project, directory, [retry_ms: 60_000] ++ opts)
      refute Server.set_grow_back(pid, false).capacity.grow_back?
      {:ok, _} = Server.enable(pid, 50.0, 10)

      for _ <- 1..6, do: heartbeat(pid)
      [running] = MapSet.to_list(:sys.get_state(pid).in_flight)

      Factory.Events.dispatch_stop(%{
        task_id: running,
        outcome: :end_turn,
        turns: 1,
        spent_usd: 0
      })

      assert :sys.get_state(pid).elastic.limit == 1

      GenServer.stop(pid)
      again = autopilot!(project, directory, opts)
      public = Server.state(again)
      assert public.capacity.limit == 1
      refute public.capacity.grow_back?

      restored = Server.restore_capacity(again)
      assert restored.capacity.limit == nil
      assert restored.capacity.text == nil
    end
  end

  describe "the worktree sweep runs outside the server's process (FAB-505.1)" do
    # A project gate whose `enter` sleeps 6 s (or until the test sends `:release`): the sweep's git
    # under the gate made slow, past `GenServer.call/2`'s default 5 s. It reports both ends of the
    # sweep to the test.
    defp slow_gate(test_pid), do: spawn_link(fn -> slow_gate_loop(test_pid) end)

    defp slow_gate_loop(test_pid) do
      receive do
        {:"$gen_call", from, {:enter, _project, _mode, _pid, _ttl, _wait}} ->
          send(test_pid, :sweeping)

          receive do
            :release -> :ok
          after
            6_000 -> :ok
          end

          GenServer.reply(from, :ok)
          slow_gate_loop(test_pid)

        {:"$gen_call", from, {:leave, _project, _pid}} ->
          GenServer.reply(from, :ok)
          send(test_pid, :swept)
          slow_gate_loop(test_pid)
      end
    end

    @tag :capture_log
    test "state/1 answers within 100 ms while a 6 s sweep is in progress", %{
      project: project,
      directory: directory
    } do
      # A real directory (not a repository): the sweep's git fails and only warns.
      root = Path.join(directory, "repo")
      File.mkdir_p!(root)
      project = project |> Project.changeset(%{path: root}) |> Repo.update!()
      task = ready!(project, 98)
      gate = slow_gate(self())
      base = Path.join(directory, "worktrees")

      sweep = [
        isolation: :worktree,
        worktree_base: base,
        gate_opts: [server: gate],
        gate_wait_ms: 10_000
      ]

      build_fun = fn id, opts -> Server.build_round(id, Keyword.put(opts, :sweep, sweep)) end
      pid = autopilot!(project, directory, build_fun: build_fun)

      assert {:ok, %{enabled?: true}} = Server.enable(pid, 50.0, 10)
      assert_receive :sweeping, 2_000

      {micros, public} = :timer.tc(fn -> Server.state(pid) end)
      assert public.enabled?
      assert micros < 100_000

      # The round did not wait for the sweep: the batch is already dispatched.
      assert Repo.get!(Task, task.id).status == :in_progress
      assert MapSet.member?(:sys.get_state(pid).in_flight, task.id)

      send(gate, :release)
      assert_receive :swept, 10_000
    end
  end

  describe "the round starts the worktree sweep at most once per interval (FAB-505.1)" do
    # A project gate that lets every sweep in at once and reports both ends of it to the test:
    # one `:sweeping` and one `:swept` per sweep the round started.
    defp counting_gate(test_pid), do: spawn_link(fn -> counting_gate_loop(test_pid) end)

    defp counting_gate_loop(test_pid) do
      receive do
        {:"$gen_call", from, {:enter, _project, _mode, _pid, _ttl, _wait}} ->
          send(test_pid, :sweeping)
          GenServer.reply(from, :ok)
          counting_gate_loop(test_pid)

        {:"$gen_call", from, {:leave, _project, _pid}} ->
          GenServer.reply(from, :ok)
          send(test_pid, :swept)
          counting_gate_loop(test_pid)
      end
    end

    defp assert_swept do
      assert_receive :sweeping, 2_000
      assert_receive :swept, 5_000
    end

    # A real directory (not a repository): the sweep's git fails and only warns.
    defp sweepable!(project, directory, isolation \\ :worktree) do
      root = Path.join(directory, "repo")
      File.mkdir_p!(root)
      project = project |> Project.changeset(%{path: root}) |> Repo.update!()

      sweep = [
        isolation: isolation,
        worktree_base: Path.join(directory, "worktrees"),
        gate_opts: [server: counting_gate(self())],
        gate_wait_ms: 10_000
      ]

      {project, sweep}
    end

    @tag :capture_log
    test "two rounds in a row start one sweep", %{project: project, directory: directory} do
      {project, sweep} = sweepable!(project, directory)

      Server.build_round(project.id, sweep: sweep)
      Server.build_round(project.id, sweep: sweep)

      assert_swept()
      refute_receive :sweeping, 500
    end

    @tag :capture_log
    test "a round past the interval sweeps again", %{project: project, directory: directory} do
      {project, sweep} = sweepable!(project, directory)
      opts = [sweep: sweep, round_sweep_ms: 50]

      Server.build_round(project.id, opts)
      Server.build_round(project.id, opts)
      assert_swept()
      refute_receive :sweeping, 20

      Process.sleep(60)
      Server.build_round(project.id, opts)
      assert_swept()
    end

    @tag :capture_log
    test "the interval comes from :worktree_round_sweep_ms, and 0 sweeps on every round",
         %{project: project, directory: directory} do
      {project, sweep} = sweepable!(project, directory)
      before = Application.fetch_env(:factory, :worktree_round_sweep_ms)
      Application.put_env(:factory, :worktree_round_sweep_ms, 0)

      on_exit(fn ->
        case before do
          {:ok, value} -> Application.put_env(:factory, :worktree_round_sweep_ms, value)
          :error -> Application.delete_env(:factory, :worktree_round_sweep_ms)
        end
      end)

      for _round <- 1..3, do: Server.build_round(project.id, sweep: sweep)

      for _round <- 1..3, do: assert_swept()
      refute_receive :sweeping, 200
    end

    test "the default interval is one minute" do
      assert Application.fetch_env!(:factory, :worktree_round_sweep_ms) == 60_000
    end

    test ":shared starts no sweep", %{project: project, directory: directory} do
      {project, sweep} = sweepable!(project, directory, :shared)

      Server.build_round(project.id, sweep: sweep)
      Server.build_round(project.id, sweep: sweep)

      refute_receive :sweeping, 300
    end

    @tag :capture_log
    test "the first round after enabling the autopilot sweeps, whatever the last one was",
         %{project: project, directory: directory} do
      {project, sweep} = sweepable!(project, directory)
      ready!(project, 97)

      Server.build_round(project.id, sweep: sweep, limit: 0)
      assert_swept()

      build_fun = fn id, opts -> Server.build_round(id, Keyword.put(opts, :sweep, sweep)) end
      pid = autopilot!(project, directory, build_fun: build_fun)
      assert {:ok, %{enabled?: true}} = Server.enable(pid, 50.0, 10)

      assert_swept()
    end
  end

  # R-F8 / FAB-704.7: a short real foundation run before any long run.
  describe "foundation_only: the autopilot stops after the foundation layer" do
    alias Factory.Tasks.Dependency

    defp chain!(project) do
      first = ready!(project, 90, %{code: "T-001"})
      second = task!(project, %{status: :backlog, code: "T-002"})
      area!(second, "lib/second.ex")
      Repo.insert!(%Dependency{task_id: second.id, depends_on_id: first.id})
      {first, second}
    end

    defp persisted(directory, project) do
      directory |> Path.join("#{project.id}.json") |> File.read!() |> Jason.decode!()
    end

    defp quiet_autopilot!(project, directory),
      do: autopilot!(project, directory, retry_ms: 60_000, reconcile_ms: 60_000)

    defp end_round!(task) do
      finish!(task)

      Factory.Events.dispatch_stop(%{
        task_id: task.id,
        outcome: :end_turn,
        turns: 1,
        spent_usd: 0.4
      })
    end

    test "3: launches the foundation, stops with :foundation_done and leaves T-002 ready", %{
      project: project,
      directory: directory
    } do
      {first, second} = chain!(project)
      pid = quiet_autopilot!(project, directory)

      {:ok, public} = Server.enable(pid, 2.0, 10, foundation_only: true)
      assert public.enabled?
      assert public.foundation_only?
      assert :sys.get_state(pid).in_flight == MapSet.new([first.id])

      end_round!(first)

      stopped = Server.state(pid)
      refute stopped.enabled?
      assert stopped.stop_reason == :foundation_done
      assert stopped.stop_detail == "foundation layer finished: 1 done, 0 blocked"
      assert Repo.get!(Task, second.id).status == :ready
      refute_enqueued(worker: Factory.Queue.Worker, args: %{task_id: second.id})
    end

    test "3: without the option, the same chain goes on to T-002", %{
      project: project,
      directory: directory
    } do
      {first, second} = chain!(project)
      pid = quiet_autopilot!(project, directory)
      {:ok, public} = Server.enable(pid, 2.0, 10)
      refute public.foundation_only?

      end_round!(first)

      assert Server.state(pid).enabled?
      assert Repo.get!(Task, second.id).status == :in_progress
    end

    test "4: the option is in the persisted JSON and comes back the same after a restart", %{
      project: project,
      directory: directory
    } do
      _ = chain!(project)
      pid = quiet_autopilot!(project, directory)
      {:ok, _} = Server.enable(pid, 2.0, 10, foundation_only: true)

      assert persisted(directory, project)["foundation_only?"] == true
      GenServer.stop(pid)

      again = quiet_autopilot!(project, directory)
      assert Server.state(again).foundation_only?

      # Enabling again without the option turns it off, and that is persisted too.
      :ok = Server.disable(again)
      {:ok, plain} = Server.enable(again, 2.0, 10)
      refute plain.foundation_only?
      assert persisted(directory, project)["foundation_only?"] == false
    end

    test "4: a persisted :foundation_done loads as the atom", %{
      project: project,
      directory: directory
    } do
      File.mkdir_p!(directory)

      File.write!(
        Path.join(directory, "#{project.id}.json"),
        Jason.encode!(%{
          "enabled?" => false,
          "stop_reason" => "foundation_done",
          "foundation_only?" => true
        })
      )

      state = project |> autopilot!(directory) |> Server.state()
      assert state.stop_reason == :foundation_done
      assert state.foundation_only?
    end

    # R-F12 / FAB-704.8: "foundation and then continue".
    @then [foundation_only: true, then_spend_cap: 50.0, then_max_rounds: 20]

    defp environment_wall!(task) do
      Factory.Events.dispatch_stop(%{
        task_id: task.id,
        outcome: {:wall, :environment},
        turns: 0,
        spent_usd: 0.1
      })
    end

    test "R-F12 2: the foundation passes and T-002 launches with no new enable, from zero", %{
      project: project,
      directory: directory
    } do
      {first, second} = chain!(project)
      pid = quiet_autopilot!(project, directory)

      {:ok, public} = Server.enable(pid, 2.0, 10, @then)
      assert public.then == %{spend_cap: 50.0, max_rounds: 20}

      end_round!(first)

      long = Server.state(pid)
      assert long.enabled?
      refute long.foundation_only?
      assert {long.spend_cap, long.max_rounds} == {50.0, 20}
      assert long.total_spent == 0
      assert long.rounds_done == 0
      assert long.foundation_verdict == %{passed?: true, detail: nil, spent: 0.4, rounds: 1}
      assert Repo.get!(Task, second.id).status == :in_progress
      assert :sys.get_state(pid).in_flight == MapSet.new([second.id])

      verdict = persisted(directory, project)["foundation_verdict"]
      assert verdict["passed?"] == true
      assert verdict["rounds"] == 1

      # The long run's own spend starts from zero.
      end_round!(second)
      assert Server.state(pid).total_spent == 0.4
      assert Server.state(pid).rounds_done == 1
    end

    test "R-F12 3: an environment wall on the foundation fails it though the task ended done",
         %{project: project, directory: directory} do
      {first, second} = chain!(project)
      pid = quiet_autopilot!(project, directory)
      {:ok, _} = Server.enable(pid, 2.0, 10, @then)

      environment_wall!(first)
      end_round!(first)

      stopped = Server.state(pid)
      refute stopped.enabled?
      assert stopped.stop_reason == :foundation_failed
      assert stopped.stop_detail == "environment wall on T-001"
      assert stopped.foundation_verdict.passed? == false
      assert Repo.get!(Task, second.id).status == :ready
      refute_enqueued(worker: Factory.Queue.Worker, args: %{task_id: second.id})
    end

    test "R-F12 4: a restart in the middle of the foundation keeps the option and the walls", %{
      project: project,
      directory: directory
    } do
      {first, _second} = chain!(project)
      pid = quiet_autopilot!(project, directory)
      {:ok, _} = Server.enable(pid, 2.0, 10, @then)
      environment_wall!(first)
      _ = Server.state(pid)
      GenServer.stop(pid)

      again = quiet_autopilot!(project, directory)
      restored = :sys.get_state(again)
      assert restored.foundation_run.then == %{spend_cap: 50.0, max_rounds: 20}
      assert restored.foundation_run.walls == %{first.id => 1}
      assert restored.foundation_run.only?

      end_round!(first)
      assert Server.state(again).stop_reason == :foundation_failed
      assert Server.state(again).stop_detail == "environment wall on T-001"
      assert persisted(directory, project)["stop_reason"] == "foundation_failed"
    end

    test "R-F12: only one of the long run caps is refused; a file without the fields has none",
         %{project: project, directory: directory} do
      _ = chain!(project)
      pid = quiet_autopilot!(project, directory)

      assert Server.enable(pid, 2.0, 10, foundation_only: true, then_spend_cap: 50.0) ==
               {:error, [:then_incomplete]}

      refute Server.state(pid).enabled?
      GenServer.stop(pid)

      File.mkdir_p!(directory)

      File.write!(
        Path.join(directory, "#{project.id}.json"),
        Jason.encode!(%{"enabled?" => false, "foundation_only?" => true})
      )

      old = project |> quiet_autopilot!(directory) |> Server.state()
      assert old.then == nil
      assert old.foundation_verdict == nil
    end

    test "5: the :replanning stop names the tasks being split in stop_detail", %{
      project: project,
      directory: directory
    } do
      stuck = task!(project, %{status: :in_progress, code: "T-640"})
      pid = quiet_autopilot!(project, directory)
      {:ok, _} = Server.enable(pid, 50.0, 10)

      Factory.Events.task_replan(%{task_id: stuck.id, project_id: project.id, phase: :requested})

      wait_until(fn -> Server.state(pid).stop_reason == :replanning end)
      assert Server.state(pid).stop_detail == "T-640"
    end
  end

  defp wait_until(fun, tries \\ 40) do
    cond do
      fun.() -> :ok
      tries == 0 -> flunk("condition never held")
      true -> Process.sleep(25) && wait_until(fun, tries - 1)
    end
  end
end
