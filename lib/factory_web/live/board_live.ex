defmodule FactoryWeb.BoardLive do
  @moduledoc """
  The factory's main screen: a project's tasks grouped by the six pipeline states plus
  `blocked`, live.

  "Live" means no polling: `mount/3` subscribes to `Factory.Events` and `handle_info/2`
  reloads only when a task changes state. The screen reads the same database the engine
  writes.

  Without `?project_id=` it lists the projects to choose from; with an unknown or malformed
  `project_id` it shows a readable error instead of crashing.
  """

  use FactoryWeb, :live_view

  import Ecto.Query, only: [from: 2]

  alias Factory.Events
  alias Factory.Projects.Project
  alias Factory.Repo
  alias Factory.Tasks.Task
  alias Phoenix.LiveView.AsyncResult

  @columns Task.states() ++ [:blocked]

  @labels %{
    backlog: "Backlog",
    ready: "Ready",
    in_progress: "In progress",
    in_testing: "In testing",
    in_review: "In review",
    done: "Done",
    blocked: "Blocked"
  }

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
       board: AsyncResult.loading()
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
    {:noreply, assign(socket, page: :select, project: nil, projects: Repo.all(Project))}
  end

  @impl true
  def handle_info({:factory, [:factory, :task, :transition], _measurements, _metadata}, socket) do
    {:noreply, reload(socket)}
  end

  def handle_info({:factory, _name, _measurements, _metadata}, socket), do: {:noreply, socket}

  # Event-driven reload is synchronous on purpose: it is one fast query, and staying
  # synchronous avoids a race between the event and the next render.
  defp reload(%{assigns: %{page: :project, project: project, board: board}} = socket) do
    assign(socket, :board, AsyncResult.ok(board, build_board(project.id)))
  end

  defp reload(socket), do: socket

  # The initial load is async so the page has a real "loading" state on first paint.
  defp load_board(%{assigns: %{project: project}} = socket) do
    assign_async(socket, :board, fn -> {:ok, %{board: build_board(project.id)}} end)
  end

  defp build_board(project_id) do
    costs = costs_per_task(project_id)

    by_state =
      project_id
      |> project_tasks()
      |> Enum.map(&card(&1, costs))
      |> Enum.group_by(& &1.status)

    Enum.map(@columns, fn state -> {state, Map.get(by_state, state, [])} end)
  end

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

  defp card(task, costs) do
    %{
      id: task.id,
      code: task.code,
      title: task.title,
      status: task.status,
      attempts: task.attempts,
      specialist: task.specialist && task.specialist.name,
      cost_usd: Map.get(costs, task.id, Decimal.new(0))
    }
  end

  defp label(state), do: Map.get(@labels, state, to_string(state))

  @impl true
  def render(assigns) do
    ~H"""
    <Layouts.app flash={@flash}>
      <div class="mx-auto max-w-7xl px-4 py-8">
        <.header>
          Task board
          <:subtitle>{if @project, do: @project.name, else: "Select a project"}</:subtitle>
        </.header>

        <div
          :if={@page == :select}
          id="board-empty"
          class="mt-6 rounded-lg border border-dashed border-base-300 p-8 text-center"
        >
          <p class="text-base-content/70">No project selected.</p>
          <p :if={@projects == []} class="mt-2 text-sm text-base-content/50">
            There are no projects yet.
          </p>
          <ul :if={@projects != []} class="mt-4 flex flex-col items-center gap-2">
            <li :for={project <- @projects}>
              <.link navigate={~p"/board?project_id=#{project.id}"} class="link link-primary">
                {project.name}
              </.link>
            </li>
          </ul>
        </div>

        <div
          :if={@page == :not_found}
          id="board-error"
          class="mt-6 rounded-lg border border-error/40 bg-error/10 p-8 text-center text-error"
        >
          Project not found.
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
          <div
            id="board-columns"
            class="mt-6 grid grid-cols-1 gap-4 sm:grid-cols-2 lg:grid-cols-4 xl:grid-cols-7"
          >
            <div
              :for={{state, tasks} <- columns}
              id={"column-#{state}"}
              class="rounded-lg border border-base-300 bg-base-100 p-3"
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
                  attempts: {task.attempts} · {task.specialist || "no specialist"} · US$ {task.cost_usd}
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
