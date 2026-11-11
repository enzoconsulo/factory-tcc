defmodule FactoryWeb.ConsoleLive do
  @moduledoc """
  The live console: who is running now, what each turn cost, and the quota wall — while it
  happens.

  Three blocks, each with its own source of truth:

    * **in flight** — `Factory.Agents.Supervisor.list/0`, which queries the real `Registry`.
      Agent death is not emitted on the bus, so the list is refreshed by a periodic tick as
      well as on every task transition.
    * **cost per task** — `Factory.Tasks.Usage` summed per task (never per dispatch), with the
      input / cache-write / cache-read / output split shown.
    * **quota wall** — subscribes to `[:factory, :quota, :hit]` and `[:factory, :quota, :rearm]`.
      The initial state is best effort (`Process.whereis/1` before asking `Factory.Quota`),
      since that process may not be running.

  Turns arriving on `[:factory, :dispatch, :turn]` for the selected agent are kept in a bounded
  in-memory list (`@console_limit_per_agent`). The optional `:tool` metadata is shown when
  present.
  """

  use FactoryWeb, :live_view

  import Ecto.Query, only: [from: 2]

  alias Factory.Agents.Supervisor, as: AgentSupervisor
  alias Factory.Events
  alias Factory.Projects.Project
  alias Factory.Publishing.Worktree
  alias Factory.Queue.Workspace
  alias Factory.Quota
  alias Factory.Repo
  alias Factory.Tasks.Task

  @in_flight_interval :timer.seconds(3)
  @console_limit_per_agent 200

  @impl true
  def mount(_params, _session, socket) do
    _ =
      if connected?(socket) do
        _ = Events.subscribe()
        schedule_refresh()
      end

    {:ok,
     socket
     |> assign(selected: nil, console: [], quota: quota_now())
     |> refresh_in_flight()
     |> refresh_costs()}
  end

  @impl true
  def handle_event("select", %{"task_id" => task_id}, socket) do
    {:noreply, assign(socket, selected: task_id, console: [])}
  end

  @impl true
  def handle_info(:refresh_in_flight, socket) do
    schedule_refresh()
    {:noreply, refresh_in_flight(socket)}
  end

  def handle_info({:factory, [:factory, :task, :transition], _measurements, _metadata}, socket) do
    {:noreply, socket |> refresh_in_flight() |> refresh_costs()}
  end

  def handle_info({:factory, [:factory, :dispatch, :turn], measurements, metadata}, socket) do
    {:noreply,
     socket |> add_turn_cost(measurements, metadata) |> record_turn(measurements, metadata)}
  end

  def handle_info({:factory, [:factory, :quota, :hit], _measurements, metadata}, socket) do
    {:noreply, assign(socket, quota: %{hit?: true, reopens_at: Map.get(metadata, :reopens_at)})}
  end

  def handle_info({:factory, [:factory, :quota, :rearm], _measurements, _metadata}, socket) do
    {:noreply, assign(socket, quota: %{hit?: false, reopens_at: nil})}
  end

  def handle_info({:factory, _name, _measurements, _metadata}, socket), do: {:noreply, socket}

  defp schedule_refresh,
    do: Process.send_after(self(), :refresh_in_flight, @in_flight_interval)

  defp refresh_in_flight(socket) do
    in_flight = AgentSupervisor.list() |> Enum.map(&with_task/1)
    socket |> assign(in_flight: in_flight) |> refresh_worktrees(in_flight)
  end

  # `nil` in `:shared` (there are no worktrees to show); otherwise one row per task with a live
  # worktree, refreshed on the same ticks and transitions as the in-flight list. Only the projects
  # with a task in flight (and a directory on disk) are asked: a stopped project costs no `git`.
  defp refresh_worktrees(socket, in_flight) do
    worktrees =
      if Worktree.isolation() == :worktree do
        for project <- active_projects(),
            item <- Workspace.live(project, in_flight),
            do: Map.put(item, :project, project.name)
      end

    assign(socket, worktrees: worktrees)
  end

  defp active_projects do
    ids =
      Repo.all(
        from(t in Task,
          where: t.status in [:in_progress, :in_testing, :in_review],
          distinct: true,
          select: t.project_id
        )
      )

    from(p in Project, where: p.id in ^ids, order_by: p.name)
    |> Repo.all()
    |> Enum.filter(&File.dir?(&1.path))
  end

  defp with_task(%{task_id: task_id} = agent) do
    Map.put(agent, :task, task_id |> numeric_id() |> fetch_task())
  end

  defp numeric_id(id) when is_integer(id), do: id

  defp numeric_id(id) when is_binary(id) do
    case Integer.parse(id) do
      {number, ""} -> number
      _ -> nil
    end
  end

  defp numeric_id(_id), do: nil

  defp fetch_task(nil), do: nil
  defp fetch_task(id), do: Repo.get(Task, id)

  defp refresh_costs(socket), do: assign(socket, costs: costs_per_task())

  # A turn only adds its own tokens and cost to the task's row (FAB-702.3); the global aggregate
  # runs on transitions (and when the task has no row yet, because the row needs its code,
  # title and project). A transition's full reload replaces the figures with the database's.
  defp add_turn_cost(socket, measurements, metadata) do
    task_id = Map.get(metadata, :task_id)

    case Enum.split_with(socket.assigns.costs, &(&1.task_id == task_id)) do
      {[row], rest} ->
        costs = [bump(row, measurements) | rest] |> Enum.sort_by(& &1.cost_usd, {:desc, Decimal})
        assign(socket, costs: costs)

      _ ->
        refresh_costs(socket)
    end
  end

  defp bump(row, measurements) do
    %{
      row
      | input_tokens: (row.input_tokens || 0) + Map.get(measurements, :input_tokens, 0),
        cache_write_tokens:
          (row.cache_write_tokens || 0) + Map.get(measurements, :cache_write_tokens, 0),
        cache_read_tokens:
          (row.cache_read_tokens || 0) + Map.get(measurements, :cache_read_tokens, 0),
        output_tokens: (row.output_tokens || 0) + Map.get(measurements, :output_tokens, 0),
        cost_usd:
          Decimal.add(
            row.cost_usd || Decimal.new(0),
            to_decimal(Map.get(measurements, :cost_usd))
          )
    }
  end

  defp to_decimal(nil), do: Decimal.new(0)
  defp to_decimal(%Decimal{} = value), do: value
  defp to_decimal(value) when is_integer(value), do: Decimal.new(value)
  defp to_decimal(value) when is_float(value), do: Decimal.from_float(value)

  # The project is joined because task codes repeat across projects.
  defp costs_per_task do
    Repo.all(
      from(t in Task,
        join: p in assoc(t, :project),
        join: c in assoc(t, :cycles),
        join: d in assoc(c, :dispatches),
        join: u in assoc(d, :usages),
        group_by: [t.id, t.code, t.title, p.name],
        select: %{
          task_id: t.id,
          code: t.code,
          title: t.title,
          project: p.name,
          input_tokens: sum(u.input_tokens),
          cache_write_tokens: sum(u.cache_write_tokens),
          cache_read_tokens: sum(u.cache_read_tokens),
          output_tokens: sum(u.output_tokens),
          cost_usd: sum(u.cost_usd)
        },
        order_by: [desc: sum(u.cost_usd)]
      )
    )
  end

  # Thousands separator (comma) for integer token counts.
  defp format_integer(nil), do: "0"

  defp format_integer(value) do
    value
    |> Integer.to_string()
    |> group_thousands()
  end

  # "US$ 0.60": two fixed decimals and a thousands separator, so the cost does not run into
  # its neighbours.
  defp format_cost(nil), do: "US$ 0.00"

  defp format_cost(value) do
    [integer_part, decimal_part] =
      value
      |> Decimal.round(2)
      |> Decimal.to_string(:normal)
      |> String.split(".")

    "US$ " <> group_thousands(integer_part) <> "." <> decimal_part
  end

  defp group_thousands(digits) do
    digits
    |> String.reverse()
    |> String.replace(~r/(\d{3})(?=\d)/, "\\1,")
    |> String.reverse()
  end

  defp quota_now do
    case Process.whereis(Quota) do
      nil -> %{hit?: false, reopens_at: nil}
      pid -> pid |> Quota.state() |> Map.take([:hit?, :reopens_at])
    end
  end

  defp record_turn(socket, measurements, metadata) do
    task_id = Map.get(metadata, :task_id)

    if socket.assigns.selected != nil and to_string(task_id) == socket.assigns.selected do
      entry = %{
        turn: Map.get(metadata, :turn),
        tool: Map.get(metadata, :tool, "—"),
        input_tokens: Map.get(measurements, :input_tokens, 0),
        cache_write_tokens: Map.get(measurements, :cache_write_tokens, 0),
        cache_read_tokens: Map.get(measurements, :cache_read_tokens, 0),
        output_tokens: Map.get(measurements, :output_tokens, 0),
        cost_usd: Map.get(measurements, :cost_usd, 0)
      }

      console = [entry | socket.assigns.console] |> Enum.take(@console_limit_per_agent)
      assign(socket, :console, console)
    else
      socket
    end
  end

  @impl true
  def render(assigns) do
    ~H"""
    <Layouts.app flash={@flash}>
      <div class="mx-auto max-w-7xl px-4 py-8">
        <.header>
          Console
          <:subtitle>Agents in flight, cost per task and the quota wall, live</:subtitle>
        </.header>

        <div
          :if={@quota.hit?}
          id="quota-hit"
          class="mt-6 rounded-lg border border-warning/40 bg-warning/10 p-4 text-warning"
        >
          <p class="font-semibold">The subscription quota has been hit.</p>

          <p class="text-sm">
            Reopens at {if @quota.reopens_at,
              do: Calendar.strftime(@quota.reopens_at, "%d/%m %H:%M UTC"),
              else: "unknown time"}.
          </p>
        </div>

        <div class="mt-6 grid grid-cols-1 gap-4 lg:grid-cols-3">
          <div id="in-flight" class="rounded-lg border border-base-300 bg-base-100 p-4">
            <h3 class="mb-3 text-sm font-semibold uppercase tracking-wide">In flight</h3>

            <p :if={@in_flight == []} id="in-flight-empty" class="text-xs text-base-content/50">
              No agent in flight right now.
            </p>

            <ul class="flex flex-col gap-2">
              <li :for={agent <- @in_flight} id={"agent-#{agent.task_id}"}>
                <button
                  type="button"
                  phx-click="select"
                  phx-value-task_id={agent.task_id}
                  class={[
                    "w-full rounded border p-2 text-left text-sm",
                    (to_string(agent.task_id) == @selected && "border-primary bg-primary/10") ||
                      "border-base-200"
                  ]}
                >
                  <div class="font-mono text-xs font-semibold">
                    {if agent.task, do: agent.task.code, else: inspect(agent.task_id)}
                  </div>

                  <div class="truncate text-xs text-base-content/60">
                    {if agent.task, do: agent.task.title, else: "unknown task"} · {agent.role}
                  </div>
                </button>
              </li>
            </ul>
          </div>

          <div
            :if={@worktrees != nil}
            id="worktrees"
            class="rounded-lg border border-base-300 bg-base-100 p-4 lg:col-span-3"
          >
            <h3 class="mb-3 text-sm font-semibold uppercase tracking-wide">Live worktrees</h3>

            <p :if={@worktrees == []} id="worktrees-empty" class="text-xs text-base-content/50">
              No task has a worktree right now.
            </p>

            <ul class="flex flex-col gap-1">
              <li
                :for={item <- @worktrees}
                id={"worktree-#{item.code}"}
                class="font-mono text-xs"
              >
                {item.project} · {item.code} · {item.branch} · {item.role || "idle"}
              </li>
            </ul>
          </div>

          <div id="console" class="rounded-lg border border-base-300 bg-base-100 p-4 lg:col-span-2">
            <h3 class="mb-3 text-sm font-semibold uppercase tracking-wide">Console</h3>

            <p :if={@selected == nil} id="console-select" class="text-xs text-base-content/50">
              Select an agent in flight to see its turns.
            </p>

            <p
              :if={@selected != nil and @console == []}
              id="console-empty"
              class="text-xs text-base-content/50"
            >
              No turn recorded yet for this agent.
            </p>

            <ul :if={@selected != nil and @console != []} class="flex flex-col gap-2">
              <li :for={entry <- @console} class="rounded border border-base-200 p-2 text-xs">
                <span class="font-mono font-semibold">turn {entry.turn}</span>
                · tool: {entry.tool} · input {entry.input_tokens} · cache-write {entry.cache_write_tokens} · cache-read {entry.cache_read_tokens} · output {entry.output_tokens} · US$ {entry.cost_usd}
              </li>
            </ul>
          </div>
        </div>

        <div id="cost-per-task" class="mt-6 rounded-lg border border-base-300 bg-base-100 p-4">
          <h3 class="mb-3 text-sm font-semibold uppercase tracking-wide">Cost per task</h3>

          <p :if={@costs == []} id="cost-empty" class="text-xs text-base-content/50">
            No spend recorded yet.
          </p>

          <div :if={@costs != []} class="overflow-x-auto">
            <table class="w-full text-left text-xs">
              <thead>
                <tr class="text-base-content/60">
                  <th class="pb-2">Task</th>

                  <th class="pb-2">Project</th>

                  <th class="pb-2 text-right">Input</th>

                  <th class="pb-2 text-right">Cache write</th>

                  <th class="pb-2 text-right">Cache read</th>

                  <th class="pb-2 text-right">Output</th>

                  <th class="pb-2 text-right">Cost</th>
                </tr>
              </thead>

              <tbody>
                <tr
                  :for={row <- @costs}
                  id={"cost-#{row.task_id}"}
                  class="border-t border-base-200"
                >
                  <td class="py-1 whitespace-nowrap font-mono">{row.code} — {row.title}</td>

                  <td class="py-1 whitespace-nowrap">{row.project}</td>

                  <td class="py-1 text-right font-mono tabular-nums">
                    {format_integer(row.input_tokens)}
                  </td>

                  <td class="py-1 text-right font-mono tabular-nums">
                    {format_integer(row.cache_write_tokens)}
                  </td>

                  <td class="py-1 text-right font-mono tabular-nums">
                    {format_integer(row.cache_read_tokens)}
                  </td>

                  <td class="py-1 text-right font-mono tabular-nums">
                    {format_integer(row.output_tokens)}
                  </td>

                  <td class="py-1 text-right font-mono tabular-nums">
                    {format_cost(row.cost_usd)}
                  </td>
                </tr>
              </tbody>
            </table>
          </div>
        </div>
      </div>
    </Layouts.app>
    """
  end
end
