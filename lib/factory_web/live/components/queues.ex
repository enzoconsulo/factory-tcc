defmodule FactoryWeb.Components.Queues do
  @moduledoc """
  Pause and resume the Oban queues from the page, through `Oban.pause_all_queues/1` and
  `Oban.resume_all_queues/1`. No queue is left out and no mechanism is added here.

  Expects `:id` in the `<.live_component>` assigns. `:oban` is optional: the name of the
  instance to control, `Oban` by default. A test that needs real queues passes the name of its
  own instance, because the test config starts Oban with no queues (`testing: :manual`).
  """

  use FactoryWeb, :live_component

  @impl true
  def update(assigns, socket) do
    {:ok,
     socket
     |> assign(assigns)
     |> assign_new(:oban, fn -> Oban end)
     |> refresh_state()}
  end

  defp refresh_state(socket) do
    queues = Oban.check_all_queues(socket.assigns.oban)
    assign(socket, queues: queues, paused?: paused?(queues))
  end

  # Pause and resume only post a signal to the notifier and return: the producers apply it a
  # moment later, so reading the state right after showed the OLD one (the badge contradicted the
  # click). Wait, with a deadline, until the queues report the state that was asked for.
  @settle_tries 100
  @settle_step_ms 10

  defp settle(socket, expected, tries \\ @settle_tries) do
    socket = refresh_state(socket)

    if socket.assigns.paused? == expected or tries == 0 do
      socket
    else
      Process.sleep(@settle_step_ms)
      settle(socket, expected, tries - 1)
    end
  end

  defp paused?([]), do: false
  defp paused?(queues), do: Enum.all?(queues, & &1.paused)

  @impl true
  def handle_event("pause", _params, socket) do
    :ok = Oban.pause_all_queues(socket.assigns.oban)
    {:noreply, settle(socket, true)}
  end

  def handle_event("resume", _params, socket) do
    :ok = Oban.resume_all_queues(socket.assigns.oban)
    {:noreply, settle(socket, false)}
  end

  @impl true
  def render(assigns) do
    ~H"""
    <div id={@id} class="rounded border border-base-300 p-4">
      <div class="flex items-center justify-between">
        <span class="font-semibold">Queues</span>
        <span
          id={"#{@id}-status"}
          class={["badge", (@paused? && "badge-warning") || "badge-success"]}
        >
          {if @paused?, do: "Paused", else: "Active"}
        </span>
      </div>
      <div class="mt-3">
        <button
          :if={not @paused?}
          type="button"
          id={"#{@id}-pause"}
          phx-click="pause"
          phx-target={@myself}
          class="btn btn-sm btn-warning"
        >
          Pause queues
        </button>
        <button
          :if={@paused?}
          type="button"
          id={"#{@id}-resume"}
          phx-click="resume"
          phx-target={@myself}
          class="btn btn-sm btn-primary"
        >
          Resume queues
        </button>
      </div>
    </div>
    """
  end
end
