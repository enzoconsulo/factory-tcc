defmodule FactoryWeb.Components.QueuesTest do
  @moduledoc """
  Pausing the queues leaves them paused (`paused: true`) and resuming returns `false`. The
  component only calls `Oban.pause_all_queues/1` and `Oban.resume_all_queues/1`.

  The test config starts Oban with `testing: :manual`, where no queue runs. So this test
  starts its OWN named instance with real queues (`testing: :disabled`) and passes the name
  to the component, without loosening the global config.
  """

  use FactoryWeb.ConnCase, async: false

  import Phoenix.LiveViewTest

  alias Factory.Repo

  defmodule HostLive do
    @moduledoc false
    use FactoryWeb, :live_view

    @impl true
    def mount(_params, %{"oban" => oban}, socket) do
      {:ok, assign(socket, oban: oban)}
    end

    @impl true
    def render(assigns) do
      ~H"""
      <.live_component module={FactoryWeb.Components.Queues} id="queues" oban={@oban} />
      """
    end
  end

  defp start_oban do
    name = :"oban_queues_test_#{System.unique_integer([:positive])}"

    {:ok, _pid} =
      start_supervised(
        {Oban,
         name: name,
         repo: Repo,
         testing: :disabled,
         notifier: Oban.Notifiers.PG,
         peer: Oban.Peers.Global,
         plugins: [],
         queues: [general: 1]},
        restart: :temporary
      )

    name
  end

  defp mount_host(conn, name) do
    live_isolated(conn, HostLive, session: %{"oban" => name})
  end

  test "pausing leaves the queue paused, and resuming returns false", %{conn: conn} do
    name = start_oban()
    {:ok, view, _html} = mount_host(conn, name)

    assert has_element?(view, "#queues-status", "Active")
    assert %{paused: false} = Oban.check_queue(name, queue: :general)

    view |> element("#queues-pause") |> render_click()

    assert has_element?(view, "#queues-status", "Paused")
    assert %{paused: true} = Oban.check_queue(name, queue: :general)

    view |> element("#queues-resume") |> render_click()

    assert has_element?(view, "#queues-status", "Active")
    assert %{paused: false} = Oban.check_queue(name, queue: :general)
  end

  test "the badge reflects each click at once, 100 times in a row", %{conn: conn} do
    name = start_oban()
    {:ok, view, _html} = mount_host(conn, name)

    for _ <- 1..100 do
      view |> element("#queues-pause") |> render_click()
      assert has_element?(view, "#queues-status", "Paused")
      view |> element("#queues-resume") |> render_click()
      assert has_element?(view, "#queues-status", "Active")
    end
  end
end
