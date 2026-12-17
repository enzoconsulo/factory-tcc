defmodule FactoryWeb.PanelGateTest do
  @moduledoc """
  The factory's own interface gate (the rendered-page half and the colour rule) over the factory's
  own panel, served by a real HTTP server with every region full, measured on the CONNECTED page,
  against the contract the factory's conception generated for it (`docs/design/panel`, FAB-702.4).

  Like `Factory.InterfaceGate.PageTest`, it needs Edge or Chrome: without one the check is
  `unavailable`, and that is what is asserted.
  """

  use FactoryWeb.ConnCase, async: false

  @moduletag :panel_gate
  # A real browser opens each page at two widths: slower than a unit test.
  @moduletag timeout: 240_000

  alias Factory.Agents.Supervisor, as: AgentSupervisor
  alias Factory.Autopilot
  alias Factory.Autopilot.Server
  alias Factory.Conception
  alias Factory.Conception.Capture
  alias Factory.InterfaceGate
  alias Factory.InterfaceGate.Contract
  alias Factory.Projects.Project
  alias Factory.Projects.Specialist
  alias Factory.Queue.Worker
  alias Factory.Repo
  alias Factory.Tasks.Cycle
  alias Factory.Tasks.Dispatch
  alias Factory.Tasks.Task, as: TaskSchema
  alias Factory.Tasks.Usage
  alias Factory.Team.Lesson

  @design "docs/design/panel"
  @png Base.decode64!(
         "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mP8z8BQDwAEhQGAhKmMIQAAAABJRU5ErkJggg=="
       )

  # The page measured must carry the CSS and JS of THIS source tree: they are built here (and the
  # binaries installed if missing), so a clean clone or the CI measures the same page as a dev box.
  setup_all do
    Mix.Task.run("assets.setup")
    Mix.Task.run("tailwind", ["factory"])
    Mix.Task.run("esbuild", ["factory"])
    :ok
  end

  setup do
    {:ok, server} =
      start_supervised(
        {Bandit,
         plug: FactoryWeb.Endpoint, scheme: :http, ip: {127, 0, 0, 1}, port: 0, startup_log: false}
      )

    {:ok, {_ip, port}} = ThousandIsland.listener_info(server)

    # "localhost" is the host of the endpoint's `check_origin`: the socket of the page refuses others.
    base = "http://localhost:#{port}"

    test_pid = self()
    handler = {:panel_gate, make_ref()}

    :telemetry.attach(
      handler,
      [:phoenix, :live_view, :mount, :stop],
      fn _event, _measurements, %{socket: socket}, _config ->
        if Phoenix.LiveView.connected?(socket), do: send(test_pid, {:connected, socket.view})
      end,
      nil
    )

    on_exit(fn -> :telemetry.detach(handler) end)

    %{base: base, board: fill_board!(), awaiting: awaiting_project!()}
  end

  defp insert!(module, attrs), do: Repo.insert!(module.changeset(struct(module), attrs))

  defp project!(attrs) do
    number = System.unique_integer([:positive])
    insert!(Project, Map.merge(%{name: "Project #{number}", path: "projects/p#{number}"}, attrs))
  end

  # One project with a task in each of the 7 columns (the blocked one with its motive), 3
  # specialists, 2 lessons (one long), an autopilot with caps, costs and a task in flight.
  defp fill_board! do
    project = project!(%{name: "Gate board"})

    specialists =
      for {identifier, origin} <- [
            {"elixir-builder", :catalog},
            {"sql-builder", :catalog},
            {"ui-builder", :synthesized}
          ] do
        insert!(Specialist, %{
          project_id: project.id,
          identifier: identifier,
          name: String.upcase(identifier),
          prompt: "do the work",
          origin: origin
        })
      end

    tasks =
      for {status, n} <- Enum.with_index(TaskSchema.states() ++ [:blocked], 1) do
        insert!(TaskSchema, %{
          project_id: project.id,
          code: "T-#{String.pad_leading("#{n}", 3, "0")}",
          title: "Task in #{status} with a title long enough to wrap in a narrow column",
          status: status,
          attempts: rem(n, 3),
          specialist_id: Enum.at(specialists, rem(n, 3)).id
        })
      end

    # Costs a run really shows: cents to a few tens of dollars, by position and not by database id.
    for {task, n} <- Enum.with_index(tasks, 1), do: spend!(task, 0.37 + 1.83 * n, n)

    # Two agents in flight, as the queue records them.
    for {task, role} <- [{Enum.at(tasks, 2), :builder}, {Enum.at(tasks, 3), :verifier}] do
      task.id
      |> Worker.new_job(role)
      |> Ecto.Changeset.change(
        state: "executing",
        attempted_at: DateTime.add(DateTime.utc_now(), -90, :second)
      )
      |> Repo.insert!()
    end

    blocked = List.last(tasks)

    insert!(Cycle, %{
      task_id: blocked.id,
      number: 3,
      role: "ladder",
      outcome: "blocked",
      report: "environment: npm install times out (EBUSY)"
    })

    for text <- [
          "does not handle nil",
          String.duplicate("A lesson that is a long paragraph, as the real ones are. ", 12)
        ] do
      insert!(Lesson, %{
        project_id: project.id,
        task_id: hd(tasks).id,
        identifier: "elixir-builder",
        text: text
      })
    end

    pid = Autopilot.ensure_started(project.id)
    _ = Server.enable(pid, 5.0, 3)

    {:ok, agent} =
      AgentSupervisor.start_agent(hd(tasks).id, :builder, fn -> Process.sleep(:infinity) end)

    on_exit(fn -> Process.exit(agent, :kill) end)

    project
  end

  # A build and its test, some minutes ago; the test of every third task failed.
  defp spend!(task, cost, n) do
    start = DateTime.add(DateTime.utc_now(), -n * 150, :second)

    for {role, from, to, outcome, cost} <- [
          {"builder", 0, 80, "end_turn", cost},
          {"verifier", 85, 130, if(rem(n, 3) == 0, do: "criterion_failed", else: "approved"), 0},
          {"reviewer", 132, 140, if(rem(n, 2) == 0, do: "defects", else: "approved"), 0}
        ] do
      cycle =
        insert!(Cycle, %{task_id: task.id, number: 1, role: role, outcome: outcome})

      dispatch =
        insert!(Dispatch, %{
          cycle_id: cycle.id,
          provider: "claude_cli",
          model: "sonnet",
          outcome: outcome,
          started_at: DateTime.add(start, from, :second),
          finished_at: DateTime.add(start, to, :second)
        })

      insert!(Usage, %{dispatch_id: dispatch.id, turn: 1, cost_usd: cost})
    end
  end

  # A second project awaiting approval, with the gallery of six tiles.
  defp awaiting_project! do
    root = Path.join(System.tmp_dir!(), "panel-gate-#{System.unique_integer([:positive])}")
    on_exit(fn -> File.rm_rf(root) end)
    project = project!(%{path: root, conception_state: "awaiting_approval", name: "Gate gallery"})

    dir = Conception.directory(project)
    File.mkdir_p!(Path.join(dir, "style-tiles"))
    File.write!(Path.join(dir, "SUMMARY.md"), "## Problem\nhabits slip away\n")
    File.write!(Path.join(dir, "request.md"), "a habit tracker")
    File.write!(Path.join(dir, "CONCEPCAO.md"), "## MVP\nsmall\n")

    records =
      for n <- 1..6,
          do: %{"number" => n, "kind" => "authored", "preset" => nil, "name" => "Authored #{n}"}

    File.write!(Path.join(dir, "style-tiles/tiles.json"), Jason.encode!(records))

    for n <- 1..6 do
      File.write!(Path.join(dir, "style-tiles/tile-#{n}.html"), "<html>#{n}</html>")
      File.write!(Path.join(dir, "style-tiles/tile-#{n}.png"), @png)
    end

    project
  end

  # Gate over the live URL, then proof that the page was the connected one (a LiveView of the
  # expected module mounted with a socket) and not the dead render.
  defp assert_page_clean(url, view) do
    flush_connected()

    assert {:ok, %{findings: findings, unavailable: unavailable}} =
             InterfaceGate.check(url,
               root: @design,
               pages: [url],
               detector: false,
               fonts: Contract.fonts(@design)
             )

    if Capture.browser() do
      assert unavailable == []

      assert_received {:connected, ^view},
                      "#{url}: the LiveView never connected, so the measure would be of the dead page"

      blocking = Enum.filter(findings, & &1.blocking)

      assert blocking == [],
             "#{url}:\n" <>
               Enum.map_join(blocking, "\n", &"  #{&1.rule}: #{&1.detail}")
    else
      assert [reason] = unavailable
      assert reason =~ "browser"
    end
  end

  defp flush_connected do
    receive do
      {:connected, _} -> flush_connected()
    after
      0 -> :ok
    end
  end

  test "the project list", %{base: base} do
    assert_page_clean("#{base}/board", FactoryWeb.BoardLive)
  end

  for view <- ~w(run flow board team) do
    test "the #{view} view of a project", %{base: base, board: project} do
      assert_page_clean(
        "#{base}/board?project_id=#{project.id}&view=#{unquote(view)}",
        FactoryWeb.BoardLive
      )
    end
  end

  # At rest: no agent works, so the page shows the last activity and Replay.
  test "the run view at rest", %{base: base, board: project} do
    Repo.delete_all(Oban.Job)

    assert_page_clean("#{base}/board?project_id=#{project.id}", FactoryWeb.BoardLive)
  end

  test "the board with the conception gallery", %{base: base, awaiting: project} do
    assert_page_clean("#{base}/board?project_id=#{project.id}", FactoryWeb.BoardLive)
  end

  # shortcut: the console stream (verdicts, costs, quota wall) is fed by events that arrive after
  # the browser connects; here it holds the in-flight agent and the cost table, upgrade by
  # emitting `Events` from a task started once the LiveView connected.
  test "the console", %{base: base} do
    assert_page_clean("#{base}/console", FactoryWeb.ConsoleLive)
  end

  test "the new project form", %{base: base} do
    assert_page_clean("#{base}/projects/new", FactoryWeb.NewProjectLive)
  end

  test "no colour literal outside the visual foundation in the panel sources" do
    files = Path.wildcard("lib/factory_web/**/*.{ex,heex}")
    assert files != []

    assert Contract.findings(".", files) == []
  end
end
