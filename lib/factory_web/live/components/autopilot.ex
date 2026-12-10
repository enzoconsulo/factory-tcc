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
  With "foundation only" checked, "Then continue with" shows the long run's spend cap and rounds
  (FAB-704.8, `then_spend_cap:`/`then_max_rounds:` of `Server.enable/4`; both or neither), and
  the foundation line (`#autopilot-foundation-<id>`) says the verdict: passed and continuing,
  with what the foundation used, or why it failed.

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
      to_form(
        %{
          "spend_cap" => "",
          "max_rounds" => "",
          "foundation_only" => "false",
          "then_spend_cap" => "",
          "then_max_rounds" => ""
        },
        as: :autopilot
      )

  @impl true
  def handle_event("enable", %{"autopilot" => params}, socket) do
    cap = parse_number(params["spend_cap"])
    max = parse_integer(params["max_rounds"])

    opts = [
      foundation_only: params["foundation_only"] == "true",
      then_spend_cap: parse_number(params["then_spend_cap"]),
      then_max_rounds: parse_integer(params["then_max_rounds"])
    ]

    case Server.enable(socket.assigns.pid, cap, max, opts) do
      {:ok, _public} ->
        send(self(), :board_changed)
        {:noreply, socket |> assign(error: nil, form: empty_form()) |> refresh_state()}

      {:error, reasons} ->
        {:noreply, assign(socket, error: reasons, form: to_form(params, as: :autopilot))}
    end
  end

  # Only re-renders the form: "Then continue with" follows the "foundation only" box.
  def handle_event("change", %{"autopilot" => params}, socket),
    do: {:noreply, assign(socket, form: to_form(params, as: :autopilot))}

  def handle_event("disable", _params, socket) do
    :ok = Server.disable(socket.assigns.pid)
    send(self(), :board_changed)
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

  defp status_text(%{enabled?: false, stop_reason: :foundation_failed, stop_detail: detail})
       when is_binary(detail),
       do: "Stopped: foundation failed: #{detail}"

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
  defp reason_text(:foundation_failed), do: "the foundation did not pass"
  defp reason_text(reason), do: reason |> to_string() |> String.replace("_", " ")

  defp status_class(%{enabled?: false, stop_reason: nil}), do: "tone-dim"
  defp status_class(%{enabled?: false}), do: "tone-bad"
  defp status_class(%{enabled?: true, sleeping_until: nil}), do: "tone-ok"
  defp status_class(%{enabled?: true}), do: "tone-warn"

  defp format(nil), do: "-"
  defp format(number) when is_float(number), do: :erlang.float_to_binary(number, decimals: 2)
  defp format(number) when is_integer(number), do: Integer.to_string(number)

  defp format_time(%DateTime{} = time), do: Calendar.strftime(time, "%Y-%m-%d %H:%M:%S")

  defp error_text(reasons) when is_list(reasons) do
    Enum.map_join(reasons, "; ", &error_reason/1)
  end

  defp error_reason(:no_spend_cap), do: "enter the spend cap"
  defp error_reason(:no_max_rounds), do: "enter the maximum number of rounds"

  defp error_reason(:then_incomplete),
    do:
      "to continue after the foundation, enter both the spend cap and the maximum rounds " <>
        "(or leave both empty)"

  defp error_reason(reason), do: to_string(reason)

  defp then_open?(form), do: form[:foundation_only].value in [true, "true"]

  # The foundation line (FAB-704.8): the verdict once there is one, else what the option will do.
  defp foundation_text(%{foundation_verdict: %{passed?: true}, then: then}) when is_map(then),
    do: "foundation passed, continuing with #{long_run(then)}"

  defp foundation_text(%{foundation_verdict: %{passed?: true}} = autopilot),
    do: "foundation passed, continuing with #{long_run(autopilot)}"

  defp foundation_text(%{foundation_verdict: %{passed?: false, detail: detail}}),
    do: "foundation failed: #{detail}"

  defp foundation_text(%{enabled?: true, foundation_only?: true, then: then}) when is_map(then),
    do: "Foundation only: then continues with #{long_run(then)}"

  defp foundation_text(%{enabled?: true, foundation_only?: true}),
    do: "Foundation only: stops when the foundation layer is finished"

  defp foundation_text(_autopilot), do: nil

  defp long_run(%{spend_cap: cap, max_rounds: rounds}),
    do: "US$ #{format(cap / 1)} / #{rounds} rounds"

  defp foundation_used(%{foundation_verdict: %{passed?: true, spent: spent, rounds: rounds}}),
    do: "foundation: US$ #{format(spent / 1)} in #{rounds} rounds"

  defp foundation_used(_autopilot), do: nil

  @impl true
  def render(assigns) do
    ~H"""
    <div id={"autopilot-#{@project_id}"} class="strip-cell">
      <div class="flex flex-wrap items-center gap-x-3 gap-y-1">
        <span class="font-semibold">Autopilot</span>
        <span id={"autopilot-status-#{@project_id}"} class={["run-state", status_class(@autopilot)]}>
          {status_text(@autopilot)}
        </span>
        <div
          id={"autopilot-capacity-#{@project_id}"}
          class="ml-auto flex flex-wrap items-center gap-3 note"
        >
          <span :if={@autopilot.capacity.text} id={"autopilot-capacity-text-#{@project_id}"}>
            {@autopilot.capacity.text}
          </span>
          <label class="flex items-center gap-2">
            <input
              type="checkbox"
              id={"autopilot-grow-back-#{@project_id}"}
              class="toggle toggle-xs"
              checked={@autopilot.capacity.grow_back?}
              phx-click="grow_back"
              phx-target={@myself}
            /> Grow back by itself
            <b id={"autopilot-grow-back-word-#{@project_id}"} class="toggle-word">
              {if @autopilot.capacity.grow_back?, do: "On", else: "Off"}
            </b>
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
      </div>

      <p
        :if={foundation_text(@autopilot)}
        id={"autopilot-foundation-#{@project_id}"}
        class="mt-2 text-sm text-base-content/70"
      >
        {foundation_text(@autopilot)}
        <span :if={foundation_used(@autopilot)} id={"autopilot-foundation-used-#{@project_id}"}>
          · {foundation_used(@autopilot)}
        </span>
      </p>

      <div :if={not @autopilot.enabled?} class="mt-3">
        <.form
          for={@form}
          id={"autopilot-form-#{@project_id}"}
          phx-submit="enable"
          phx-change="change"
          phx-target={@myself}
        >
          <.input
            field={@form[:spend_cap]}
            type="number"
            step="0.01"
            label="Spend cap (US$)"
          />
          <.input field={@form[:max_rounds]} type="number" label="Maximum rounds" />
          <.input
            field={@form[:foundation_only]}
            type="checkbox"
            label="Foundation only (stop after the foundation layer)"
          />
          <fieldset
            :if={then_open?(@form)}
            id={"autopilot-then-#{@project_id}"}
            class="mt-2 rounded border border-base-300 p-2"
          >
            <legend class="text-sm">Then continue with (empty: stop after the foundation)</legend>
            <.input
              field={@form[:then_spend_cap]}
              type="number"
              step="0.01"
              label="Spend cap of the long run (US$)"
            />
            <.input
              field={@form[:then_max_rounds]}
              type="number"
              label="Maximum rounds of the long run"
            />
          </fieldset>
          <button
            type="submit"
            id={"autopilot-enable-#{@project_id}"}
            class="btn btn-primary btn-sm mt-2"
          >
            Enable autopilot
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
