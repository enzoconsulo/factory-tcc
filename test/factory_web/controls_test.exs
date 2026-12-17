defmodule FactoryWeb.Components.ControlsTest do
  @moduledoc """
  Stop kills the process and returns the task to the queue with reason `:stopped_by_operator`;
  the stop does NOT cost a cycle; Resume re-queues after committing partial work; and the
  confirmation shows the accumulated spend before stopping.

  `FactoryWeb.Components.Controls` is a `Phoenix.LiveComponent` with its own events, tested in
  isolation via `live_isolated/3` over a minimal host LiveView defined here.
  """

  use FactoryWeb.ConnCase

  import Ecto.Query, only: [from: 2]
  import Phoenix.LiveViewTest

  alias Factory.Agents.Supervisor, as: AgentSupervisor
  alias Factory.Events
  alias Factory.Projects.Project
  alias Factory.Repo
  alias Factory.Tasks.Area
  alias Factory.Tasks.Cycle
  alias Factory.Tasks.Dispatch
  alias Factory.Tasks.Task, as: TaskSchema
  alias Factory.Tasks.Usage
  alias Factory.Tools.Command

  @moduletag :capture_log

  defmodule HostLive do
    @moduledoc false
    use FactoryWeb, :live_view

    @impl true
    def mount(_params, %{"task_id" => task_id}, socket) do
      {:ok, assign(socket, task_id: task_id)}
    end

    @impl true
    def render(assigns) do
      ~H"""
      <.live_component module={FactoryWeb.Components.Controls} id="controls" task_id={@task_id} />
      """
    end
  end

  defp unique, do: System.unique_integer([:positive])

  defp git_root do
    root = Path.join([File.cwd!(), "_build", "test", "tmp", "controls-#{unique()}"])

    File.mkdir_p!(root)
    {:ok, _} = git(root, ["init"])
    {:ok, _} = git(root, ["config", "user.email", "factory@test.local"])
    {:ok, _} = git(root, ["config", "user.name", "Test Factory"])

    on_exit(fn -> File.rm_rf(root) end)
    root
  end

  defp git(root, args), do: Command.run(root, "git", args)

  defp project_fixture(attrs \\ %{}) do
    defaults = %{name: "project-#{unique()}", path: "C:/tmp/no-git-#{unique()}"}

    %Project{}
    |> Project.changeset(Map.merge(defaults, attrs))
    |> Repo.insert!()
  end

  defp task_fixture(project, attrs \\ %{}) do
    defaults = %{
      project_id: project.id,
      code: "T-#{100 + unique()}",
      title: "test task",
      status: :in_progress,
      attempts: 1
    }

    %TaskSchema{}
    |> TaskSchema.changeset(Map.merge(defaults, attrs))
    |> Repo.insert!()
  end

  defp area_fixture(task, path) do
    %Area{}
    |> Area.changeset(%{task_id: task.id, path: path})
    |> Repo.insert!()

    task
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
      Usage.changeset(%Usage{}, %{dispatch_id: dispatch.id, turn: 1, cost_usd: cost_usd})
    )

    task
  end

  defp write(root, path, content) do
    absolute = Path.join(root, path)
    File.mkdir_p!(Path.dirname(absolute))
    File.write!(absolute, content)
  end

  defp log(root) do
    {:ok, %{stdout: output}} = git(root, ["log", "-1", "--pretty=%s"])
    String.trim(output)
  end

  defp mount_host(conn, task) do
    live_isolated(conn, HostLive, session: %{"task_id" => task.id})
  end

  # An agent that only finishes when told `:finish`, so it shows up in
  # `Agents.Supervisor.list/0` and can be stopped by the test.
  defp blocked_until_told do
    fn ->
      receive do
        :finish -> :ok
      end
    end
  end

  describe "Stop" do
    test "shows the accumulated spend before stopping", %{conn: conn} do
      project = project_fixture()
      task = task_fixture(project)
      spend(task, Decimal.new("1.2345"))

      {:ok, pid} = AgentSupervisor.start_agent(task.id, :builder, blocked_until_told())
      {:ok, view, _html} = mount_host(conn, task)

      view |> element("#controls-stop-#{task.id}") |> render_click()

      assert has_element?(view, "#controls-spent-#{task.id}")
      assert render(view) =~ "1.2345"

      send(pid, :finish)
    end

    test "kills the process and returns the task to the queue with reason :stopped_by_operator",
         %{conn: conn} do
      project = project_fixture()
      task = task_fixture(project)

      {:ok, pid} = AgentSupervisor.start_agent(task.id, :builder, blocked_until_told())
      {:ok, view, _html} = mount_host(conn, task)

      Events.subscribe()
      ref = Process.monitor(pid)

      view |> element("#controls-stop-#{task.id}") |> render_click()
      view |> element("#controls-confirm-stop-#{task.id}") |> render_click()

      assert_receive {:DOWN, ^ref, :process, ^pid, _reason}

      assert_receive {:factory, [:factory, :task, :transition], _measurements, metadata}
      assert metadata.task_id == task.id
      assert metadata.reason == :stopped_by_operator

      refute Enum.any?(AgentSupervisor.list(), &(&1.task_id == task.id))
      assert render(view) =~ "returned to the queue"
    end

    test "does not cost a cycle — attempts and the cycle count stay intact", %{conn: conn} do
      project = project_fixture()
      task = task_fixture(project, %{attempts: 1})

      {:ok, pid} = AgentSupervisor.start_agent(task.id, :builder, blocked_until_told())
      {:ok, view, _html} = mount_host(conn, task)

      ref = Process.monitor(pid)
      view |> element("#controls-stop-#{task.id}") |> render_click()
      view |> element("#controls-confirm-stop-#{task.id}") |> render_click()
      assert_receive {:DOWN, ^ref, :process, ^pid, _reason}

      reloaded = Repo.get!(TaskSchema, task.id)
      assert reloaded.attempts == 1
      assert reloaded.status == :in_progress
      assert Repo.aggregate(from(c in Cycle, where: c.task_id == ^task.id), :count) == 0
    end

    test "cancelling the confirmation stops nothing", %{conn: conn} do
      project = project_fixture()
      task = task_fixture(project)

      {:ok, pid} = AgentSupervisor.start_agent(task.id, :builder, blocked_until_told())
      {:ok, view, _html} = mount_host(conn, task)

      view |> element("#controls-stop-#{task.id}") |> render_click()
      view |> element("#controls-cancel-stop-#{task.id}") |> render_click()

      refute has_element?(view, "#controls-confirm-#{task.id}")
      assert has_element?(view, "#controls-stop-#{task.id}")
      assert Enum.any?(AgentSupervisor.list(), &(&1.task_id == task.id))

      send(pid, :finish)
    end
  end

  describe "Resume" do
    test "re-queues and first commits partial work when there is some", %{conn: conn} do
      root = git_root()
      project = project_fixture(%{path: root})
      task = task_fixture(project, %{status: :in_testing, attempts: 1})
      task = area_fixture(task, "lib/partial.ex")

      write(root, "lib/partial.ex", "defmodule Partial, do: :ok")

      {:ok, view, _html} = mount_host(conn, task)

      assert has_element?(view, "#controls-resume-#{task.id}")
      view |> element("#controls-resume-#{task.id}") |> render_click()

      reloaded = Repo.get!(TaskSchema, task.id)
      assert reloaded.status == :in_progress

      assert log(root) =~ "recovery"
      assert {:ok, %{code: 0, stdout: status}} = git(root, ["status", "--porcelain"])
      assert String.trim(status) == ""

      assert render(view) =~ "committed"
    end

    test "does not show while the agent is still in flight", %{conn: conn} do
      project = project_fixture()
      task = task_fixture(project)

      {:ok, pid} = AgentSupervisor.start_agent(task.id, :builder, blocked_until_told())
      {:ok, view, _html} = mount_host(conn, task)

      refute has_element?(view, "#controls-resume-#{task.id}")

      send(pid, :finish)
    end
  end
end
