defmodule FactoryWeb.Layouts do
  @moduledoc """
  This module holds layouts and related functionality
  used by your application.
  """
  use FactoryWeb, :html

  # Embed all files in layouts/* within this module.
  # The default root.html.heex file contains the HTML
  # skeleton of your application, namely HTML headers
  # and other static content.
  embed_templates "layouts/*"

  @doc """
  Renders your app layout.

  This function is typically invoked from every template,
  and it often contains your application menu, sidebar,
  or similar.

  ## Examples

      <Layouts.app flash={@flash}>
        <h1>Content</h1>
      </Layouts.app>

  """
  attr :flash, :map, required: true, doc: "the map of flash messages"

  attr :current_scope, :map,
    default: nil,
    doc: "the current [scope](https://phoenix.hexdocs.pm/scopes.html)"

  attr :project, :string, default: nil, doc: "the name of the project the page is about"

  slot :inner_block, required: true

  def app(assigns) do
    ~H"""
    <div class="wrap">
      <header class="top">
        <.link navigate={~p"/board"} class="brand">
          <svg viewBox="0 0 30 30" aria-hidden="true">
            <defs>
              <linearGradient id="brand-line" x1="0" x2="1">
                <stop class="stop-build" /><stop offset=".55" class="stop-review" />
                <stop offset="1" class="stop-test" />
              </linearGradient>
            </defs>
            <path d="M4 22c8 0 6-14 13-14h9M4 22h22" stroke="url(#brand-line)" />
          </svg>
          <span>Factory</span>
        </.link>

        <nav aria-label="Main" class="pills">
          <.link navigate={~p"/board"} data-nav-href={if !@project, do: "/board"}>Projects</.link>
          <span :if={@project} class="here" aria-current="page">{@project}</span>
          <.link navigate={~p"/console"} data-nav-href="/console">Console</.link>
        </nav>

        <span id="data-source" class="source">
          {if Factory.Provider.configured() == Factory.Provider.Fake,
            do: "Local simulation",
            else: "Live run"}
        </span>
        <.link navigate={~p"/projects/new"} id="new-project-link" class="btn">New project</.link>
      </header>

      <main>
        {render_slot(@inner_block)}
      </main>
    </div>
    <.flash_group flash={@flash} />
    """
  end

  @doc """
  Shows the flash group with standard titles and content.

  ## Examples

      <.flash_group flash={@flash} />
  """
  attr :flash, :map, required: true, doc: "the map of flash messages"
  attr :id, :string, default: "flash-group", doc: "the optional id of flash container"

  def flash_group(assigns) do
    ~H"""
    <div id={@id} aria-live="polite">
      <.flash kind={:info} flash={@flash} />
      <.flash kind={:error} flash={@flash} />
      <.flash
        id="client-error"
        kind={:error}
        title="We can't find the internet"
        phx-disconnected={
          show(".phx-client-error #client-error")
          |> JS.remove_attribute("hidden", to: ".phx-client-error #client-error")
        }
        phx-connected={hide("#client-error") |> JS.set_attribute({"hidden", ""})}
        hidden
      >
        Attempting to reconnect
        <.icon name="hero-arrow-path" class="ml-1 size-3 motion-safe:animate-spin" />
      </.flash>

      <.flash
        id="server-error"
        kind={:error}
        title="Something went wrong!"
        phx-disconnected={
          show(".phx-server-error #server-error")
          |> JS.remove_attribute("hidden", to: ".phx-server-error #server-error")
        }
        phx-connected={hide("#server-error") |> JS.set_attribute({"hidden", ""})}
        hidden
      >
        Attempting to reconnect
        <.icon name="hero-arrow-path" class="ml-1 size-3 motion-safe:animate-spin" />
      </.flash>
    </div>
    """
  end
end
