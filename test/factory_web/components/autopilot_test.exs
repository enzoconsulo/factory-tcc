defmodule FactoryWeb.Components.AutopilotTest do
  @moduledoc """
  Enabling through the component with both caps reaches the `Server` (`state/1` with
  `enabled?: true`); without one of them it shows the error and does not enable; the stop
  reason is readable; and the autopilot process SURVIVES the end of the LiveView process that
  started it.

  `Components.Autopilot` is a `Phoenix.LiveComponent` with its own events
  (`phx-target={@myself}`), tested in isolation via `live_isolated/3`.
  """

  use FactoryWeb.ConnCase

  import Phoenix.LiveViewTest

  alias Ecto.Adapters.SQL.Sandbox
  alias Factory.Autopilot.Server
  alias Factory.Projects.Project
  alias Factory.Repo
  alias Factory.Tasks.Task
  alias FactoryWeb.Components.Autopilot

  defmodule HostLive do
    @moduledoc false
    use FactoryWeb, :live_view

    @impl true
    def mount(_params, %{"project_id" => project_id}, socket) do
      {:ok, assign(socket, project_id: project_id)}
    end

    @impl true
    def render(assigns) do
      ~H"""
      <.live_component
        module={FactoryWeb.Components.Autopilot}
        id="autopilot"
        project_id={@project_id}
      />
      """
    end
  end

  defp unique, do: System.unique_integer([:positive])

  defp project_fixture(attrs \\ %{}) do
    defaults = %{name: "project-#{unique()}", path: "C:/tmp/no-git-#{unique()}"}

    %Project{}
    |> Project.changeset(Map.merge(defaults, attrs))
    |> Repo.insert!()
  end

  # With no `ready` task the autopilot enables and, in the same evaluation, decides to stop
  # (`no_ready_task`); staying enabled needs something for the round to dispatch.
  defp ready_task_fixture(project) do
    %Task{}
    |> Task.changeset(%{
      project_id: project.id,
      code: "T-#{900 + unique()}",
      title: "task ready for the autopilot",
      status: :ready
    })
    |> Repo.insert!()
  end

  defp mount_host(conn, project) do
    live_isolated(conn, HostLive, session: %{"project_id" => project.id})
  end

  # The server runs in its own process, so its database calls must be allowed in the test
  # sandbox, which by default only allows the process that opened it.
  defp allow_database(pid), do: Sandbox.allow(Repo, self(), pid)

  describe "Enable" do
    test "with both caps reaches the Server (state/1 with enabled?: true)", %{conn: conn} do
      project = project_fixture()
      ready_task_fixture(project)
      {:ok, view, _html} = mount_host(conn, project)

      pid = GenServer.whereis(Server.name(project.id))
      assert is_pid(pid)
      allow_database(pid)

      view
      |> form("#autopilot-form-#{project.id}",
        autopilot: %{"spend_cap" => "5.0", "max_rounds" => "3"}
      )
      |> render_submit()

      assert Server.state(pid).enabled? == true
      assert has_element?(view, "#autopilot-status-#{project.id}")
      refute has_element?(view, "#autopilot-error-#{project.id}")
    end

    test "without one of the caps, shows the error and does not enable", %{conn: conn} do
      project = project_fixture()
      {:ok, view, _html} = mount_host(conn, project)

      pid = GenServer.whereis(Server.name(project.id))
      allow_database(pid)

      view
      |> form("#autopilot-form-#{project.id}",
        autopilot: %{"spend_cap" => "5.0", "max_rounds" => ""}
      )
      |> render_submit()

      assert Server.state(pid).enabled? == false
      assert has_element?(view, "#autopilot-error-#{project.id}")
      assert render(view) =~ "maximum number of rounds"
    end
  end

  describe "readable stop reason" do
    @reasons [
      :disabled,
      :no_ready_task,
      :replanning,
      :stalled,
      :failure,
      :spend_cap,
      :max_rounds
    ]

    # Forces each reason straight into the `Server` state (`:sys.replace_state/2`), cheaper
    # than reproducing the event sequence `Decision` would need for each of the seven.
    # `send_update/3` triggers the same `update/2` the LiveView would call.
    test "all seven reason atoms are shown without underscores", %{conn: conn} do
      project = project_fixture()
      {:ok, view, _html} = mount_host(conn, project)

      pid = GenServer.whereis(Server.name(project.id))
      allow_database(pid)

      for reason <- @reasons do
        :sys.replace_state(pid, fn state -> %{state | enabled?: false, stop_reason: reason} end)

        Phoenix.LiveView.send_update(view.pid, Autopilot,
          id: "autopilot",
          project_id: project.id
        )

        text = view |> element("#autopilot-status-#{project.id}") |> render()

        refute text =~ "_", "reason #{inspect(reason)} showed an underscore: #{text}"
      end
    end

    test ":no_ready_task shows \"no task is ready\"", %{conn: conn} do
      project = project_fixture()
      {:ok, view, _html} = mount_host(conn, project)

      pid = GenServer.whereis(Server.name(project.id))
      allow_database(pid)

      :sys.replace_state(pid, fn state ->
        %{state | enabled?: false, stop_reason: :no_ready_task}
      end)

      Phoenix.LiveView.send_update(view.pid, Autopilot,
        id: "autopilot",
        project_id: project.id
      )

      assert view |> element("#autopilot-status-#{project.id}") |> render() =~
               "no task is ready"
    end
  end

  describe "process survival" do
    # `live_isolated/3` links the test process to its own machinery; killing `view.pid` would
    # take the test down for a reason unrelated to the autopilot. To prove only that "whoever
    # created the autopilot can die without taking it along", `update/2` (the callback the
    # LiveView runs on mount) is called from a plain, disposable process.
    test "the autopilot process survives the end of the process that created it", %{conn: _conn} do
      project = project_fixture()
      creator = self()

      creator_process =
        spawn(fn ->
          {:ok, _socket} =
            Autopilot.update(
              %{id: "autopilot", project_id: project.id},
              %Phoenix.LiveView.Socket{}
            )

          send(creator, :created)

          receive do
            :may_die -> :ok
          end
        end)

      assert_receive :created, 200

      pid = GenServer.whereis(Server.name(project.id))
      assert is_pid(pid)

      autopilot_ref = Process.monitor(pid)
      creator_ref = Process.monitor(creator_process)

      send(creator_process, :may_die)
      assert_receive {:DOWN, ^creator_ref, :process, ^creator_process, _reason}, 200

      refute_receive {:DOWN, ^autopilot_ref, :process, ^pid, _reason}, 200
      assert Process.alive?(pid)
    end
  end

  # R-F8 / FAB-704.7: the "foundation only" box beside the spend cap.
  describe "foundation only" do
    test "the box reaches the Server, the enabled view says it, the stop reads", %{conn: conn} do
      project = project_fixture()
      ready_task_fixture(project)
      {:ok, view, _html} = mount_host(conn, project)

      pid = GenServer.whereis(Server.name(project.id))
      allow_database(pid)

      assert has_element?(
               view,
               "#autopilot-form-#{project.id} input[name='autopilot[foundation_only]']"
             )

      view
      |> form("#autopilot-form-#{project.id}",
        autopilot: %{"spend_cap" => "1.5", "max_rounds" => "5", "foundation_only" => "true"}
      )
      |> render_submit()

      assert Server.state(pid).foundation_only?
      assert has_element?(view, "#autopilot-foundation-#{project.id}")

      :sys.replace_state(pid, fn state ->
        %{
          state
          | enabled?: false,
            stop_reason: :foundation_done,
            stop_detail: "foundation layer finished: 1 done, 0 blocked"
        }
      end)

      Phoenix.LiveView.send_update(view.pid, Autopilot, id: "autopilot", project_id: project.id)

      assert view |> element("#autopilot-status-#{project.id}") |> render() =~
               "foundation layer finished: 1 done, 0 blocked"
    end

    test "unchecked, the autopilot runs the whole plan", %{conn: conn} do
      project = project_fixture()
      ready_task_fixture(project)
      {:ok, view, _html} = mount_host(conn, project)

      pid = GenServer.whereis(Server.name(project.id))
      allow_database(pid)

      view
      |> form("#autopilot-form-#{project.id}",
        autopilot: %{"spend_cap" => "1.5", "max_rounds" => "5", "foundation_only" => "false"}
      )
      |> render_submit()

      assert Server.state(pid).enabled?
      refute Server.state(pid).foundation_only?
    end
  end

  # R-F12 / FAB-704.8: "then continue with" — the long run's caps, and the verdict on the panel.
  describe "foundation and then continue" do
    defp then_field(id, name),
      do: "#autopilot-form-#{id} input[name='autopilot[#{name}]']"

    test "the two fields only show with Foundation only; one alone is a readable error", %{
      conn: conn
    } do
      project = project_fixture()
      ready_task_fixture(project)
      {:ok, view, _html} = mount_host(conn, project)
      pid = GenServer.whereis(Server.name(project.id))
      allow_database(pid)
      id = project.id

      refute has_element?(view, then_field(id, "then_spend_cap"))
      refute has_element?(view, then_field(id, "then_max_rounds"))

      view
      |> form("#autopilot-form-#{id}", autopilot: %{"foundation_only" => "true"})
      |> render_change()

      assert has_element?(view, then_field(id, "then_spend_cap"))
      assert has_element?(view, then_field(id, "then_max_rounds"))

      view
      |> form("#autopilot-form-#{id}",
        autopilot: %{
          "spend_cap" => "1.5",
          "max_rounds" => "5",
          "foundation_only" => "true",
          "then_spend_cap" => "50"
        }
      )
      |> render_submit()

      refute Server.state(pid).enabled?

      assert view |> element("#autopilot-error-#{id}") |> render() =~
               "enter both the spend cap and the maximum rounds"

      view
      |> form("#autopilot-form-#{id}",
        autopilot: %{
          "spend_cap" => "1.5",
          "max_rounds" => "5",
          "foundation_only" => "true",
          "then_spend_cap" => "50",
          "then_max_rounds" => "20"
        }
      )
      |> render_submit()

      assert Server.state(pid).then == %{spend_cap: 50.0, max_rounds: 20}

      assert view |> element("#autopilot-foundation-#{id}") |> render() =~
               "then continues with US$ 50.00 / 20 rounds"
    end

    test "the verdict shows: passed and continuing, or the reason it failed", %{conn: conn} do
      project = project_fixture()
      {:ok, view, _html} = mount_host(conn, project)
      pid = GenServer.whereis(Server.name(project.id))
      allow_database(pid)
      id = project.id

      :sys.replace_state(pid, fn state ->
        %{
          state
          | enabled?: true,
            spend_cap: 50.0,
            max_rounds: 20,
            foundation_run: %{
              only?: false,
              then: %{spend_cap: 50.0, max_rounds: 20},
              walls: %{},
              verdict: %{passed?: true, detail: nil, spent: 1.25, rounds: 3}
            }
        }
      end)

      Phoenix.LiveView.send_update(view.pid, Autopilot, id: "autopilot", project_id: id)
      line = view |> element("#autopilot-foundation-#{id}") |> render()
      assert line =~ "foundation passed, continuing with US$ 50.00 / 20 rounds"
      assert line =~ "foundation: US$ 1.25 in 3 rounds"

      :sys.replace_state(pid, fn state ->
        %{
          state
          | enabled?: false,
            stop_reason: :foundation_failed,
            stop_detail: "T-001 blocked",
            foundation_run: %{
              state.foundation_run
              | verdict: %{passed?: false, detail: "T-001 blocked", spent: 0.5, rounds: 1}
            }
        }
      end)

      Phoenix.LiveView.send_update(view.pid, Autopilot, id: "autopilot", project_id: id)

      assert view |> element("#autopilot-foundation-#{id}") |> render() =~
               "foundation failed: T-001 blocked"

      assert view |> element("#autopilot-status-#{id}") |> render() =~ "T-001 blocked"
    end
  end

  describe "the elastic limit on the panel (FAB-503.7)" do
    test "the reason and the direction show; the toggle and Restore capacity work", %{conn: conn} do
      project = project_fixture()
      {:ok, view, _html} = mount_host(conn, project)

      pid = GenServer.whereis(Server.name(project.id))
      allow_database(pid)
      id = project.id

      refute has_element?(view, "#autopilot-capacity-text-#{id}"), "no limit, no line"
      refute has_element?(view, "#autopilot-restore-#{id}")

      :sys.replace_state(pid, fn state ->
        %{state | elastic: %{state.elastic | limit: 1, why: {:memory, 900}}}
      end)

      Phoenix.LiveView.send_update(view.pid, Autopilot, id: "autopilot", project_id: id)

      assert view |> element("#autopilot-capacity-text-#{id}") |> render() =~
               "capacity 1 of 3: free memory 900 MB"

      :sys.replace_state(pid, fn state ->
        %{state | elastic: %{state.elastic | why: {:growing, :memory}}}
      end)

      Phoenix.LiveView.send_update(view.pid, Autopilot, id: "autopilot", project_id: id)
      assert render(view) =~ "growing: 1 of 3, memory has room"

      assert has_element?(view, "#autopilot-grow-back-#{id}[checked]")
      view |> element("#autopilot-grow-back-#{id}") |> render_click()
      refute Server.state(pid).capacity.grow_back?
      refute has_element?(view, "#autopilot-grow-back-#{id}[checked]")

      view |> element("#autopilot-restore-#{id}") |> render_click()
      assert Server.state(pid).capacity.limit == nil
      refute has_element?(view, "#autopilot-capacity-text-#{id}")
      refute has_element?(view, "#autopilot-restore-#{id}")
    end
  end
end
