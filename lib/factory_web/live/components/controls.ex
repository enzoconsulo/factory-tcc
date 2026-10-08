defmodule FactoryWeb.Components.Controls do
  @moduledoc """
  Stop and resume an agent from the UI. It composes two existing, tested mechanisms:

    * **Stop** = `Factory.Agents.Supervisor.stop_agent/1` (kills the supervised process) plus a
      raw event with reason `:stopped_by_operator`. It never calls `Factory.Tasks.Transition`,
      so `attempts` is untouched: an operator stop never costs a cycle.
    * **Resume** = `Factory.Recovery.reconcile/1` scoped to ONE task: it restores the previous
      state when there is one, and commits partial work in the task's `areas` before
      re-queueing. Resuming a verifier or reviewer spends an attempt, like a real failure.

  Expects `:id` and `:task_id` in the `<.live_component>` assigns; it loads the task (with
  `:areas` and `:project`, which `reconcile/1` requires) and the accumulated spend itself.
  """

  use FactoryWeb, :live_component

  import Ecto.Query, only: [from: 2]

  alias Factory.Agents.Supervisor, as: AgentSupervisor
  alias Factory.Events
  alias Factory.Recovery
  alias Factory.Repo
  alias Factory.Tasks.Task

  @resumable_states [:in_progress, :in_testing, :in_review]

  @impl true
  def update(%{task_id: task_id} = assigns, socket) do
    {:ok,
     socket
     |> assign(assigns)
     |> assign_new(:confirming?, fn -> false end)
     |> assign_new(:message, fn -> nil end)
     |> reload(task_id)}
  end

  @impl true
  def handle_event("request_stop", _params, socket) do
    {:noreply, assign(socket, confirming?: true)}
  end

  def handle_event("cancel_stop", _params, socket) do
    {:noreply, assign(socket, confirming?: false)}
  end

  def handle_event("confirm_stop", _params, socket) do
    task = socket.assigns.task
    _ = AgentSupervisor.stop_agent(task.id)

    # Emitted as a task transition (only `Factory.Telemetry.events/0` reach PubSub). There is
    # no real state change, so `from` and `to` are the same status; `reason` carries the fact.
    Events.task_transition(%{
      task_id: task.id,
      from: task.status,
      to: task.status,
      reason: :stopped_by_operator
    })

    {:noreply,
     socket
     |> assign(confirming?: false, message: "Task stopped — returned to the queue.")
     |> reload(task.id)}
  end

  def handle_event("resume", _params, socket) do
    task = socket.assigns.task
    report = Recovery.reconcile(tasks: [task])

    message =
      case report.orphans do
        [finding] -> resume_message(finding)
        [] -> "Nothing to resume — the task is already queued."
      end

    {:noreply, socket |> assign(message: message) |> reload(task.id)}
  end

  defp resume_message(%{commit: nil}), do: "Task re-queued."

  defp resume_message(%{commit: hash}) do
    "Task re-queued — partial work committed (#{hash})."
  end

  defp reload(socket, task_id) do
    task = Task |> Repo.get!(task_id) |> Repo.preload([:areas, :project])
    in_flight? = in_flight?(task_id)

    assign(socket,
      task: task,
      in_flight?: in_flight?,
      spent_usd: total_spent(task_id),
      resumable?: not in_flight? and task.status in @resumable_states
    )
  end

  defp in_flight?(task_id) do
    Enum.any?(AgentSupervisor.list(), &(&1.task_id == task_id))
  end

  # Per task (cycles -> dispatches -> usages); shown before confirming a stop.
  defp total_spent(task_id) do
    Repo.one(
      from(t in Task,
        join: c in assoc(t, :cycles),
        join: d in assoc(c, :dispatches),
        join: u in assoc(d, :usages),
        where: t.id == ^task_id,
        select: sum(u.cost_usd)
      )
    ) || Decimal.new(0)
  end

  @impl true
  def render(assigns) do
    ~H"""
    <div id={"controls-#{@task.id}"} class="flex flex-col gap-2">
      <p :if={@message} id={"controls-message-#{@task.id}"} class="text-xs text-base-content/70">
        {@message}
      </p>

      <div :if={@in_flight? and not @confirming?}>
        <button
          type="button"
          phx-click="request_stop"
          phx-target={@myself}
          id={"controls-stop-#{@task.id}"}
          class="btn btn-sm btn-error"
        >
          Stop
        </button>
      </div>

      <div
        :if={@in_flight? and @confirming?}
        id={"controls-confirm-#{@task.id}"}
        class="rounded border border-error/40 bg-error/10 p-2 text-xs"
      >
        <p id={"controls-spent-#{@task.id}"}>Spent on this task so far: US$ {@spent_usd}</p>
        <p>
          Stopping kills the process now and returns the task to the queue, without costing a cycle.
        </p>
        <div class="mt-2 flex gap-2">
          <button
            type="button"
            phx-click="confirm_stop"
            phx-target={@myself}
            id={"controls-confirm-stop-#{@task.id}"}
            class="btn btn-xs btn-error"
          >
            Confirm stop
          </button>
          <button
            type="button"
            phx-click="cancel_stop"
            phx-target={@myself}
            id={"controls-cancel-stop-#{@task.id}"}
            class="btn btn-xs"
          >
            Cancel
          </button>
        </div>
      </div>

      <div :if={@resumable?}>
        <button
          type="button"
          phx-click="resume"
          phx-target={@myself}
          id={"controls-resume-#{@task.id}"}
          class="btn btn-sm btn-primary"
        >
          Resume
        </button>
      </div>
    </div>
    """
  end
end
