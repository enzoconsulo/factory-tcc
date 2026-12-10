defmodule FactoryWeb.Components.Blocked do
  @moduledoc """
  The card of a `blocked` task (FAB-405.5): the motive of its last block and the human's two
  doors, each asking for confirmation. It decides nothing - it only calls `Factory.Tasks.Reopen`:

    * **Reopen** = `Reopen.clone/1` (a substitute with the same work and a fresh count; the
      original is cancelled);
    * **Replan with a note** = `Reopen.replan/3` (the planner, in the background, with the note
      as the reason). Without a note nothing is sent.

  Expects `:id`, `:task_id`, `:motive` and `:human` (the last human action, or `nil`) in the
  `<.live_component>` assigns. After an action it tells the board to reload (`:board_changed`).
  """

  use FactoryWeb, :live_component

  alias Factory.Tasks.Reopen
  alias Factory.Tasks.Task

  # A motive can carry a stack: the card shows its head.
  @motive_chars 400

  @impl true
  def update(assigns, socket) do
    {:ok,
     socket
     |> assign(assigns)
     |> assign_new(:message, fn -> nil end)}
  end

  @impl true
  def handle_event("reopen", _params, socket) do
    message =
      case Reopen.clone(%Task{id: socket.assigns.task_id}) do
        {:ok, clone} -> "Reopened as #{clone.code}."
        {:error, :not_blocked} -> "The task is no longer blocked."
        {:error, reason} -> "Could not reopen: #{inspect(reason)}"
      end

    send(self(), :board_changed)
    {:noreply, assign(socket, message: message)}
  end

  def handle_event("replan", params, socket) do
    note = Map.get(params, "note", "")

    case Reopen.replan(%Task{id: socket.assigns.task_id}, note) do
      {:error, :empty_note} ->
        {:noreply, assign(socket, message: "Add a note for the planner first.")}

      {:error, :not_blocked} ->
        {:noreply, assign(socket, message: "The task is no longer blocked.")}

      _started ->
        send(self(), :board_changed)

        {:noreply,
         assign(socket, message: "Replanning requested: the planner runs in the background.")}
    end
  end

  defp head(nil), do: "No motive recorded."

  defp head(motive) do
    if String.length(motive) > @motive_chars,
      do: String.slice(motive, 0, @motive_chars) <> "…",
      else: motive
  end

  @impl true
  def render(assigns) do
    ~H"""
    <div id={"blocked-#{@task_id}"} class="flex flex-col gap-2 text-xs">
      <p
        id={"blocked-motive-#{@task_id}"}
        class="whitespace-pre-wrap break-words text-error"
        title={@motive}
        phx-no-format
      >{head(@motive)}</p>

      <p :if={@human} id={"blocked-human-#{@task_id}"} class="break-words text-base-content/70">
        Last human action: {@human.outcome} — {head(@human.report)}
      </p>

      <p :if={@message} id={"blocked-message-#{@task_id}"} class="text-base-content/70">
        {@message}
      </p>

      <button
        type="button"
        id={"blocked-reopen-#{@task_id}"}
        phx-click="reopen"
        phx-target={@myself}
        data-confirm="Reopen as a new task with a fresh count? The original is cancelled."
        class="btn btn-xs btn-primary"
      >
        Reopen
      </button>

      <form
        id={"blocked-replan-form-#{@task_id}"}
        phx-submit="replan"
        phx-target={@myself}
        class="flex flex-col gap-1"
      >
        <textarea
          name="note"
          required
          rows="2"
          placeholder="What the planner should know"
          class="textarea textarea-bordered textarea-xs"
        ></textarea>
        <button
          type="submit"
          id={"blocked-replan-#{@task_id}"}
          data-confirm="Ask the planner to replan this task with your note?"
          class="btn btn-xs"
        >
          Replan with note
        </button>
      </form>
    </div>
    """
  end
end
