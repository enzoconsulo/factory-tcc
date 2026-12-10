defmodule FactoryWeb.BoardLiveTest do
  use FactoryWeb.ConnCase

  import Ecto.Query, only: [from: 2]
  import Phoenix.LiveViewTest

  alias Factory.Agents.Supervisor, as: AgentSupervisor
  alias Factory.Autopilot.Server
  alias Factory.Events
  alias Factory.Projects.Project
  alias Factory.Projects.Specialist
  alias Factory.Queue.Worker
  alias Factory.Repo
  alias Factory.Tasks.Cycle
  alias Factory.Tasks.Dispatch
  alias Factory.Tasks.Task, as: TaskSchema
  alias Factory.Tasks.Usage
  alias Factory.Team.Lesson

  defp project_fixture(attrs \\ %{}) do
    number = System.unique_integer([:positive])

    base = %{name: "Project #{number}", path: "C:/projects/p#{number}"}

    %Project{}
    |> Project.changeset(Map.merge(base, attrs))
    |> Repo.insert!()
  end

  defp specialist_fixture(project, attrs \\ %{}) do
    number = System.unique_integer([:positive])

    base = %{
      project_id: project.id,
      identifier: "builder-#{number}",
      name: "Builder #{number}",
      prompt: "do the work"
    }

    %Specialist{}
    |> Specialist.changeset(Map.merge(base, attrs))
    |> Repo.insert!()
  end

  defp task_fixture(project, attrs) do
    number = System.unique_integer([:positive])

    base = %{
      project_id: project.id,
      code: "T-#{String.pad_leading(to_string(number), 3, "0")}",
      title: "Task #{number}",
      status: :backlog,
      attempts: 0
    }

    %TaskSchema{}
    |> TaskSchema.changeset(Map.merge(base, attrs))
    |> Repo.insert!()
  end

  defp spend(task, cost_usd) do
    cycle =
      Repo.insert!(Cycle.changeset(%Cycle{}, %{task_id: task.id, number: 1, role: "builder"}))

    dispatch =
      Repo.insert!(
        Dispatch.changeset(%Dispatch{}, %{
          cycle_id: cycle.id,
          provider: "claude_cli",
          model: "sonnet"
        })
      )

    Repo.insert!(
      Usage.changeset(%Usage{}, %{
        dispatch_id: dispatch.id,
        turn: 1,
        cost_usd: cost_usd
      })
    )

    task
  end

  # Reloads are debounced (FAB-702.3): the screen catches up a moment after the event.
  defp eventually(fun, attempts \\ 40) do
    fun.()
  rescue
    error in ExUnit.AssertionError ->
      if attempts > 0 do
        Process.sleep(50)
        eventually(fun, attempts - 1)
      else
        reraise error, __STACKTRACE__
      end
  end

  # Runs `fun`, then reports the queries the LiveView process itself executed meanwhile.
  defp queries_of(view, fun) do
    test_pid = self()
    view_pid = view.pid
    handler_id = {:board_queries, make_ref()}

    :telemetry.attach(
      handler_id,
      [:factory, :repo, :query],
      fn _event, _measurements, metadata, _config ->
        if self() == view_pid, do: send(test_pid, {:view_query, metadata[:source]})
      end,
      nil
    )

    fun.()
    # Longer than the debounce window, so a reload still pending would have run by now.
    Process.sleep(600)
    :telemetry.detach(handler_id)
    drain_queries([])
  end

  defp drain_queries(acc) do
    receive do
      {:view_query, source} -> drain_queries([source | acc])
    after
      0 -> acc
    end
  end

  defp mount_board(conn, project) do
    {:ok, view, _html} = live(conn, ~p"/board?project_id=#{project.id}&view=board")
    render_async(view)
    view
  end

  describe "reloads are scoped to the project and debounced (FAB-702.3)" do
    test "a burst of transitions reloads once", %{conn: conn} do
      project = project_fixture()
      task = task_fixture(project, %{status: :backlog})
      view = mount_board(conn, project)
      event = %{task_id: task.id, project_id: project.id, from: :backlog, to: :ready}

      single = queries_of(view, fn -> Events.task_transition(event) end)
      burst = queries_of(view, fn -> for _ <- 1..50, do: Events.task_transition(event) end)

      assert single != []
      assert length(burst) == length(single)
    end

    test "an event of another project causes no reload", %{conn: conn} do
      project = project_fixture()
      task_fixture(project, %{status: :backlog})
      other = project_fixture()
      foreign = task_fixture(other, %{status: :backlog})
      view = mount_board(conn, project)

      queries =
        queries_of(view, fn ->
          Events.task_transition(%{
            task_id: foreign.id,
            project_id: other.id,
            from: :backlog,
            to: :ready
          })

          Events.dispatch_turn(%{cost_usd: 1.0}, %{task_id: foreign.id, turn: 1})
          Events.dispatch_stop(%{task_id: foreign.id, outcome: :ok, turns: 1, spent_usd: 1.0})
        end)

      assert queries == []
    end

    test "turn events add the cost to the card without reloading the tasks", %{conn: conn} do
      project = project_fixture()
      task = task_fixture(project, %{status: :backlog})
      view = mount_board(conn, project)

      queries =
        queries_of(view, fn ->
          for turn <- 1..50,
              do: Events.dispatch_turn(%{cost_usd: 0.01}, %{task_id: task.id, turn: turn})
        end)

      refute "tasks" in queries
      assert has_element?(view, "#board-total-cost .whitespace-nowrap", "US$ 0.50")
      assert has_element?(view, "#task-#{task.id}", "US$ 0.50")
    end

    test "the cost on screen follows a stop event", %{conn: conn} do
      project = project_fixture()
      task = task_fixture(project, %{status: :backlog})
      view = mount_board(conn, project)

      assert has_element?(view, "#board-total-cost .whitespace-nowrap", "US$ 0.00")
      spend(task, Decimal.new("1.50"))

      Events.dispatch_stop(%{task_id: task.id, outcome: :ok, turns: 1, spent_usd: 1.5})

      eventually(fn ->
        assert has_element?(view, "#board-total-cost .whitespace-nowrap", "US$ 1.50")
      end)
    end

    test "the run state under the title follows the autopilot switch", %{conn: conn} do
      project = project_fixture()
      _task = task_fixture(project, %{status: :backlog})
      view = mount_board(conn, project)
      assert has_element?(view, "#board-run-state", "Idle")

      view
      |> form("#autopilot-form-#{project.id}", autopilot: %{spend_cap: "1.0", max_rounds: "1"})
      |> render_submit()

      eventually(fn -> assert has_element?(view, "#board-run-state", "Running") end)

      view |> element("#autopilot-disable-#{project.id}") |> render_click()
      eventually(fn -> refute has_element?(view, "#board-run-state", "Running") end)
    end

    test "the autopilot badge follows a stop event", %{conn: conn} do
      project = project_fixture()
      task = task_fixture(project, %{status: :backlog})
      view = mount_board(conn, project)
      assert has_element?(view, "#autopilot-status-#{project.id}", "Disabled")

      pid = Factory.Autopilot.ensure_started(project.id)
      _ = Server.enable(pid, 1.0, 1)

      Events.dispatch_stop(%{task_id: task.id, outcome: :ok, turns: 1, spent_usd: 0.0})

      eventually(fn ->
        refute has_element?(view, "#autopilot-status-#{project.id}", "Disabled")
      end)
    end

    test "the Stop button leaves once the agent is gone and a stop event arrives", %{conn: conn} do
      project = project_fixture()
      task = task_fixture(project, %{status: :in_progress})

      {:ok, pid} =
        AgentSupervisor.start_agent(task.id, :builder, fn ->
          receive do
            :finish -> :ok
          end
        end)

      view = mount_board(conn, project)
      assert has_element?(view, "#controls-stop-#{task.id}")

      ref = Process.monitor(pid)
      send(pid, :finish)
      assert_receive {:DOWN, ^ref, :process, ^pid, _}

      Events.dispatch_stop(%{task_id: task.id, outcome: :ok, turns: 1, spent_usd: 0.0})

      eventually(fn -> refute has_element?(view, "#controls-stop-#{task.id}") end)
    end
  end

  describe "no project selected" do
    test "shows a readable empty state and lists the existing projects", %{conn: conn} do
      project = project_fixture()

      {:ok, view, _html} = live(conn, ~p"/board")

      assert has_element?(view, "#board-empty")
      assert render(view) =~ project.name
    end
  end

  describe "needs you and the latest events (FAB-702.7, FAB-702.10)" do
    test "the list is quiet with nothing to do, and vanishes with no project", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/board")
      refute has_element?(view, "#needs-you")
      refute has_element?(view, "#live-console")

      project_fixture()
      {:ok, view, _html} = live(conn, ~p"/board")
      assert has_element?(view, "#situation", "All quiet")
      refute has_element?(view, "#needs-you")
      assert has_element?(view, "#live-console-log-empty")
      assert has_element?(view, "#live-console a[href='/console']", "Open the full console")
    end

    test "a blocked task is the title and shows under it", %{conn: conn} do
      project = project_fixture()
      task_fixture(project, %{status: :blocked})
      {:ok, view, _html} = live(conn, ~p"/board")

      assert has_element?(view, "#situation", "1 thing needs you")
      assert has_element?(view, "#needs-you", "1 blocked task")
    end

    test "an agent in flight makes the project run, whatever the autopilot says", %{conn: conn} do
      project = project_fixture()
      task = task_fixture(project, %{status: :in_progress})
      in_flight(task, :builder)
      {:ok, view, _html} = live(conn, ~p"/board")

      assert has_element?(view, "#situation", "One agent working")
      assert has_element?(view, "#project-#{project.id}.alive", "Running")
      assert has_element?(view, "#project-#{project.id} .seg .build.live")
    end
  end

  describe "cancelled tasks (FAB-702.6)" do
    test "a project with done and cancelled tasks is Done in the list", %{conn: conn} do
      project = project_fixture()
      task_fixture(project, %{status: :done})
      task_fixture(project, %{status: :cancelled})

      {:ok, view, _html} = live(conn, ~p"/board")

      assert has_element?(view, "#project-#{project.id}", "Done")
    end

    test "a project with only cancelled tasks stays Idle", %{conn: conn} do
      project = project_fixture()
      task_fixture(project, %{status: :cancelled})

      {:ok, view, _html} = live(conn, ~p"/board")

      assert has_element?(view, "#project-#{project.id}", "Idle")
    end

    test "the board total keeps the money spent on cancelled tasks", %{conn: conn} do
      project = project_fixture()
      spend(task_fixture(project, %{status: :done}), Decimal.new("1.00"))
      spend(task_fixture(project, %{status: :cancelled}), Decimal.new("2.00"))

      view = mount_board(conn, project)

      assert has_element?(view, "#board-total-cost .whitespace-nowrap", "US$ 3.00")
      refute has_element?(view, "#column-cancelled")
    end

    test "a live turn of a cancelled task counts once", %{conn: conn} do
      project = project_fixture()
      task = task_fixture(project, %{status: :cancelled})
      view = mount_board(conn, project)

      for turn <- 1..3,
          do: Events.dispatch_turn(%{cost_usd: 0.5}, %{task_id: task.id, turn: turn})

      eventually(fn ->
        assert has_element?(view, "#board-total-cost .whitespace-nowrap", "US$ 1.50")
      end)
    end
  end

  describe "project list" do
    test "the accumulated cost of the project card sits inside a whitespace-nowrap element",
         %{conn: conn} do
      project = project_fixture()
      task = task_fixture(project, %{status: :in_progress})
      spend(task, Decimal.new("0.00"))

      {:ok, view, _html} = live(conn, ~p"/board")

      assert has_element?(view, "#project-#{project.id} .cost .whitespace-nowrap", "0.00")
    end
  end

  describe "unknown project" do
    test "shows a readable error state", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/board?project_id=999999")

      assert has_element?(view, "#board-error")
    end

    test "a malformed (non-numeric) id also shows the error state without crashing",
         %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/board?project_id=abc")

      assert has_element?(view, "#board-error")
    end
  end

  describe "with a project selected" do
    test "renders tasks grouped by the six states plus blocked, with counts", %{conn: conn} do
      project = project_fixture()
      specialist = specialist_fixture(project)

      task_fixture(project, %{status: :backlog})
      task_fixture(project, %{status: :ready})

      in_progress_task =
        task_fixture(project, %{
          status: :in_progress,
          attempts: 2,
          specialist_id: specialist.id
        })

      task_fixture(project, %{status: :in_testing})
      task_fixture(project, %{status: :in_review})
      task_fixture(project, %{status: :done})
      task_fixture(project, %{status: :blocked})

      {:ok, view, _html} = live(conn, ~p"/board?project_id=#{project.id}&view=board")

      html = render_async(view)

      for state <- TaskSchema.states() ++ [:blocked] do
        assert has_element?(view, "#column-#{state}")
      end

      assert has_element?(view, "#column-backlog .col-count", "1")
      assert has_element?(view, "#column-in_progress .col-count", "1")
      assert has_element?(view, "#column-blocked .col-count", "1")

      assert html =~ in_progress_task.code
      assert html =~ specialist.name
      assert html =~ "2"
    end

    test "shows the task's accumulated cost, summed over its turns", %{conn: conn} do
      project = project_fixture()
      task = task_fixture(project, %{status: :in_progress})
      spend(task, Decimal.new("0.42"))

      {:ok, view, _html} = live(conn, ~p"/board?project_id=#{project.id}&view=board")

      assert render_async(view) =~ "0.42"
    end

    test "formats the cost with 2 decimals, never the raw Decimal", %{conn: conn} do
      project = project_fixture()
      task = task_fixture(project, %{status: :in_progress})
      spend(task, Decimal.new("0.412024"))

      {:ok, view, _html} = live(conn, ~p"/board?project_id=#{project.id}&view=board")

      html = render_async(view)

      assert html =~ "US$ 0.41"
      refute html =~ "0.412024"
    end

    test "the task card cost sits inside a whitespace-nowrap element", %{conn: conn} do
      project = project_fixture()
      task = task_fixture(project, %{status: :in_progress})
      spend(task, Decimal.new("0.00"))

      {:ok, view, _html} = live(conn, ~p"/board?project_id=#{project.id}&view=board")
      render_async(view)

      assert has_element?(view, "#task-#{task.id} .whitespace-nowrap", "US$ 0.00")
    end

    test "the project total cost sits inside a whitespace-nowrap element", %{conn: conn} do
      project = project_fixture()
      task = task_fixture(project, %{status: :in_progress})
      spend(task, Decimal.new("0.00"))

      {:ok, view, _html} = live(conn, ~p"/board?project_id=#{project.id}&view=board")
      render_async(view)

      assert has_element?(view, "#board-total-cost .whitespace-nowrap", "US$ 0.00")
    end

    test "a transition emitted on the bus updates the screen without reloading", %{conn: conn} do
      project = project_fixture()
      task = task_fixture(project, %{status: :backlog})

      {:ok, view, _html} = live(conn, ~p"/board?project_id=#{project.id}&view=board")

      render_async(view)

      assert has_element?(view, "#column-backlog .col-count", "1")
      assert has_element?(view, "#column-ready .col-count", "0")

      task
      |> TaskSchema.changeset(%{status: :ready})
      |> Repo.update!()

      Events.task_transition(%{task_id: task.id, from: :backlog, to: :ready})

      eventually(fn ->
        assert has_element?(view, "#column-backlog .col-count", "0")
        assert has_element?(view, "#column-ready .col-count", "1")
      end)
    end
  end

  describe "operation bar" do
    test "renders the autopilot (form with spend cap and maximum rounds) and the queue control",
         %{conn: conn} do
      project = project_fixture()

      {:ok, view, _html} = live(conn, ~p"/board?project_id=#{project.id}&view=board")
      render_async(view)

      assert has_element?(view, "#autopilot-form-#{project.id}")
      assert has_element?(view, "input[name='autopilot[spend_cap]']")
      assert has_element?(view, "input[name='autopilot[max_rounds]']")
      assert has_element?(view, "#queues-status")
    end

    test "an in_progress task with an agent in flight shows the stop button", %{conn: conn} do
      project = project_fixture()
      task = task_fixture(project, %{status: :in_progress})

      {:ok, pid} =
        AgentSupervisor.start_agent(task.id, :builder, fn ->
          receive do
            :finish -> :ok
          end
        end)

      {:ok, view, _html} = live(conn, ~p"/board?project_id=#{project.id}&view=board")
      render_async(view)

      assert has_element?(view, "#controls-stop-#{task.id}")

      send(pid, :finish)
    end
  end

  describe "team - performance per specialist version" do
    test "with no specialist in the project, shows the readable empty state", %{conn: conn} do
      project = project_fixture()

      {:ok, view, _html} = live(conn, ~p"/board?project_id=#{project.id}&view=team")
      render_async(view)

      assert has_element?(view, "#team-empty")
      refute has_element?(view, "#team-table")
    end

    test "shows the table with the specialist versions and the delta in percentage points",
         %{conn: conn} do
      project = project_fixture()
      v1 = specialist_fixture(project, %{identifier: "builder", active: false})
      v2 = specialist_fixture(project, %{identifier: "builder", active: true})

      task_fixture(project, %{status: :done, attempts: 1, specialist_id: v1.id})
      reworked = task_fixture(project, %{status: :done, attempts: 2, specialist_id: v1.id})

      Repo.insert!(
        Cycle.changeset(%Cycle{}, %{
          task_id: reworked.id,
          number: 1,
          role: "verifier",
          outcome: "criteria_failed"
        })
      )

      task_fixture(project, %{status: :done, attempts: 1, specialist_id: v2.id})

      {:ok, view, _html} = live(conn, ~p"/board?project_id=#{project.id}&view=team")
      html = render_async(view)

      assert has_element?(view, "#team-table")
      refute has_element?(view, "#team-empty")

      assert html =~ "builder"
      assert html =~ "50.0"
      assert html =~ "100.0"
      assert html =~ "1.5"
      assert html =~ "criteria failed"
      # v2 against v1: 100.0 - 50.0 = +50.0 percentage points
      assert html =~ "+50.0"
    end
  end

  describe "pending lessons (FAB-707.8)" do
    defp lesson_fixture(project, attrs) do
      base = %{
        project_id: project.id,
        identifier: "builder",
        text: "does not handle nil"
      }

      %Lesson{}
      |> Lesson.changeset(Map.merge(base, attrs))
      |> Repo.insert!()
    end

    test "with no pending lesson, shows the readable empty state", %{conn: conn} do
      project = project_fixture()

      {:ok, view, _html} = live(conn, ~p"/board?project_id=#{project.id}&view=team")
      render_async(view)

      assert has_element?(view, "#lessons-empty")
      refute has_element?(view, "#lessons-list")
    end

    test "Promote creates the new version and leaves the pending list", %{conn: conn} do
      project = project_fixture()
      specialist_fixture(project, %{identifier: "builder"})
      task = task_fixture(project, %{status: :in_review})
      lesson = lesson_fixture(project, %{task_id: task.id})

      {:ok, view, _html} = live(conn, ~p"/board?project_id=#{project.id}&view=team")
      render_async(view)

      assert has_element?(view, "#lesson-promote-#{lesson.id}")

      view |> element("#lesson-promote-#{lesson.id}") |> render_click()

      assert has_element?(view, "#lessons-empty")
      refute has_element?(view, "#lesson-#{lesson.id}")
      assert has_element?(view, "#team-builder-v2")
      assert Repo.get!(Lesson, lesson.id).state == :promoted
    end

    test "Reject changes the state and creates no version", %{conn: conn} do
      project = project_fixture()
      specialist_fixture(project, %{identifier: "builder"})
      task = task_fixture(project, %{status: :in_review})
      lesson = lesson_fixture(project, %{task_id: task.id})

      {:ok, view, _html} = live(conn, ~p"/board?project_id=#{project.id}&view=team")
      render_async(view)

      view |> element("#lesson-reject-#{lesson.id}") |> render_click()

      assert has_element?(view, "#lessons-empty")
      refute has_element?(view, "#lesson-#{lesson.id}")
      refute has_element?(view, "#team-builder-v2")
      assert Repo.get!(Lesson, lesson.id).state == :rejected
    end
  end

  describe "the run and flow views (FAB-702.9)" do
    defp dispatched(task, role, number, outcome) do
      cycle =
        Repo.insert!(
          Cycle.changeset(%Cycle{}, %{
            task_id: task.id,
            number: number,
            role: role,
            outcome: outcome
          })
        )

      Repo.insert!(
        Dispatch.changeset(%Dispatch{}, %{
          cycle_id: cycle.id,
          provider: "fake",
          model: "sonnet-5",
          outcome: outcome,
          started_at: DateTime.add(DateTime.utc_now(), -120, :second),
          finished_at: DateTime.utc_now()
        })
      )
    end

    defp in_flight(task, role) do
      task.id
      |> Worker.new_job(role)
      |> Ecto.Changeset.change(state: "executing", attempted_at: DateTime.utc_now())
      |> Repo.insert!()
    end

    defp open(conn, project, view) do
      {:ok, view, _html} = live(conn, ~p"/board?project_id=#{project.id}&view=#{view}")
      render_async(view)
      view
    end

    test "run is the view that opens, and the pills change it without a new mount", %{conn: conn} do
      project = project_fixture()
      {:ok, view, _html} = live(conn, ~p"/board?project_id=#{project.id}")
      render_async(view)
      assert has_element?(view, "#run")

      for {pill, id} <- [{"Flow", "#flow"}, {"Board", "#board-columns"}, {"Team", "#team"}] do
        view |> element(".views a", pill) |> render_click()
        assert has_element?(view, id)
        assert has_element?(view, ".views a[aria-current=page]", pill)
        refute has_element?(view, "#run")
      end

      view |> element(".views a", "Run") |> render_click()
      assert has_element?(view, "#run[data-run]")
      assert has_element?(open(conn, project, "nonsense"), "#run")
    end

    test "with nothing dispatched, both say so and what to do", %{conn: conn} do
      project = project_fixture()
      view = open(conn, project, "run")

      assert has_element?(view, "#situation", "No tasks yet")
      assert has_element?(view, "#run-empty", "Start the autopilot")
      refute has_element?(view, "#replay")

      assert has_element?(open(conn, project, "flow"), "#flow-empty", "Start the autopilot")
    end

    test "at rest: the last activity, Replay, and no light running in the flow", %{conn: conn} do
      project = project_fixture()
      task = task_fixture(project, %{status: :in_progress, attempts: 1})
      dispatched(task, "builder", 1, "end_turn")
      dispatched(task, "verifier", 1, "criterion_failed")

      view = open(conn, project, "run")
      assert has_element?(view, "#situation", "Between tasks")
      assert has_element?(view, "#replay", "Replay")
      assert has_element?(view, "#agents-now .verifier", "Failed")
      assert has_element?(view, "#latest", "failed the tests")

      assert %{"live" => [], "items" => [built, failed], "tasks" => tasks} = seed(view)
      assert %{"role" => "builder", "passed" => true} = built
      assert %{"role" => "verifier", "passed" => false, "finish" => finish} = failed
      assert finish > failed["start"]
      assert tasks == %{"#{task.id}" => [task.code, task.title]}

      flow = open(conn, project, "flow")
      assert has_element?(flow, "#flow svg.wide", "1 failed the tests")
      refute has_element?(flow, "#flow svg.wide", "sent back by review")
      refute has_element?(flow, "#flow .dot")
    end

    test "alive: the title counts the agents, each has a card with its clock", %{conn: conn} do
      project = project_fixture()
      task = task_fixture(project, %{status: :in_progress})
      other = task_fixture(project, %{status: :in_testing})
      dispatched(task, "builder", 1, "end_turn")
      in_flight(task, :builder)
      in_flight(other, :verifier)

      view = open(conn, project, "run")
      assert has_element?(view, "#situation", "Two agents working")
      assert has_element?(view, "#board-run-state", "Running")
      assert has_element?(view, "#agents-now .builder time[data-since]")
      assert has_element?(view, "#agents-now .verifier", other.title)
      assert has_element?(view, "#cells .build[data-task='#{task.id}']")
      refute has_element?(view, "#replay")
      assert %{"live" => [%{"finish" => nil}, _]} = seed(view)

      flow = open(conn, project, "flow")
      assert has_element?(flow, "#flow .dot")
      assert has_element?(flow, "#flow svg.wide .chip.builder", task.code)
    end

    test "a dispatch that starts and one that ends reach the open tape as events", %{conn: conn} do
      project = project_fixture()
      task = task_fixture(project, %{status: :in_progress})
      dispatched(task, "builder", 1, "end_turn")
      view = open(conn, project, "run")
      seeded = seed(view)

      job = in_flight(task, :builder)
      Events.dispatch_start(%{task_id: task.id, role: :builder, model: "sonnet-5"})
      task_id = task.id
      assert_push_event(view, "run", %{live: [%{task: ^task_id}], items: []}, 2_000)
      eventually(fn -> assert has_element?(view, "#situation", "One agent working") end)

      Repo.delete!(job)
      %{id: id} = dispatched(task, "verifier", 1, "approved")
      Events.dispatch_stop(%{task_id: task.id, outcome: :ok, turns: 1, spent_usd: 0.0})
      assert_push_event(view, "run", %{live: [], items: [%{id: ^id}]}, 2_000)
      assert seed(view) == seeded
    end

    test "a finished project names itself, makes Replay the main button and the pilot second",
         %{conn: conn} do
      project = project_fixture()
      task = task_fixture(project, %{status: :done})
      dispatched(task, "builder", 1, "end_turn")

      view = open(conn, project, "run")
      assert has_element?(view, "#situation", "#{project.name} is finished")
      assert has_element?(view, "#replay.btn-primary", "Replay")
      refute has_element?(view, "#operation-bar summary.btn-primary")
      assert has_element?(open(conn, project, "board"), "#board-columns[data-finished]")

      other = project_fixture()
      task_fixture(other, %{status: :in_progress})
      refute has_element?(open(conn, other, "board"), "#board-columns[data-finished]")
    end

    test "a clock past the hour reads hours and minutes", %{conn: conn} do
      project = project_fixture()
      task = task_fixture(project, %{status: :in_progress})

      task.id
      |> Worker.new_job(:builder)
      |> Ecto.Changeset.change(
        state: "executing",
        attempted_at: DateTime.add(DateTime.utc_now(), -(4 * 3600 + 46 * 60 + 5), :second)
      )
      |> Repo.insert!()

      assert has_element?(open(conn, project, "run"), "#agents-now time", "4h 46m")
    end

    test "a blocked task is in the title, with the way to the board", %{conn: conn} do
      project = project_fixture()
      task_fixture(project, %{status: :blocked})
      view = open(conn, project, "run")

      assert has_element?(view, "#situation", "Blocked: 1 task needs you")
      assert has_element?(view, ".hero a[href*='view=board']", "1 blocked task needs you")
    end

    test "a long Done column shows twelve and unfolds", %{conn: conn} do
      project = project_fixture()
      for _ <- 1..14, do: task_fixture(project, %{status: :done})
      view = open(conn, project, "board")

      assert has_element?(view, "#column-done .col-count", "14")
      assert cards(view) == 12
      view |> element("#show-all-done", "Show all 14") |> render_click()
      assert cards(view) == 14
    end

    defp cards(view),
      do:
        view
        |> render()
        |> LazyHTML.from_fragment()
        |> LazyHTML.query("#column-done article")
        |> Enum.count()

    defp seed(view) do
      [json] =
        view
        |> element("#run")
        |> render()
        |> LazyHTML.from_fragment()
        |> LazyHTML.attribute("data-run")

      Jason.decode!(json)
    end
  end

  describe "a blocked task (FAB-405.5): the motive and the human's two doors" do
    defp blocked_fixture(project) do
      task = task_fixture(project, %{status: :blocked, attempts: 3})

      Repo.insert!(
        Cycle.changeset(%Cycle{}, %{
          task_id: task.id,
          number: 3,
          role: "ladder",
          outcome: "blocked",
          report: "environment: npm install times out (EBUSY)"
        })
      )

      task
    end

    test "the card shows the motive of the block and both actions, each asking for confirmation",
         %{conn: conn} do
      project = project_fixture()
      task = blocked_fixture(project)

      {:ok, view, _html} = live(conn, ~p"/board?project_id=#{project.id}&view=board")
      _ = render_async(view)

      assert view |> element("#blocked-motive-#{task.id}") |> render() =~
               "environment: npm install times out (EBUSY)"

      assert has_element?(view, "#blocked-reopen-#{task.id}[data-confirm]")
      assert has_element?(view, "#blocked-replan-form-#{task.id} textarea[name=note]")
      assert has_element?(view, "#blocked-replan-#{task.id}[data-confirm]")
    end

    test "Reopen creates the substitute and the board shows it", %{conn: conn} do
      project = project_fixture()
      task = blocked_fixture(project)

      {:ok, view, _html} = live(conn, ~p"/board?project_id=#{project.id}&view=board")
      _ = render_async(view)

      view |> element("#blocked-reopen-#{task.id}") |> render_click()

      clone = Repo.get_by!(TaskSchema, replanned_from_id: task.id)
      assert clone.attempts == 0
      assert Repo.get!(TaskSchema, task.id).status == :cancelled

      html = render(view)
      assert html =~ clone.code
      assert has_element?(view, "#column-ready #task-#{clone.id}")
      refute has_element?(view, "#column-blocked #task-#{task.id}")
    end

    test "Replan with a note does not send without a note", %{conn: conn} do
      project = project_fixture()
      task = blocked_fixture(project)

      {:ok, view, _html} = live(conn, ~p"/board?project_id=#{project.id}&view=board")
      _ = render_async(view)

      html =
        view
        |> form("#blocked-replan-form-#{task.id}", %{note: "   "})
        |> render_submit()

      assert html =~ "Add a note for the planner first."
      assert Repo.get!(TaskSchema, task.id).status == :blocked

      assert Repo.all(from(c in Cycle, where: c.task_id == ^task.id and c.role == "human")) ==
               []
    end
  end
end
