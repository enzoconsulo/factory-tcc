defmodule FactoryWeb.BoardLive do
  @moduledoc """
  The factory's main screen: the project list and, inside a project, the board in columns
  plus the operation bar, live.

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

  The project page mounts `Components.Autopilot` (enable/disable with the two caps, what has
  been consumed, the stop reason) next to `Components.Queues` (pause/resume the Oban queues).
  Neither adds a mechanism: each only calls the module that already decides
  (`Factory.Autopilot.Server`, `Oban`).

  ## Horizontal scroll, not vertical

  The columns are a fixed-width row inside an `overflow-x-auto` container, so the page height
  does not grow with the number of columns; only the board scrolls.

  ## Pending lessons (FAB-707.8)

  Inside the Team section, below the performance table: the proposals of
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

  alias Factory.Events
  alias Factory.Projects.Project
  alias Factory.Repo
  alias Factory.Tasks.Reopen
  alias Factory.Tasks.Task
  alias Factory.Team.Lessons
  alias Factory.Team.Performance
  alias FactoryWeb.Components
  alias Phoenix.LiveView.AsyncResult

  @columns Task.states() ++ [:blocked]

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
       board: AsyncResult.loading(),
       team: AsyncResult.loading(),
       lessons: AsyncResult.loading(),
       reload_timer: nil,
       pending: no_pending()
     )}
  end

  # `project_id` comes raw from the URL. A non-numeric id would make `Repo.get/2` raise
  # `Ecto.Query.CastError`, so it is parsed first and a parse failure is treated as not found.
  @impl true
  def handle_params(%{"project_id" => project_id}, _uri, socket) do
    case Integer.parse(project_id) do
      {id, ""} ->
        case Repo.get(Project, id) do
          nil ->
            {:noreply, assign(socket, page: :not_found, project: nil)}

          project ->
            {:noreply,
             socket
             |> assign(page: :project, project: project)
             |> load_board()}
        end

      _ ->
        {:noreply, assign(socket, page: :not_found, project: nil)}
    end
  end

  def handle_params(_params, _uri, socket) do
    {:noreply, assign(socket, page: :select, project: nil, projects: project_summaries())}
  end

  @impl true
  def handle_info({:factory, [:factory, :task, :transition], _measurements, metadata}, socket) do
    if relevant_transition?(socket, metadata) do
      {:noreply, mark_stale(socket, :full)}
    else
      {:noreply, socket}
    end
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

  # A card component acted on its task (`Components.Blocked`): the board reloads at once.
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
    assign(socket, :projects, project_summaries())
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
    |> assign(:board, AsyncResult.ok(board, build_board(project.id)))
    |> assign(:team, AsyncResult.ok(team, build_team(project.id)))
    |> assign(:lessons, AsyncResult.ok(lessons, Lessons.pending(project.id)))
  end

  defp reload(socket), do: socket

  # The initial load is async so the page has a real "loading" state on first paint.
  defp load_board(%{assigns: %{project: project}} = socket) do
    assign_async(socket, [:board, :team, :lessons], fn ->
      {:ok,
       %{
         board: build_board(project.id),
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

    Enum.map(@columns, fn state -> {state, Map.get(by_state, state, [])} end)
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
    value
    |> Decimal.round(2)
    |> Decimal.to_string(:normal)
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
        counts: Map.get(counts, project.id, %{}),
        cost_usd: Map.get(costs, project.id, Decimal.new(0))
      }
    end)
  end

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
    <Layouts.app flash={@flash}>
      <div class="mx-auto max-w-7xl px-4 py-8">
        <.header>
          Task board
          <:subtitle>
            {if @project, do: "#{@project.name} · #{@project.domain}", else: "Select a project"}
          </:subtitle>
          <:actions :if={@page == :select}>
            <.button navigate={~p"/projects/new"} variant="primary" id="new-project-link">
              New project
            </.button>
          </:actions>
        </.header>

        <div :if={@page == :select} id="board-empty" class="mt-6">
          <p
            :if={@projects == []}
            class="rounded-lg border border-dashed border-base-300 p-8 text-center text-base-content/70"
          >
            There are no projects yet.
          </p>
          <div
            :if={@projects != []}
            id="project-list"
            class="grid grid-cols-1 gap-4 sm:grid-cols-2 lg:grid-cols-3"
          >
            <.link
              :for={project <- @projects}
              navigate={~p"/board?project_id=#{project.id}"}
              id={"project-#{project.id}"}
              class="block rounded-lg border border-base-300 bg-base-100 p-4 transition-colors hover:border-primary"
            >
              <div class="flex items-center justify-between">
                <span class="font-semibold">{project.name}</span>
                <span class="font-mono text-xs text-base-content/60">{project.domain}</span>
              </div>
              <div class="mt-2 flex flex-wrap gap-1">
                <span :for={state <- columns()} class="badge badge-sm badge-neutral">
                  {label(state)}: {Map.get(project.counts, state, 0)}
                </span>
              </div>
              <p class="mt-2 text-xs text-base-content/70">
                Accumulated cost:
                <span class="whitespace-nowrap font-mono tabular-nums">US$ {format_usd(
                  project.cost_usd
                )}</span>
              </p>
            </.link>
          </div>
        </div>

        <div
          :if={@page == :not_found}
          id="board-error"
          class="mt-6 rounded-lg border border-error/40 bg-error/10 p-8 text-center text-error"
        >
          Project not found.
        </div>

        <div :if={@page == :project and @project.conception_state == "awaiting_approval"} class="mt-6">
          <.live_component
            module={Components.Conception}
            id={"conception-#{@project.id}"}
            project={@project}
          />
        </div>

        <.async_result :let={columns} :if={@page == :project} assign={@board}>
          <:loading>
            <div id="board-loading" class="mt-6 p-8 text-center text-base-content/70">
              Loading tasks…
            </div>
          </:loading>
          <:failed :let={_failure}>
            <div
              id="board-error"
              class="mt-6 rounded-lg border border-error/40 bg-error/10 p-8 text-center text-error"
            >
              Could not load the tasks.
            </div>
          </:failed>

          <div id="operation-bar" class="mt-6 grid grid-cols-1 gap-4 lg:grid-cols-2">
            <.live_component
              module={Components.Autopilot}
              id={"autopilot-#{@project.id}"}
              project_id={@project.id}
            />
            <.live_component module={Components.Queues} id="queues" />
          </div>

          <p id="board-total-cost" class="mt-4 text-xs text-base-content/70">
            Total project cost:
            <span class="whitespace-nowrap font-mono tabular-nums">US$ {format_usd(
              total_cost(columns)
            )}</span>
          </p>

          <div id="team" class="mt-6">
            <h3 class="text-sm font-semibold uppercase tracking-wide">Team</h3>

            <.async_result :let={team_rows} assign={@team}>
              <:loading>
                <p id="team-loading" class="mt-2 text-xs text-base-content/70">Loading team…</p>
              </:loading>
              <:failed :let={_failure}>
                <p id="team-error" class="mt-2 text-xs text-error">
                  Could not load the team performance.
                </p>
              </:failed>

              <p
                :if={team_rows == []}
                id="team-empty"
                class="mt-2 rounded-lg border border-dashed border-base-300 p-4 text-center text-xs text-base-content/70"
              >
                No specialists in this project yet.
              </p>

              <div :if={team_rows != []} id="team-table" class="mt-2 overflow-x-auto">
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
                      <td class="font-mono text-xs">
                        {row.identifier}{if !row.active, do: " (inactive)"}
                      </td>
                      <td>{row.version}</td>
                      <td>{row.origin || "-"}</td>
                      <td class="text-right font-mono tabular-nums">{row.tasks_done}</td>
                      <td class="text-right font-mono tabular-nums">
                        {format_decimal(row.first_attempt_percent)}%
                      </td>
                      <td class="text-right font-mono tabular-nums">
                        {format_delta(row.delta_points)}
                      </td>
                      <td class="text-right font-mono tabular-nums">
                        {format_decimal(row.average_cycles)}
                      </td>
                      <td class="text-xs">{row.top_rejection || "-"}</td>
                    </tr>
                  </tbody>
                </table>
              </div>
            </.async_result>

            <h4 class="mt-4 text-xs font-semibold uppercase tracking-wide">Pending lessons</h4>

            <.async_result :let={lessons} assign={@lessons}>
              <:loading>
                <p id="lessons-loading" class="mt-2 text-xs text-base-content/70">
                  Loading lessons…
                </p>
              </:loading>
              <:failed :let={_failure}>
                <p id="lessons-error" class="mt-2 text-xs text-error">
                  Could not load the lessons.
                </p>
              </:failed>

              <p
                :if={lessons == []}
                id="lessons-empty"
                class="mt-2 rounded-lg border border-dashed border-base-300 p-4 text-center text-xs text-base-content/70"
              >
                No pending lessons.
              </p>

              <ul :if={lessons != []} id="lessons-list" class="mt-2 flex flex-col gap-2">
                <li
                  :for={lesson <- lessons}
                  id={"lesson-#{lesson.id}"}
                  class="flex items-center justify-between gap-2 rounded border border-base-200 p-2 text-xs"
                >
                  <span>
                    <span class="font-mono text-base-content/60">{lesson.identifier}</span>
                    — {lesson.text}
                  </span>
                  <span class="flex gap-1">
                    <button
                      type="button"
                      id={"lesson-promote-#{lesson.id}"}
                      phx-click="promote_lesson"
                      phx-value-id={lesson.id}
                      class="btn btn-xs btn-primary"
                    >
                      Promote
                    </button>
                    <button
                      type="button"
                      id={"lesson-reject-#{lesson.id}"}
                      phx-click="reject_lesson"
                      phx-value-id={lesson.id}
                      class="btn btn-xs btn-error"
                    >
                      Reject
                    </button>
                  </span>
                </li>
              </ul>
            </.async_result>
          </div>

          <div id="board-columns" class="mt-6 overflow-x-auto">
            <div class="flex gap-4 pb-2">
              <div
                :for={{state, tasks} <- columns}
                id={"column-#{state}"}
                class="w-64 flex-none rounded-lg border border-base-300 bg-base-100 p-3"
              >
                <div class="mb-3 flex items-center justify-between">
                  <h3 class="text-sm font-semibold uppercase tracking-wide">{label(state)}</h3>
                  <span class="badge badge-neutral">{length(tasks)}</span>
                </div>
                <p :if={tasks == []} class="text-xs text-base-content/50">No tasks</p>
                <div
                  :for={task <- tasks}
                  id={"task-#{task.id}"}
                  class="mb-2 rounded border border-base-200 p-2 text-sm last:mb-0"
                >
                  <div class="font-mono text-xs font-semibold">{task.code}</div>
                  <div class="truncate">{task.title}</div>
                  <div class="mt-1 text-xs text-base-content/60">
                    attempts: {task.attempts} · {task.specialist || "no specialist"} ·
                    <span class="whitespace-nowrap font-mono tabular-nums">US$ {format_usd(
                      task.cost_usd
                    )}</span>
                  </div>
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
                </div>
              </div>
            </div>
          </div>
        </.async_result>
      </div>
    </Layouts.app>
    """
  end
end
