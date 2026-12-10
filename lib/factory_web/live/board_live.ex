defmodule FactoryWeb.BoardLive do
  @moduledoc """
  The factory's main screen: the project list and, inside a project, its page, live.

  ## The project page (FAB-702.9)

  The title is the situation in words; under it, four views of the same project
  (`?project_id=N&view=run|flow|board|team`, `run` by default): `Components.Run` (the timeline of
  the agents, the tasks, the spend, the latest events), `Components.Flow` (where every attempt
  went), the seven columns, and the team with its lessons. Changing view is a patch: the state
  is loaded once and the same events refresh all of them.

  "Live" means no polling: `mount/3` subscribes to `Factory.Events` and `handle_info/2`
  reacts to the events of THIS project only (FAB-702.3). The screen reads the same database
  the engine writes.

  ## Cheap reloads (FAB-702.3)

    * **Scope** - a transition carrying another `project_id` is ignored; events that carry only
      a `task_id` (turn, stop, an operator stop) count when the task is on the loaded board.
    * **Debounce** - events do not reload on arrival: they arm ONE timer (`@debounce_ms`) and
      mark what is stale. A burst of 50 events costs one reload.
    * **Turns** - a `:turn` event only adds its `cost_usd` to the card (no query); the next full
      reload replaces the figure with the database's.
    * **Stop** - a `:stop` event does a full reload, and the autopilot and the Stop button of
      that task are told to refresh (`send_update/3`), since neither listens to the bus.

  Without `?project_id=` it shows a card per project to choose from; with an unknown or
  malformed `project_id` it shows a readable error instead of crashing.

  ## The operation bar

  At the right of the title: `Components.Queues` (pause/resume the Oban queues) and, folded in a
  native `<details>`, `Components.Autopilot` (enable/disable with the two caps, what has been
  consumed, the stop reason). Neither adds a mechanism: each only calls the module that already
  decides (`Factory.Autopilot.Server`, `Oban`).

  ## Pending lessons (FAB-707.8)

  In the Team view, beside the performance table: the proposals of
  `Factory.Team.Lessons.pending/1`, each with "Promote" (calls `Lessons.promote/1`, without
  waiting for a second task to repeat the finding) and "Reject" (`Lessons.reject/1`, never
  creates a version). The screen decides nothing - it only calls.

  ## Blocked tasks (FAB-405.5)

  The card of a `blocked` task shows the motive of its last block and mounts
  `Components.Blocked`: "Reopen" (`Factory.Tasks.Reopen.clone/1`) and "Replan with a note"
  (`Factory.Tasks.Reopen.replan/3`). The component sends `:board_changed` after acting.
  """

  use FactoryWeb, :live_view

  import Ecto.Query, only: [from: 2]

  alias Factory.Autopilot.Server
  alias Factory.Events
  alias Factory.Projects.Project
  alias Factory.Repo
  alias Factory.Tasks.History
  alias Factory.Tasks.Reopen
  alias Factory.Tasks.Task
  alias Factory.Team.Lessons
  alias Factory.Team.Performance
  alias FactoryWeb.Components
  alias FactoryWeb.ConsoleLog
  alias Phoenix.LiveView.AsyncResult

  @columns Task.states() ++ [:blocked]
  @views ~w(run flow board team)

  # The cards a column of tasks nobody works on shows before "Show all".
  @shown 12
  @long [:backlog, :ready, :done]

  # Window that coalesces a burst of events into one reload.
  @debounce_ms 250

  @labels %{
    backlog: "Backlog",
    ready: "Ready",
    in_progress: "In progress",
    in_testing: "In testing",
    in_review: "In review",
    done: "Done",
    blocked: "Blocked"
  }

  # States where the task may have an agent in flight or partial work to resume: the ones
  # `Components.Controls` knows how to operate.
  @states_with_controls [:in_progress, :in_testing, :in_review]

  @doc "The board columns, in pipeline order, with `blocked` last."
  @spec columns() :: [atom()]
  def columns, do: @columns

  @impl true
  def mount(_params, _session, socket) do
    _ = if connected?(socket), do: Events.subscribe()

    {:ok,
     assign(socket,
       page: :select,
       project: nil,
       projects: [],
       events: [],
       pilot: nil,
       view: "run",
       unfolded: [],
       board: AsyncResult.loading(),
       run: AsyncResult.loading(),
       team: AsyncResult.loading(),
       lessons: AsyncResult.loading(),
       reload_timer: nil,
       pending: no_pending()
     )}
  end

  # `project_id` comes raw from the URL. A non-numeric id would make `Repo.get/2` raise
  # `Ecto.Query.CastError`, so it is parsed first and a parse failure is treated as not found.
  @impl true
  def handle_params(%{"project_id" => project_id} = params, _uri, socket) do
    case Integer.parse(project_id) do
      {id, ""} ->
        case Repo.get(Project, id) do
          nil -> {:noreply, assign(socket, page: :not_found, project: nil)}
          project -> {:noreply, open_view(socket, project, params["view"])}
        end

      _ ->
        {:noreply, assign(socket, page: :not_found, project: nil)}
    end
  end

  def handle_params(_params, _uri, socket) do
    {:noreply,
     assign(socket,
       page: :select,
       project: nil,
       projects: project_summaries(),
       events: ConsoleLog.recent(6)
     )}
  end

  defp open_view(socket, project, view) do
    same? = match?(%{id: id} when id == project.id, socket.assigns.project)
    loaded? = same? and socket.assigns.board.ok?

    socket =
      assign(socket,
        page: :project,
        project: project,
        view: if(view in @views, do: view, else: "run"),
        pilot: autopilot_state(project.id)
      )

    # Only the view changed: the tape of a Run view that opens now needs a whole history.
    if loaded?, do: socket |> reload() |> seed_run(), else: load_board(socket)
  end

  @impl true
  def handle_info({:factory, [:factory, :task, :transition], _measurements, metadata}, socket) do
    if relevant_transition?(socket, metadata) do
      {:noreply, mark_stale(socket, :full)}
    else
      {:noreply, socket}
    end
  end

  # A dispatch in flight is on the screen of its project, with its clock.
  def handle_info({:factory, [:factory, :dispatch, :start], _measurements, metadata}, socket) do
    if socket.assigns.page == :project and known_task?(socket, Map.get(metadata, :task_id)),
      do: {:noreply, mark_stale(socket, :full)},
      else: {:noreply, socket}
  end

  def handle_info({:factory, [:factory, :dispatch, :stop], _measurements, metadata}, socket) do
    if known_task?(socket, Map.get(metadata, :task_id)) do
      {:noreply, mark_stale(socket, :full, Map.get(metadata, :task_id))}
    else
      {:noreply, socket}
    end
  end

  def handle_info({:factory, [:factory, :dispatch, :turn], measurements, metadata}, socket) do
    task_id = Map.get(metadata, :task_id)

    if known_task?(socket, task_id) do
      {:noreply, mark_stale(socket, {:cost, task_id, Map.get(measurements, :cost_usd)}, task_id)}
    else
      {:noreply, socket}
    end
  end

  def handle_info(:reload, socket) do
    %{pending: pending} = socket.assigns

    {:noreply,
     socket
     |> assign(reload_timer: nil, pending: no_pending())
     |> apply_pending(pending)
     |> refresh_components(pending.tasks)}
  end

  def handle_info({:factory, _name, _measurements, _metadata}, socket), do: {:noreply, socket}

  # A component acted (a blocked task, the autopilot switch): the board reloads at once.
  def handle_info(:board_changed, socket), do: {:noreply, reload(socket)}

  def handle_info({:conception_approved, project}, socket) do
    {:noreply,
     socket
     |> assign(project: project)
     |> put_flash(:info, "Conception approved: the plan may start.")}
  end

  # The two buttons decide nothing: they only call `Factory.Team.Lessons`. The `reload/1`
  # afterwards covers both the Team table (promoting inserts a new version) and the pending
  # list (the lesson leaves it in both cases).
  @impl true
  def handle_event("promote_lesson", %{"id" => id}, socket) do
    _ = Lessons.promote(String.to_integer(id))
    {:noreply, reload(socket)}
  end

  def handle_event("show_all", %{"state" => state}, socket),
    do: {:noreply, update(socket, :unfolded, &[state | &1])}

  def handle_event("reject_lesson", %{"id" => id}, socket) do
    _ = Lessons.reject(String.to_integer(id))
    {:noreply, reload(socket)}
  end

  defp no_pending, do: %{full?: false, costs: %{}, tasks: MapSet.new()}

  # The select page has no `project`: any event may move a count or a cost there.
  defp relevant_transition?(%{assigns: %{page: :select}}, _metadata), do: true

  defp relevant_transition?(%{assigns: %{page: :project, project: project}} = socket, metadata) do
    case Map.get(metadata, :project_id) do
      nil -> known_task?(socket, Map.get(metadata, :task_id))
      project_id -> project_id == project.id
    end
  end

  defp relevant_transition?(_socket, _metadata), do: false

  defp known_task?(%{assigns: %{page: :select}}, _task_id), do: true

  defp known_task?(%{assigns: %{page: :project, board: %{ok?: true, result: columns}}}, task_id) do
    Enum.any?(columns, fn {_state, cards} -> Enum.any?(cards, &(&1.id == task_id)) end)
  end

  defp known_task?(_socket, _task_id), do: false

  # Records what is stale and arms the single timer (when none is running).
  defp mark_stale(socket, kind, task_id \\ nil) do
    pending = socket.assigns.pending
    tasks = if task_id, do: MapSet.put(pending.tasks, task_id), else: pending.tasks

    pending =
      case kind do
        :full -> %{pending | full?: true, tasks: tasks}
        {:cost, id, cost} -> %{pending | costs: add_cost(pending.costs, id, cost), tasks: tasks}
      end

    socket = assign(socket, pending: pending)

    if socket.assigns.reload_timer do
      socket
    else
      assign(socket, reload_timer: Process.send_after(self(), :reload, @debounce_ms))
    end
  end

  defp add_cost(costs, id, cost),
    do: Map.update(costs, id, to_decimal(cost), &Decimal.add(&1, to_decimal(cost)))

  defp to_decimal(nil), do: Decimal.new(0)
  defp to_decimal(%Decimal{} = value), do: value
  defp to_decimal(value) when is_integer(value), do: Decimal.new(value)
  defp to_decimal(value) when is_float(value), do: Decimal.from_float(value)

  # A full reload supersedes any increment: the database already has the spend.
  defp apply_pending(socket, %{full?: true}), do: reload(socket)

  defp apply_pending(%{assigns: %{board: %{ok?: true} = board}} = socket, %{costs: costs})
       when costs != %{} do
    columns =
      Enum.map(board.result, fn {state, cards} ->
        {state,
         Enum.map(cards, fn card ->
           case Map.fetch(costs, card.id) do
             {:ok, extra} -> %{card | cost_usd: Decimal.add(card.cost_usd, extra)}
             :error -> card
           end
         end)}
      end)

    assign(socket, :board, AsyncResult.ok(board, columns))
  end

  defp apply_pending(socket, _pending), do: socket

  # Neither the autopilot nor the Stop button listens to the bus: after a turn or a stop they
  # are told to read their state again, inside the same debounce window.
  defp refresh_components(
         %{assigns: %{page: :project, board: %{ok?: true} = board}} = socket,
         tasks
       ) do
    if MapSet.size(tasks) > 0 do
      project_id = socket.assigns.project.id

      Phoenix.LiveView.send_update(Components.Autopilot,
        id: "autopilot-#{project_id}",
        project_id: project_id
      )

      controlled =
        for {_state, cards} <- board.result,
            card <- cards,
            card.controls?,
            card.id in tasks,
            do: card.id

      Enum.each(controlled, fn id ->
        Phoenix.LiveView.send_update(Components.Controls, id: "controls-#{id}", task_id: id)
      end)
    end

    socket
  end

  defp refresh_components(socket, _tasks), do: socket

  # Used by the user's own clicks (promote/reject) and by the debounced timer.
  defp reload(%{assigns: %{page: :select}} = socket) do
    assign(socket, projects: project_summaries(), events: ConsoleLog.recent(6))
  end

  defp reload(
         %{
           assigns: %{
             page: :project,
             project: project,
             board: board,
             team: team,
             lessons: lessons
           }
         } = socket
       ) do
    socket
    |> assign(:pilot, autopilot_state(project.id))
    |> assign(:board, AsyncResult.ok(board, build_board(project.id)))
    |> assign(:team, AsyncResult.ok(team, build_team(project.id)))
    |> assign(:lessons, AsyncResult.ok(lessons, Lessons.pending(project.id)))
    |> reload_run()
  end

  defp reload(socket), do: socket

  # The tape on screen already holds the history it was seeded with: only what is new goes to it.
  defp reload_run(%{assigns: %{run: run, project: project}} = socket) do
    new = build_run(project.id)
    old = run.result || new

    socket
    |> assign(:run, AsyncResult.ok(run, %{new | seed: old.seed}))
    |> push_event("run", Components.Run.payload(new, Components.Run.last_id(old)))
  end

  defp seed_run(%{assigns: %{run: run}} = socket),
    do: assign(socket, :run, AsyncResult.ok(run, seeded(run.result)))

  defp seeded(run), do: %{run | seed: Jason.encode!(Components.Run.payload(run))}

  defp build_run(project_id) do
    %{
      recent: History.recent(project_id),
      live: History.in_flight(project_id),
      attempts: History.attempts(project_id),
      seed: nil
    }
  end

  # The initial load is async so the page has a real "loading" state on first paint.
  defp load_board(%{assigns: %{project: project}} = socket) do
    assign_async(socket, [:board, :run, :team, :lessons], fn ->
      {:ok,
       %{
         board: build_board(project.id),
         run: project.id |> build_run() |> seeded(),
         team: build_team(project.id),
         lessons: Lessons.pending(project.id)
       }}
    end)
  end

  defp build_board(project_id) do
    costs = costs_per_task(project_id)

    tasks = project_tasks(project_id)
    details = tasks |> Enum.filter(&(&1.status == :blocked)) |> Enum.map(& &1.id)
    details = Reopen.blocked_details(details)

    by_state =
      tasks
      |> Enum.map(&card(&1, costs, details))
      |> Enum.group_by(& &1.status)

    # `:cancelled` is no column, but its spend is real: it rides along so `total_cost/1` counts it
    # and live `:turn` costs find the card.
    Enum.map(@columns ++ [:cancelled], fn state -> {state, Map.get(by_state, state, [])} end)
  end

  # A version's difference is always against the previous version of the SAME identifier -
  # never against the row above it in the table, which may be another role.
  # `Performance.by_version/1` returns rows ordered by identifier and then version, so "the
  # last row seen for this identifier" is enough to find the previous one in a single pass.
  defp build_team(project_id) do
    {rows, _last_per_identifier} =
      project_id
      |> Performance.by_version()
      |> Enum.map_reduce(%{}, fn row, last ->
        previous = Map.get(last, row.identifier)
        delta = previous && points_delta(row, previous)

        {Map.put(row, :delta_points, delta), Map.put(last, row.identifier, row)}
      end)

    rows
  end

  defp points_delta(row, previous) do
    Float.round(row.first_attempt_percent - previous.first_attempt_percent, 1)
  end

  defp format_delta(nil), do: "-"

  defp format_delta(value) do
    sign = if value > 0, do: "+", else: ""
    sign <> format_decimal(value)
  end

  defp format_decimal(nil), do: "-"
  defp format_decimal(value), do: :erlang.float_to_binary(value, decimals: 1)

  defp project_tasks(project_id) do
    Repo.all(
      from(t in Task,
        where: t.project_id == ^project_id,
        order_by: [asc: t.code],
        preload: :specialist
      )
    )
  end

  # Cost lives on each turn (`Factory.Tasks.Usage`), so the per-task total sums over
  # cycles -> dispatches -> usages; `coalesce` covers tasks with no turn yet.
  defp costs_per_task(project_id) do
    Repo.all(
      from(t in Task,
        where: t.project_id == ^project_id,
        left_join: c in assoc(t, :cycles),
        left_join: d in assoc(c, :dispatches),
        left_join: u in assoc(d, :usages),
        group_by: t.id,
        select: {t.id, coalesce(sum(u.cost_usd), 0)}
      )
    )
    |> Map.new()
  end

  defp card(task, costs, details) do
    blocked = Map.get(details, task.id, %{motive: nil, human: nil})

    %{
      id: task.id,
      code: task.code,
      title: task.title,
      status: task.status,
      attempts: task.attempts,
      specialist: task.specialist && task.specialist.name,
      cost_usd: Map.get(costs, task.id, Decimal.new(0)),
      updated_at: task.updated_at,
      controls?: task.status in @states_with_controls,
      motive: blocked.motive,
      human: blocked.human
    }
  end

  defp label(state), do: Map.get(@labels, state, to_string(state))

  defp total_cost(columns) do
    Enum.reduce(columns, Decimal.new(0), fn {_state, tasks}, acc ->
      Enum.reduce(tasks, acc, &Decimal.add(&2, &1.cost_usd))
    end)
  end

  # One helper for every place that shows cost: two decimals, never a raw `Decimal`.
  defp format_usd(value) do
    [whole, cents] = value |> Decimal.round(2) |> Decimal.to_string(:normal) |> String.split(".")
    thousands = Regex.replace(~r/(?<=\d)(?=(\d{3})+$)/, whole, ",")
    thousands <> "." <> cents
  end

  # ----- project list (page `:select`) -----

  defp project_summaries do
    counts = counts_per_project()
    costs = costs_per_project()

    Repo.all(from(p in Project, order_by: [asc: p.name]))
    |> Enum.map(fn project ->
      %{
        id: project.id,
        name: project.name,
        domain: project.domain,
        conception_state: project.conception_state,
        autopilot: autopilot_state(project.id),
        counts: Map.get(counts, project.id, %{}),
        cost_usd: Map.get(costs, project.id, Decimal.new(0))
      }
    end)
  end

  # Only the autopilot that already runs: listing must not start one process per project.
  defp autopilot_state(project_id) do
    case GenServer.whereis(Server.name(project_id)) do
      nil -> nil
      pid -> Server.state(pid)
    end
  catch
    :exit, _ -> nil
  end

  # {tone, icon, words}: the run state of a project row, a signal colour always with an icon and a word.
  defp run_state(%{conception_state: "awaiting_approval"}),
    do: {"tone-warn", "hero-exclamation-triangle", "Awaiting approval"}

  defp run_state(%{autopilot: %{enabled?: true, sleeping_until: %DateTime{} = time}}),
    do:
      {"tone-warn", "hero-clock",
       "Quota pause, #{Calendar.strftime(ConsoleLog.local(time), "%H:%M")}"}

  defp run_state(%{autopilot: %{enabled?: true}}), do: {"tone-ok", "hero-play-circle", "Running"}

  defp run_state(%{counts: counts}) do
    others = counts |> Map.drop([:done, :cancelled]) |> Map.values() |> Enum.sum()

    cond do
      Map.get(counts, :blocked, 0) > 0 -> {"tone-bad", "hero-no-symbol", "Blocked"}
      others == 0 and Map.get(counts, :done, 0) > 0 -> {"tone-dim", "hero-check-circle", "Done"}
      true -> {"tone-dim", "hero-minus-circle", "Idle"}
    end
  end

  # On the project page an agent at work is running, whoever started it.
  defp run_state(_state, [_ | _]), do: {"tone-ok", "hero-play-circle", "Running"}
  defp run_state(state, []), do: run_state(state)

  # The same `run_state/1` as the list, fed from the board's own columns.
  defp board_state(project, pilot, columns),
    do: %{
      conception_state: project.conception_state,
      autopilot: pilot,
      counts: Map.new(columns, fn {state, tasks} -> {state, length(tasks)} end)
    }

  # The title of a project page: what is going on, in words.
  defp situation(%{conception_state: "awaiting_approval"}, _pilot, _columns, _live),
    do: "Choose a direction"

  defp situation(_project, _pilot, _columns, [_one]), do: "One agent working"

  defp situation(_project, _pilot, _columns, [_ | _] = live),
    do: "#{number_word(length(live))} agents working"

  defp situation(
         _project,
         %{enabled?: true, sleeping_until: %DateTime{} = time},
         _columns,
         _live
       ),
       do: "Waiting until #{Calendar.strftime(ConsoleLog.local(time), "%H:%M")}"

  defp situation(_project, _pilot, columns, _live) do
    %{done: done, total: total, blocked: blocked} = tally(columns)

    cond do
      blocked == 1 -> "Blocked: 1 task needs you"
      blocked > 1 -> "Blocked: #{blocked} tasks need you"
      total == 0 -> "No tasks yet"
      done == total -> "Finished"
      true -> "Between tasks"
    end
  end

  defp number_word(n),
    do: Enum.at(~w(No One Two Three Four Five Six Seven Eight Nine Ten), n) || to_string(n)

  # Cancelled tasks were replaced by others: they are no part of the count.
  defp tally(columns) do
    counts = Map.new(columns, fn {state, tasks} -> {state, length(tasks)} end)

    %{
      done: Map.get(counts, :done, 0),
      blocked: Map.get(counts, :blocked, 0),
      total: counts |> Map.delete(:cancelled) |> Map.values() |> Enum.sum()
    }
  end

  # An empty column keeps only the room of its name; a long Done takes the room of two.
  defp column_widths(columns) do
    "--columns:" <>
      Enum.map_join(columns, " ", fn
        {_state, []} -> "96px"
        {_state, tasks} when length(tasks) > 8 -> "minmax(0,2fr)"
        _some -> "minmax(0,1fr)"
      end)
  end

  # Done starts by its newest task; a column someone works on is never cut.
  defp shown(state, tasks, unfolded) do
    tasks =
      if state == :done, do: Enum.sort_by(tasks, & &1.updated_at, {:desc, DateTime}), else: tasks

    if folded?(state, tasks, unfolded), do: Enum.take(tasks, @shown), else: tasks
  end

  defp folded?(state, tasks, unfolded),
    do: state in @long and length(tasks) > @shown and to_string(state) not in unfolded

  # Sent back by a gate, or stopped: what coral marks.
  defp back?(%{status: :blocked}), do: true
  defp back?(%{status: :in_progress, attempts: attempts}), do: attempts > 0
  defp back?(_task), do: false

  defp running?(project), do: match?({"tone-ok", _, _}, run_state(project))

  # One section of a project's track: lit only when occupied; in progress is green only while running.
  defp track_class(0, _state, _project), do: "z"
  defp track_class(_n, :blocked, _project), do: "stop"
  defp track_class(_n, :in_progress, project), do: if(running?(project), do: "run")
  defp track_class(_n, _state, _project), do: nil

  defp cap(%{autopilot: %{enabled?: true, spend_cap: cap}}) when is_number(cap), do: cap
  defp cap(_project), do: nil

  defp cap_percent(project, cap),
    do:
      project.cost_usd
      |> Decimal.to_float()
      |> Kernel./(cap)
      |> Kernel.*(100)
      |> min(100)
      |> round()

  # What a person must do: a conception to approve, blocked tasks to read.
  defp needs(projects) do
    Enum.flat_map(projects, fn project ->
      blocked = Map.get(project.counts, :blocked, 0)

      [
        project.conception_state == "awaiting_approval" &&
          %{
            icon: "hero-exclamation-triangle",
            tone: "tone-warn",
            title: "Choose a visual direction",
            action: "Review",
            project: project
          },
        blocked > 0 &&
          %{
            icon: "hero-no-symbol",
            tone: "tone-bad",
            title: "#{blocked} blocked #{if blocked == 1, do: "task", else: "tasks"}",
            action: "Open board",
            project: project
          }
      ]
      |> Enum.filter(& &1)
    end)
  end

  defp headline(0), do: "Nothing needs you"
  defp headline(1), do: "1 thing needs you"
  defp headline(n), do: "#{n} things need you"

  defp total_spent(projects),
    do: projects |> Enum.reduce(Decimal.new(0), &Decimal.add(&2, &1.cost_usd)) |> format_usd()

  # A long lesson is clamped to four lines with a "Show all" link.
  # shortcut: length stands in for measured overflow; measure in the browser if lessons get short lines.
  defp long_lesson?(text), do: String.length(text) > 280

  defp counts_per_project do
    Repo.all(
      from(t in Task,
        group_by: [t.project_id, t.status],
        select: {t.project_id, t.status, count(t.id)}
      )
    )
    |> Enum.group_by(fn {project_id, _status, _n} -> project_id end, fn {_, status, n} ->
      {status, n}
    end)
    |> Map.new(fn {project_id, pairs} -> {project_id, Map.new(pairs)} end)
  end

  defp costs_per_project do
    Repo.all(
      from(t in Task,
        left_join: c in assoc(t, :cycles),
        left_join: d in assoc(c, :dispatches),
        left_join: u in assoc(d, :usages),
        group_by: t.project_id,
        select: {t.project_id, coalesce(sum(u.cost_usd), 0)}
      )
    )
    |> Map.new()
  end

  @impl true
  def render(assigns) do
    ~H"""
    <Layouts.app flash={@flash} project={@page == :project && @project.name}>
      <div>
        <.header :if={@page != :project}>
          {if @page == :select,
            do: headline(length(needs(@projects))),
            else: "No such project"}
          <:subtitle :if={@page == :select}>
            <b>{Enum.count(@projects, &running?/1)}</b>
            running of <b>{length(@projects)}</b>
            projects. Spent so far <b>US$ {total_spent(@projects)}</b>.
          </:subtitle>
        </.header>

        <div :if={@page == :select} id="board-empty">
          <p :if={@projects == []} class="empty">
            There are no projects yet.
          </p>
          <div :if={@projects != []} class="cols" aria-hidden="true">
            <span>Project and run state</span>
            <div class="track">
              <span :for={state <- columns()}>{label(state)}</span>
            </div>
            <span>Cost, US$</span>
          </div>
          <section :if={@projects != []} id="project-list" class="board" aria-label="Projects">
            <article :for={project <- @projects} id={"project-#{project.id}"} class="row">
              <% {tone, icon, words} = run_state(project) %>
              <div>
                <div class="name">
                  <h2>
                    <.link navigate={~p"/board?project_id=#{project.id}"}>{project.name}</.link>
                  </h2>
                  <small>{project.domain}</small>
                </div>
                <p class={["state", tone]}>
                  <span class={[icon, "size-4"]} aria-hidden="true"></span>{words}
                </p>
              </div>
              <div
                class="track"
                role="img"
                aria-label={
                  Enum.map_join(columns(), ", ", &"#{label(&1)} #{Map.get(project.counts, &1, 0)}")
                }
              >
                <span
                  :for={state <- columns()}
                  class={track_class(Map.get(project.counts, state, 0), state, project)}
                  data-l={label(state)}
                >
                  {Map.get(project.counts, state, 0)}
                </span>
              </div>
              <div class="cost">
                <span class="whitespace-nowrap">{format_usd(project.cost_usd)}</span>
                <span :if={cap(project)} class="meter">
                  <i
                    class={cap_percent(project, cap(project)) == 100 && "full"}
                    style={"width:#{cap_percent(project, cap(project))}%"}
                  ></i>
                </span>
                <small>{if cap(project),
                  do: "cap #{format_usd(Decimal.from_float(cap(project) / 1))}",
                  else: "no cap set"}</small>
              </div>
            </article>
          </section>

          <div :if={@projects != []} class="below">
            <section id="needs-you" class="needs">
              <h2>Needs you</h2>
              <p :if={needs(@projects) == []} id="needs-you-empty" class="note">
                Nothing needs you right now. A conception to approve or a blocked task shows up here.
              </p>
              <ul :if={needs(@projects) != []}>
                <li :for={item <- needs(@projects)}>
                  <span class={[item.icon, item.tone, "size-4"]} aria-hidden="true"></span>
                  <p>{item.title}<em>{item.project.name}</em></p>
                  <.link navigate={~p"/board?project_id=#{item.project.id}"}>{item.action}</.link>
                </li>
              </ul>
            </section>

            <section id="live-console" class="conlive">
              <h2>Live console</h2>
              <ConsoleLog.lines
                id="live-console-log"
                lines={Enum.take(@events, 6)}
                empty="No event yet. The log fills as agents work on tasks."
              />
              <.link navigate={~p"/console"}>Open the full console</.link>
            </section>
          </div>
        </div>

        <div :if={@page == :not_found} id="board-error" class="empty tone-bad">
          Project not found. <.link navigate={~p"/board"}>See the projects</.link>
        </div>

        <div :if={@page == :project and @project.conception_state == "awaiting_approval"}>
          <.live_component
            module={Components.Conception}
            id={"conception-#{@project.id}"}
            project={@project}
          />
        </div>

        <.async_result :let={columns} :if={@page == :project} assign={@board}>
          <:loading>
            <div id="board-loading" class="empty">
              Loading tasks…
            </div>
          </:loading>
          <:failed :let={_failure}>
            <div id="board-error" class="empty tone-bad">
              Could not load the tasks.
            </div>
          </:failed>

          <% state = board_state(@project, @pilot, columns) %>
          <% {tone, icon, words} = run_state(state, @run.result.live) %>
          <% count = tally(columns) %>
          <section class="hero">
            <div>
              <h1 id="situation">{situation(@project, @pilot, columns, @run.result.live)}</h1>
              <p class="hero-sub">
                <b>{count.done} of {count.total}</b>
                tasks done, <span id="board-total-cost"><b class="whitespace-nowrap">US$ {format_usd(
                  total_cost(columns)
                )}</b>{if cap(state),
                  do: " of US$ #{format_usd(Decimal.from_float(cap(state) / 1))}"} spent</span>.
                <.link
                  :if={count.blocked > 0}
                  patch={~p"/board?project_id=#{@project.id}&view=board"}
                  class="tone-bad underline"
                >
                  {if count.blocked == 1,
                    do: "1 blocked task needs you.",
                    else: "#{count.blocked} blocked tasks need you."}
                </.link>
                <span :if={count.blocked == 0 and @project.conception_state != "awaiting_approval"}>
                  Nothing needs you.
                </span>
              </p>
            </div>
            <div class="act">
              <.live_component module={Components.Queues} id="queues" />
              <details
                id="operation-bar"
                class="ops"
                phx-mounted={JS.ignore_attributes(["open"])}
                phx-click-away={JS.remove_attribute("open", to: "#operation-bar")}
              >
                <summary class="btn btn-primary">
                  <span
                    class={if @pilot && @pilot.enabled?, do: "lamp", else: "hero-play-solid size-4"}
                    aria-hidden="true"
                  ></span>
                  {if @pilot && @pilot.enabled?, do: "Autopilot is on", else: "Start autopilot"}
                </summary>
                <div class="ops-panel">
                  <.live_component
                    module={Components.Autopilot}
                    id={"autopilot-#{@project.id}"}
                    project_id={@project.id}
                  />
                </div>
              </details>
            </div>
          </section>

          <div class="views">
            <nav class="pills" aria-label="Views of the project">
              <.link
                :for={view <- ~w(run flow board team)}
                patch={~p"/board?project_id=#{@project.id}&view=#{view}"}
                aria-current={view == @view && "page"}
              >
                {String.capitalize(view)}
              </.link>
            </nav>
            <p id="board-run-state" class={["state", tone]}>
              <span class={[icon, "size-4"]} aria-hidden="true"></span>{words}
            </p>
          </div>

          <Components.Run.view
            :if={@view == "run"}
            project={@project}
            run={@run.result}
            columns={columns}
            cost={total_cost(columns)}
            cap={cap(state)}
          />
          <Components.Flow.view
            :if={@view == "flow"}
            run={@run.result}
            columns={columns}
            cost={total_cost(columns)}
            cap={cap(state)}
          />

          <% lanes = List.keydelete(columns, :cancelled, 0) %>
          <section
            :if={@view == "board"}
            id="board-columns"
            class="columns"
            style={column_widths(lanes)}
            aria-label="Tasks"
          >
            <div
              :for={{state, tasks} <- lanes}
              id={"column-#{state}"}
              class={["column", "column-#{state}", tasks == [] && "z"]}
            >
              <div class="column-head">
                <h3>{label(state)}</h3>
                <span class="col-count">{length(tasks)}</span>
              </div>
              <div :if={tasks != []} class="column-cards">
                <article
                  :for={task <- shown(state, tasks, @unfolded)}
                  id={"task-#{task.id}"}
                  class={["task", back?(task) && "is-back"]}
                >
                  <div class="task-id">
                    <b>{task.code}</b>
                    <span class="whitespace-nowrap">US$ {format_usd(task.cost_usd)}</span>
                  </div>
                  <div>{task.title}</div>
                  <p class="note">
                    {task.specialist || "No specialist"}{case task.attempts do
                      0 -> ""
                      1 -> ", 1 attempt"
                      n -> ", #{n} attempts"
                    end}
                  </p>
                  <div :if={task.controls?} class="mt-2">
                    <.live_component
                      module={Components.Controls}
                      id={"controls-#{task.id}"}
                      task_id={task.id}
                    />
                  </div>
                  <div :if={task.status == :blocked} class="mt-2">
                    <.live_component
                      module={Components.Blocked}
                      id={"blocked-card-#{task.id}"}
                      task_id={task.id}
                      motive={task.motive}
                      human={task.human}
                    />
                  </div>
                </article>
              </div>
              <button
                :if={folded?(state, tasks, @unfolded)}
                type="button"
                id={"show-all-#{state}"}
                class="btn btn-sm more"
                phx-click="show_all"
                phx-value-state={state}
              >
                Show all {length(tasks)}
              </button>
            </div>
          </section>

          <div :if={@view == "team"} id="team" class="team-grid rise">
            <section class="panel">
              <h2>Team</h2>

              <.async_result :let={team_rows} assign={@team}>
                <:loading>
                  <p id="team-loading" class="note">Loading team…</p>
                </:loading>
                <:failed :let={_failure}>
                  <p id="team-error" class="note tone-bad">
                    Could not load the team performance.
                  </p>
                </:failed>

                <p :if={team_rows == []} id="team-empty" class="note">
                  No specialists in this project yet.
                </p>

                <div :if={team_rows != []} id="team-table" class="team overflow-x-auto">
                  <table class="table table-sm">
                    <thead>
                      <tr>
                        <th>Identifier</th>
                        <th>Version</th>
                        <th>Origin</th>
                        <th class="text-right">Done</th>
                        <th class="text-right">% first attempt</th>
                        <th class="text-right">Δ pp</th>
                        <th class="text-right">Average cycles</th>
                        <th>Top rejection</th>
                      </tr>
                    </thead>
                    <tbody>
                      <tr :for={row <- team_rows} id={"team-#{row.identifier}-v#{row.version}"}>
                        <td class="mono" data-l="Identifier">
                          {row.identifier}{if !row.active, do: " (inactive)"}
                        </td>
                        <td class="num" data-l="Version">{row.version}</td>
                        <td data-l="Origin">{row.origin || "-"}</td>
                        <td class="num text-right" data-l="Done">{row.tasks_done}</td>
                        <td class="num text-right" data-l="% first attempt">
                          <span class="whitespace-nowrap">
                            <span class="share" aria-hidden="true">
                              <i style={"width:#{row.first_attempt_percent || 0}%"}></i>
                            </span>{format_decimal(
                              row.first_attempt_percent
                            )}%
                          </span>
                        </td>
                        <td class="num text-right" data-l="Δ pp">
                          {format_delta(row.delta_points)}
                        </td>
                        <td class="num text-right" data-l="Average cycles">
                          {format_decimal(row.average_cycles)}
                        </td>
                        <td data-l="Top rejection">{row.top_rejection || "-"}</td>
                      </tr>
                    </tbody>
                  </table>
                </div>
              </.async_result>
            </section>

            <section class="panel">
              <h2>Pending lessons</h2>

              <.async_result :let={lessons} assign={@lessons}>
                <:loading>
                  <p id="lessons-loading" class="note">
                    Loading lessons…
                  </p>
                </:loading>
                <:failed :let={_failure}>
                  <p id="lessons-error" class="note tone-bad">
                    Could not load the lessons.
                  </p>
                </:failed>

                <p :if={lessons == []} id="lessons-empty" class="note">
                  No pending lessons.
                </p>

                <ul :if={lessons != []} id="lessons-list" class="lessons">
                  <li :for={lesson <- lessons} id={"lesson-#{lesson.id}"}>
                    <p
                      id={"lesson-text-#{lesson.id}"}
                      class={long_lesson?(lesson.text) && "line-clamp-4"}
                    >
                      <b class="soft">{lesson.identifier}</b> {lesson.text}
                    </p>
                    <button
                      :if={long_lesson?(lesson.text)}
                      type="button"
                      class="link"
                      phx-click={
                        JS.remove_class("line-clamp-4", to: "#lesson-text-#{lesson.id}")
                        |> JS.hide()
                      }
                    >
                      Show all
                    </button>
                    <span class="actions">
                      <button
                        type="button"
                        id={"lesson-promote-#{lesson.id}"}
                        phx-click="promote_lesson"
                        phx-value-id={lesson.id}
                        class="btn btn-sm"
                      >
                        Promote
                      </button>
                      <button
                        type="button"
                        id={"lesson-reject-#{lesson.id}"}
                        phx-click="reject_lesson"
                        phx-value-id={lesson.id}
                        class="btn btn-sm"
                      >
                        Reject
                      </button>
                    </span>
                  </li>
                </ul>
              </.async_result>
            </section>
          </div>
        </.async_result>
      </div>
    </Layouts.app>
    """
  end
end
