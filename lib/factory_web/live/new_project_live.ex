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
    to_form(%{"name" => "", "domain" => "software", "request" => "", "pictures" => "auto"},
      as: :new_project
    )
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
        pictures = params["pictures"]

        {:noreply,
         socket
         |> assign(error: nil, planning?: true, conceiving?: true)
         |> assign(form: to_form(params, as: :new_project))
         |> start_async(:conceive, fn -> conceive(request, name, domain, pictures) end)}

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

  defp conceive(request, name, domain, pictures) do
    Factory.TaskSupervisor
    |> Task.Supervisor.async_nolink(fn ->
      Conception.run(request, name, domain: domain, pictures: pictures)
    end)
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

  # The road of every project: {icon, tone, step, what happens}.
  @road [
    {"hero-light-bulb", "pale", "Conceive",
     "The request becomes a written concept, with the rules of the project."},
    {"hero-swatch", "pale", "Choose the look",
     "Directions to see; you pick one before anything is built."},
    {"hero-map", "pale", "Plan",
     "The roadmap and the tasks, ordered, each with how it will be checked."},
    {"hero-pencil", "build", "Build",
     "An agent takes one task and writes the code, then commits it."},
    {"hero-beaker", "test", "Test",
     "The checks of the task run for real. A failure goes back to the builder."},
    {"hero-eye", "review", "Review", "A second agent reads the change against what was asked."},
    {"hero-flag", "done", "Deliver",
     "Every task done: the project is finished and the page says so."}
  ]

  @impl true
  def render(assigns) do
    assigns = assign(assigns, road: @road)

    ~H"""
    <Layouts.app flash={@flash}>
      <section class="hero">
        <div>
          <h1 id="situation">New project</h1>
          <p class="hero-sub">Describe what you want. Planning runs in the background.</p>
        </div>
      </section>

      <div class="new-project">
        <.form
          for={@form}
          id="new-project-form"
          phx-submit="create"
          class="panel pad flex flex-col gap-2"
        >
          <.input
            field={@form[:request]}
            type="textarea"
            label="What should it be?"
            rows="9"
            placeholder="A small expense tracker for two people: add a spend in three taps, see the month by category, share it with a link."
            disabled={@planning?}
            required
          />
          <div class="pair">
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
          </div>
          <.input
            field={@form[:pictures]}
            type="select"
            label="Real photos"
            options={[
              {"The planner decides", "auto"},
              {"Yes, free photos from the web", "photos"},
              {"No photos: drawings and icons", "drawings"}
            ]}
            disabled={@planning?}
          />
          <datalist id="domain-suggestions">
            <option value="presentation" />
            <option value="document" />
            <option value="data" />
          </datalist>

          <div class="mt-2 flex flex-wrap gap-3">
            <button
              type="submit"
              id="new-project-conceive"
              name="mode"
              value="conceive"
              class="btn btn-primary"
              disabled={@planning?}
            >
              {if @conceiving?, do: "Conceiving…", else: "Conceive first (with approval)"}
            </button>
            <button type="submit" id="new-project-create" class="btn" disabled={@planning?}>
              {if @planning? and not @conceiving?, do: "Planning…", else: "Create"}
            </button>
          </div>

          <p :if={@error} id="new-project-error" class="callout-bad mt-3">
            <.icon name="hero-no-symbol" class="mt-0.5 size-5 shrink-0" />
            <span>{@error}</span>
          </p>
        </.form>

        <aside aria-labelledby="after-submit" class="road">
          <h2 id="after-submit">The road of the project</h2>
          <p class="note">
            Conceive first walks all seven steps. Create starts at the plan.
          </p>
          <ol>
            <li :for={{{icon, tone, step, text}, i} <- Enum.with_index(@road)} style={"--i:#{i}"}>
              <span class={["dot", tone]}><.icon name={icon} class="size-5" /></span>
              <div>
                <b>{step}</b>
                <p>{text}</p>
              </div>
            </li>
          </ol>
        </aside>
      </div>
    </Layouts.app>
    """
  end
end
