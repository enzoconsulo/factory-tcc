defmodule FactoryWeb.NewProjectLive do
  @moduledoc """
  A form that creates a project through the same entry point as the command line,
  `Mix.Tasks.Factory.Plan.plan/3`.

  Planning runs in `start_async/3` because under the real provider it takes minutes; the page
  shows "Planning…" meanwhile without blocking the LiveView. Success navigates to the new
  project's page; an error shows the reason and keeps the form filled in.

  It does not enable the autopilot: that stays an explicit decision on the project page
  (`Components.Autopilot`), with both caps.
  """

  use FactoryWeb, :live_view

  alias Factory.Conception
  alias Mix.Tasks.Factory.Plan

  @name_regex ~r/^[a-z0-9]+(-[a-z0-9]+)*$/

  @impl true
  def mount(_params, _session, socket) do
    {:ok, assign(socket, form: empty_form(), error: nil, planning?: false, conceiving?: false)}
  end

  defp empty_form do
    to_form(%{"name" => "", "domain" => "software", "request" => ""}, as: :new_project)
  end

  # "Conceive first" (FAB-407.4): the same `Factory.Conception.run/3` as the command line, in a
  # task under `Factory.TaskSupervisor` so it outlives this page (a rerun resumes anyway). The
  # LiveView only waits for it asynchronously.
  @impl true
  def handle_event("create", %{"new_project" => params, "mode" => "conceive"}, socket) do
    case validate(params) do
      :ok ->
        %{"name" => name, "domain" => domain, "request" => request} = params
        domain = normalize_domain(domain)

        {:noreply,
         socket
         |> assign(error: nil, planning?: true, conceiving?: true)
         |> assign(form: to_form(params, as: :new_project))
         |> start_async(:conceive, fn -> conceive(request, name, domain) end)}

      {:error, reason} ->
        {:noreply, assign(socket, error: reason, form: to_form(params, as: :new_project))}
    end
  end

  def handle_event("create", %{"new_project" => params}, socket) do
    case validate(params) do
      :ok ->
        %{"name" => name, "domain" => domain, "request" => request} = params
        domain = normalize_domain(domain)

        {:noreply,
         socket
         |> assign(error: nil, planning?: true, form: to_form(params, as: :new_project))
         |> start_async(:plan, fn -> Plan.plan(request, name, domain: domain) end)}

      {:error, reason} ->
        {:noreply, assign(socket, error: reason, form: to_form(params, as: :new_project))}
    end
  end

  defp conceive(request, name, domain) do
    Factory.TaskSupervisor
    |> Task.Supervisor.async_nolink(fn -> Conception.run(request, name, domain: domain) end)
    |> Task.await(:infinity)
  end

  defp validate(%{"name" => name, "request" => request}) do
    cond do
      not Regex.match?(@name_regex, name) ->
        {:error, "name must be a slug: lowercase letters, digits and hyphens"}

      String.trim(request) == "" ->
        {:error, "request cannot be empty"}

      true ->
        :ok
    end
  end

  @impl true
  def handle_async(:conceive, {:ok, {:ok, report}}, socket) do
    {:noreply, push_navigate(socket, to: ~p"/board?project_id=#{report.project.id}")}
  end

  def handle_async(:conceive, {:ok, {:error, reason}}, socket) do
    {:noreply, assign(socket, error: readable(reason), planning?: false, conceiving?: false)}
  end

  def handle_async(:conceive, {:exit, reason}, socket) do
    {:noreply, assign(socket, error: readable(reason), planning?: false, conceiving?: false)}
  end

  def handle_async(:plan, {:ok, {:ok, report}}, socket) do
    {:noreply, push_navigate(socket, to: ~p"/board?project_id=#{report.project.id}")}
  end

  def handle_async(:plan, {:ok, {:error, reason}}, socket) do
    {:noreply, assign(socket, error: readable(reason), planning?: false)}
  end

  def handle_async(:plan, {:exit, reason}, socket) do
    {:noreply, assign(socket, error: readable(reason), planning?: false)}
  end

  defp readable({:domain_mismatch, stored, requested}),
    do:
      "this project already exists with domain #{stored}, different from the request (#{requested})"

  defp readable({step, {:provider, reason}}) when is_binary(step),
    do:
      "conception stopped at step #{step}: the provider failed: #{inspect(reason)} (run again to resume)"

  # Step E refused the roadmap even after the critic's repair; D was left out of `done`, so a
  # rerun asks the critic again (R-F10).
  defp readable({"E", reason}),
    do: Conception.refusal_summary(reason) <> "; run again to let the critic fix it"

  defp readable({:provider, reason}), do: "the provider failed: #{inspect(reason)}"
  defp readable(reason), do: inspect(reason)

  # A blank domain (the pre-filled field cleared by the user) means "not given": keep the
  # "software" default instead of persisting an empty string, which would route the project to
  # the generic track.
  defp normalize_domain(domain) do
    case String.trim(domain) do
      "" -> "software"
      _ -> domain
    end
  end

  @impl true
  def render(assigns) do
    ~H"""
    <Layouts.app flash={@flash}>
      <.header>
        New project
        <:subtitle>Describe the request; planning runs in the background.</:subtitle>
      </.header>

      <div class="new-project">
        <.form for={@form} id="new-project-form" phx-submit="create" class="flex flex-col gap-2">
          <.input
            field={@form[:name]}
            type="text"
            label="Name"
            placeholder="my-project"
            disabled={@planning?}
            required
          />
          <.input
            field={@form[:domain]}
            type="text"
            label="Domain"
            list="domain-suggestions"
            disabled={@planning?}
          />
          <datalist id="domain-suggestions">
            <option value="presentation" />
            <option value="document" />
            <option value="data" />
          </datalist>
          <.input
            field={@form[:request]}
            type="textarea"
            label="Request"
            rows="6"
            disabled={@planning?}
            required
          />

          <div class="mt-2 flex flex-wrap gap-3">
            <button
              type="submit"
              id="new-project-create"
              class="btn btn-primary"
              disabled={@planning?}
            >
              {if @planning? and not @conceiving?, do: "Planning…", else: "Create"}
            </button>
            <button
              type="submit"
              id="new-project-conceive"
              name="mode"
              value="conceive"
              class="btn btn-outline"
              disabled={@planning?}
            >
              {if @conceiving?, do: "Conceiving…", else: "Conceive first (with approval)"}
            </button>
          </div>

          <p :if={@error} id="new-project-error" class="callout-bad mt-3">
            <.icon name="hero-no-symbol" class="mt-0.5 size-5 shrink-0" />
            <span>{@error}</span>
          </p>
        </.form>

        <aside aria-labelledby="after-submit">
          <h2 id="after-submit" class="section-title">What happens next</h2>
          <ul class="next-list">
            <li>
              <.icon name="hero-play" class="mt-0.5 size-5 shrink-0" />
              <p>
                Create <em>Plans the roadmap and the tasks, then opens the board.</em>
              </p>
            </li>
            <li>
              <.icon name="hero-document-text" class="mt-0.5 size-5 shrink-0" />
              <p>
                Conceive first <em>Runs the design conception and waits for your approval.</em>
              </p>
            </li>
            <li>
              <.icon name="hero-pause-circle" class="mt-0.5 size-5 shrink-0" />
              <p>
                Autopilot <em>Stays off until you turn it on, with both caps.</em>
              </p>
            </li>
          </ul>
        </aside>
      </div>
    </Layouts.app>
    """
  end
end
