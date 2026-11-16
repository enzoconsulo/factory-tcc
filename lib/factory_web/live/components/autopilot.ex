defmodule FactoryWeb.Components.Autopilot do
  @moduledoc """
  The autopilot control in the UI: the toggle, the two mandatory caps, how much of each has
  been used and, while sleeping, the rearm time.

  It is only a view over `Factory.Autopilot.Server`; no decision lives here. `update/2` starts
  the project's process under `Factory.Autopilot.Supervisor` or finds the one already running
  by its stable `:global` name (`Server.name/1`). Because the process is supervised, closing the
  page does not stop the autopilot. Enable/Disable call `Server.enable/4` and
  `Server.disable/1`. The "foundation only" box beside the spend cap passes
  `foundation_only: true` (FAB-704.7): the short real run of the foundation layer of a new stack.
  The capacity line (FAB-503.7) says where the elastic limit is and why ("capacity 1 of 7: free
  memory 900 MB"), only while there is one; beside it the "Grow back by itself" toggle
  (`Server.set_grow_back/2`) and the "Restore capacity" button (`Server.restore_capacity/1`).

  Expects `:id` and `:project_id` in the `<.live_component>` assigns.
  """

  use FactoryWeb, :live_component

  alias Factory.Autopilot.Server

  @impl true
  def update(%{project_id: project_id} = assigns, socket) do
    pid = Factory.Autopilot.ensure_started(project_id)

    {:ok,
     socket
     |> assign(assigns)
     |> assign(pid: pid, error: nil)
     |> assign_new(:form, fn -> empty_form() end)
     |> refresh_state()}
  end

  defp refresh_state(socket) do
    assign(socket, autopilot: Server.state(socket.assigns.pid))
  end

  defp empty_form,
    do:
      to_form(%{"spend_cap" => "", "max_rounds" => "", "foundation_only" => "false"},
        as: :autopilot
      )

  @impl true
  def handle_event("enable", %{"autopilot" => params}, socket) do
    cap = parse_number(params["spend_cap"])
    max = parse_integer(params["max_rounds"])

    opts = [foundation_only: params["foundation_only"] == "true"]

    case Server.enable(socket.assigns.pid, cap, max, opts) do
      {:ok, _public} ->
        {:noreply, socket |> assign(error: nil, form: empty_form()) |> refresh_state()}

      {:error, reasons} ->
        {:noreply, assign(socket, error: reasons, form: to_form(params, as: :autopilot))}
    end
  end

  def handle_event("disable", _params, socket) do
    :ok = Server.disable(socket.assigns.pid)
    {:noreply, socket |> assign(error: nil) |> refresh_state()}
  end

  def handle_event("grow_back", _params, socket) do
    on? = not socket.assigns.autopilot.capacity.grow_back?
    {:noreply, assign(socket, autopilot: Server.set_grow_back(socket.assigns.pid, on?))}
  end

  def handle_event("restore_capacity", _params, socket) do
    {:noreply, assign(socket, autopilot: Server.restore_capacity(socket.assigns.pid))}
  end

  defp parse_number(nil), do: nil
  defp parse_number(""), do: nil

  defp parse_number(text) do
    case Float.parse(text) do
      {number, _rest} -> number
      :error -> nil
    end
  end

  defp parse_integer(nil), do: nil
  defp parse_integer(""), do: nil

  defp parse_integer(text) do
    case Integer.parse(text) do
      {number, _rest} -> number
      :error -> nil
    end
  end

  defp status_text(%{enabled?: false, stop_reason: nil}), do: "Disabled"

  defp status_text(%{enabled?: false, stop_reason: reason, stop_detail: detail})
       when reason in [:budget, :foundation_done] and is_binary(detail),
       do: "Stopped: #{detail}"

  defp status_text(%{enabled?: false, stop_reason: :replanning, stop_detail: detail})
       when is_binary(detail),
       do: "Stopped: replanning #{detail}"

  defp status_text(%{enabled?: false, stop_reason: reason}),
    do: "Stopped: #{reason_text(reason)}"

  defp status_text(%{enabled?: true, sleeping_until: nil}), do: "Enabled"
  defp status_text(%{enabled?: true}), do: "Sleeping"

  defp reason_text(:disabled), do: "autopilot turned off manually"
  defp reason_text(:no_ready_task), do: "no task is ready"
  defp reason_text(:replanning), do: "a task asked for replanning"
  defp reason_text(:stalled), do: "consecutive rounds without finishing any work"
  defp reason_text(:failure), do: "the last round failed"
  defp reason_text(:spend_cap), do: "spend cap reached"
  defp reason_text(:budget), do: "the next task does not fit in the spend cap"
  defp reason_text(:max_rounds), do: "maximum rounds reached"
  defp reason_text(:foundation_done), do: "the foundation layer is finished"
  defp reason_text(reason), do: reason |> to_string() |> String.replace("_", " ")

  defp status_class(%{enabled?: false, stop_reason: nil}), do: "badge-neutral"
  defp status_class(%{enabled?: false}), do: "badge-error"
  defp status_class(%{enabled?: true, sleeping_until: nil}), do: "badge-success"
  defp status_class(%{enabled?: true}), do: "badge-warning"

  defp format(nil), do: "-"
  defp format(number) when is_float(number), do: :erlang.float_to_binary(number, decimals: 2)
  defp format(number) when is_integer(number), do: Integer.to_string(number)

  defp format_time(nil), do: "-"
  defp format_time(%DateTime{} = time), do: Calendar.strftime(time, "%Y-%m-%d %H:%M:%S")

  defp error_text(nil), do: nil

  defp error_text(reasons) when is_list(reasons) do
    Enum.map_join(reasons, "; ", &error_reason/1)
  end

  defp error_reason(:no_spend_cap), do: "enter the spend cap"
  defp error_reason(:no_max_rounds), do: "enter the maximum number of rounds"
  defp error_reason(reason), do: to_string(reason)

  @impl true
  def render(assigns) do
    ~H"""
    <div id={"autopilot-#{@project_id}"} class="rounded border border-base-300 p-4">
      <div class="flex items-center justify-between">
        <span class="font-semibold">Autopilot</span>
        <span id={"autopilot-status-#{@project_id}"} class={["badge", status_class(@autopilot)]}>
          {status_text(@autopilot)}
        </span>
      </div>

      <div
        id={"autopilot-capacity-#{@project_id}"}
        class="mt-2 flex flex-wrap items-center gap-3 text-sm"
      >
        <span
          :if={@autopilot.capacity.text}
          id={"autopilot-capacity-text-#{@project_id}"}
          class="text-base-content/70"
        >
          {@autopilot.capacity.text}
        </span>
        <label class="flex items-center gap-1">
          <input
            type="checkbox"
            id={"autopilot-grow-back-#{@project_id}"}
            class="toggle toggle-sm"
            checked={@autopilot.capacity.grow_back?}
            phx-click="grow_back"
            phx-target={@myself}
          /> Grow back by itself
        </label>
        <button
          :if={@autopilot.capacity.limit}
          type="button"
          id={"autopilot-restore-#{@project_id}"}
          phx-click="restore_capacity"
          phx-target={@myself}
          class="btn btn-ghost btn-xs"
        >
          Restore capacity
        </button>
      </div>

      <div :if={not @autopilot.enabled?} class="mt-3">
        <.form
          for={@form}
          id={"autopilot-form-#{@project_id}"}
          phx-submit="enable"
          phx-target={@myself}
        >
          <.input
            field={@form[:spend_cap]}
            type="number"
            step="0.01"
            label="Spend cap (US$)"
          />
          <.input
            field={@form[:foundation_only]}
            type="checkbox"
            label="Foundation only (stop after the foundation layer)"
          />
          <.input field={@form[:max_rounds]} type="number" label="Maximum rounds" />
          <button
            type="submit"
            id={"autopilot-enable-#{@project_id}"}
            class="btn btn-primary btn-sm mt-2"
          >
            Enable
          </button>
        </.form>
        <p :if={@error} id={"autopilot-error-#{@project_id}"} class="mt-1 text-xs text-error">
          {error_text(@error)}
        </p>
      </div>

      <div :if={@autopilot.enabled?} class="mt-3 flex flex-col gap-1 text-sm">
        <p id={"autopilot-spent-#{@project_id}"}>
          Spent: US$ {format(@autopilot.total_spent)} / US$ {format(@autopilot.spend_cap)}
        </p>
        <p id={"autopilot-rounds-#{@project_id}"}>
          Rounds: {@autopilot.rounds_done} / {format(@autopilot.max_rounds)}
        </p>
        <p
          :if={@autopilot.foundation_only?}
          id={"autopilot-foundation-#{@project_id}"}
          class="text-base-content/70"
        >
          Foundation only: stops when the foundation layer is finished
        </p>
        <p
          :if={@autopilot.sleeping_until}
          id={"autopilot-rearm-#{@project_id}"}
          class="text-base-content/70"
        >
          Sleeping — rearm at {format_time(@autopilot.sleeping_until)}
        </p>
        <button
          type="button"
          id={"autopilot-disable-#{@project_id}"}
          phx-click="disable"
          phx-target={@myself}
          class="btn btn-error btn-sm mt-2 self-start"
        >
          Disable
        </button>
      </div>
    </div>
    """
  end
end
