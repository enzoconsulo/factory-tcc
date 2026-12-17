defmodule FactoryWeb.ConsoleLiveTest do
  @moduledoc """
  The "in flight" list comes from the `Registry` and disappears when the agent finishes, cost
  is shown PER TASK with the cache split, and the quota wall appears (and disappears) from
  events, without depending on `Factory.Quota` running.

  The layout has its own header with navigation to `/board` and `/console` (nothing left of
  the Phoenix generator), and the cost table has a Project column and formatted numbers.
  """

  use FactoryWeb.ConnCase

  import Phoenix.LiveViewTest

  alias Factory.Agents.Supervisor, as: AgentSupervisor
  alias Factory.Events
  alias Factory.Projects.Project
  alias Factory.Repo
  alias Factory.Tasks.Cycle
  alias Factory.Tasks.Dispatch
  alias Factory.Tasks.Task, as: TaskSchema
  alias Factory.Tasks.Usage

  defp project_fixture do
    number = System.unique_integer([:positive])

    %Project{}
    |> Project.changeset(%{name: "Project #{number}", path: "C:/projects/p#{number}"})
    |> Repo.insert!()
  end

  defp task_fixture(project, attrs \\ %{}) do
    number = System.unique_integer([:positive])

    base = %{
      project_id: project.id,
      code: "T-#{String.pad_leading(to_string(number), 3, "0")}",
      title: "Task #{number}",
      status: :in_progress,
      attempts: 0
    }

    %TaskSchema{}
    |> TaskSchema.changeset(Map.merge(base, attrs))
    |> Repo.insert!()
  end

  defp spend(task, attrs) do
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

    base = %{dispatch_id: dispatch.id, turn: 1}

    Repo.insert!(Usage.changeset(%Usage{}, Map.merge(base, attrs)))

    task
  end

  # An agent that only finishes when told `:finish_normally`.
  defp wait_for_order do
    fn ->
      receive do
        :finish_normally -> :ok
      end
    end
  end

  describe "layout" do
    test "shows its own header and nothing left of the Phoenix generator", %{conn: conn} do
      {:ok, view, html} = live(conn, ~p"/console")

      assert html =~ "Factory"
      assert has_element?(view, ~s(a[href="/board"]))
      assert has_element?(view, ~s(a[href="/console"]))
      refute html =~ "Get Started"
      refute html =~ "phoenixframework.org"
    end
  end

  describe "in flight" do
    test "comes from the Registry and disappears when the agent finishes", %{conn: conn} do
      project = project_fixture()
      task = task_fixture(project)

      {:ok, pid} = AgentSupervisor.start_agent(task.id, :builder, wait_for_order())

      {:ok, view, _html} = live(conn, ~p"/console")
      send(view.pid, :refresh_in_flight)

      assert has_element?(view, "#agent-#{task.id}")
      assert render(view) =~ task.code

      ref = Process.monitor(pid)
      send(pid, :finish_normally)
      assert_receive {:DOWN, ^ref, :process, ^pid, :normal}

      send(view.pid, :refresh_in_flight)

      refute has_element?(view, "#agent-#{task.id}")
    end

    test "shows the empty state when there is no agent", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/console")

      assert has_element?(view, "#in-flight-empty")
    end
  end

  describe "cost per task" do
    test "is shown per task, with the cache write/read split visible", %{conn: conn} do
      project = project_fixture()
      task = task_fixture(project)

      spend(task, %{
        input_tokens: 1000,
        cache_write_tokens: 321,
        cache_read_tokens: 4500,
        output_tokens: 77,
        cost_usd: Decimal.new("0.1234")
      })

      {:ok, view, _html} = live(conn, ~p"/console")

      assert has_element?(view, "#cost-#{task.id}")

      html = render(view)
      assert html =~ task.code
      assert html =~ project.name
      assert html =~ "321"
      assert html =~ "1,000"
      assert html =~ "4,500"
      assert html =~ "US$ 0.12"
    end

    test "shows the empty state when no task has spent anything", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/console")

      assert has_element?(view, "#cost-empty")
    end
  end

  describe "cost follows turns incrementally (FAB-702.3)" do
    test "a turn adds to the task row without running the global aggregate", %{conn: conn} do
      project = project_fixture()
      task = task_fixture(project)

      spend(task, %{
        input_tokens: 100,
        cache_write_tokens: 0,
        cache_read_tokens: 0,
        output_tokens: 0,
        cost_usd: Decimal.new("1.00")
      })

      {:ok, view, _html} = live(conn, ~p"/console")
      assert has_element?(view, "#cost-#{task.id}", "US$ 1.00")

      test_pid = self()
      view_pid = view.pid
      handler_id = {:console_queries, make_ref()}

      :telemetry.attach(
        handler_id,
        [:factory, :repo, :query],
        fn _e, _m, _meta, _c -> if self() == view_pid, do: send(test_pid, :view_query) end,
        nil
      )

      Events.dispatch_turn(
        %{
          input_tokens: 50,
          cache_write_tokens: 0,
          cache_read_tokens: 0,
          output_tokens: 0,
          cost_usd: 0.5
        },
        %{task_id: task.id, turn: 2}
      )

      html = render(view)
      :telemetry.detach(handler_id)

      assert html =~ "US$ 1.50"
      assert html =~ "150"
      refute_received :view_query
    end
  end

  describe "quota wall" do
    # The LiveView reads the GLOBAL `Factory.Quota` on mount; rearm it first so the test does
    # not depend on another test having left the wall hit.
    setup do
      if pid = Process.whereis(Factory.Quota) do
        if Factory.Quota.hit?(pid), do: :ok = Factory.Quota.rearm(pid)
      end

      :ok
    end

    test "appears with the reopen time when active and disappears on rearm", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/console")

      refute has_element?(view, "#quota-hit")

      reopens_at = DateTime.add(DateTime.utc_now(), 3600, :second)
      Events.quota_hit(%{reopens_at: reopens_at})

      assert has_element?(view, "#quota-hit")
      assert render(view) =~ Calendar.strftime(reopens_at, "%H:%M")

      Events.quota_rearm()

      refute has_element?(view, "#quota-hit")
    end
  end

  describe "selected agent console" do
    test "shows the turn and the tool called after selecting the agent", %{conn: conn} do
      project = project_fixture()
      task = task_fixture(project)

      {:ok, pid} = AgentSupervisor.start_agent(task.id, :builder, wait_for_order())

      {:ok, view, _html} = live(conn, ~p"/console")
      send(view.pid, :refresh_in_flight)

      assert has_element?(view, "#console-select")

      view
      |> element("#agent-#{task.id} button")
      |> render_click()

      refute has_element?(view, "#console-select")
      assert has_element?(view, "#console-empty")

      Events.dispatch_turn(
        %{
          input_tokens: 10,
          cache_write_tokens: 2,
          cache_read_tokens: 100,
          output_tokens: 5,
          cost_usd: 0.01
        },
        %{task_id: task.id, turn: 1, tool: "Bash"}
      )

      html = render(view)
      refute html =~ "console-empty"
      assert html =~ "turn 1"
      assert html =~ "Bash"

      send(pid, :finish_normally)
    end
  end

  describe "event log" do
    test "opens with the newest cycle first and says so when there is none", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/console")
      assert has_element?(view, "#event-log-empty")
      refute has_element?(view, "#console")

      task = task_fixture(project_fixture())
      spend(task, %{input_tokens: 1, output_tokens: 1, cost_usd: 0.25})
      Events.task_transition(%{task_id: task.id, project_id: task.project_id})

      assert has_element?(view, "#event-log .group", task.code)
      assert has_element?(view, "#event-log li", "US$ 0.25")
    end

    test "the pills filter what was sent back and what was approved, and the strip draws them",
         %{conn: conn} do
      task = task_fixture(project_fixture())
      now = DateTime.utc_now()

      for {role, outcome, ago} <- [
            {"verifier", "criterion_failed", 240},
            {"reviewer", "approved", 60}
          ] do
        cycle =
          Repo.insert!(
            Cycle.changeset(%Cycle{}, %{task_id: task.id, number: 1, role: role, outcome: outcome})
          )

        Repo.insert!(
          Dispatch.changeset(%Dispatch{}, %{
            cycle_id: cycle.id,
            provider: "fake",
            model: "sonnet",
            outcome: outcome,
            started_at: DateTime.add(now, -ago, :second),
            finished_at: DateTime.add(now, -ago + 30, :second)
          })
        )
      end

      {:ok, view, _html} = live(conn, ~p"/console")
      assert has_element?(view, "#strip rect.back")
      assert has_element?(view, "#strip rect.reviewer")
      assert has_element?(view, "#event-log li", "failed the tests")
      assert has_element?(view, "#event-log li", "approved it")

      view |> element("#events button", "Sent back") |> render_click()
      assert has_element?(view, "#event-log li", "failed the tests")
      refute has_element?(view, "#event-log li", "approved it")

      view |> element("#events button", "Approved") |> render_click()
      refute has_element?(view, "#event-log li", "failed the tests")
      assert has_element?(view, "#event-log li", "approved it")
    end
  end

  describe "live worktrees" do
    alias Factory.Publishing.Worktree
    alias Factory.Tools.Command

    setup do
      found = Application.fetch_env(:factory, :isolation)

      on_exit(fn ->
        case found do
          {:ok, value} -> Application.put_env(:factory, :isolation, value)
          :error -> Application.delete_env(:factory, :isolation)
        end
      end)

      base = Path.join(System.tmp_dir!(), "console-wt-#{System.unique_integer([:positive])}")
      root = Path.join(base, "repo")
      File.mkdir_p!(root)
      on_exit(fn -> File.rm_rf(base) end)

      for args <- [
            ["init", "-b", "main"],
            ["config", "user.email", "t@t.local"],
            ["config", "user.name", "T"],
            ["commit", "--allow-empty", "-m", "initial"]
          ] do
        {:ok, %{code: 0}} = Command.run(root, "git", args)
      end

      project =
        %Project{}
        |> Project.changeset(%{name: "WT #{System.unique_integer([:positive])}", path: root})
        |> Repo.insert!()

      %{project: project, root: root, base: base}
    end

    test "lists the tasks with a live worktree, with branch and role in flight",
         %{conn: conn, project: project, root: root, base: base} do
      Application.put_env(:factory, :isolation, :worktree)
      task = task_fixture(project, %{code: "T-900"})
      {:ok, _tree} = Worktree.ensure(root, project.id, "T-900", base: Path.join(base, "wt"))
      {:ok, pid} = AgentSupervisor.start_agent(task.id, :builder, wait_for_order())

      {:ok, view, _html} = live(conn, ~p"/console")
      send(view.pid, :refresh_in_flight)

      assert has_element?(view, "#worktrees")
      assert has_element?(view, "#worktree-T-900", "task/T-900")
      assert has_element?(view, "#worktree-T-900", "builder")

      send(pid, :finish_normally)
    end

    test "worktree mode without any: the empty state; shared mode: no block at all",
         %{conn: conn} do
      Application.put_env(:factory, :isolation, :worktree)
      {:ok, view, _html} = live(conn, ~p"/console")
      refute has_element?(view, "#worktrees")

      Application.put_env(:factory, :isolation, :shared)
      {:ok, view, _html} = live(conn, ~p"/console")
      refute has_element?(view, "#worktrees")
    end

    test "a project with no task in flight is not asked about its worktrees",
         %{conn: conn, project: project, root: root, base: base} do
      Application.put_env(:factory, :isolation, :worktree)
      wt = Path.join(base, "wt")
      task_fixture(project, %{code: "T-901", status: :done})
      {:ok, _} = Worktree.ensure(root, project.id, "T-901", base: wt)

      {:ok, view, _html} = live(conn, ~p"/console")
      send(view.pid, :refresh_in_flight)

      refute has_element?(view, "#worktree-T-901")
      refute has_element?(view, "#worktrees")
    end
  end
end
