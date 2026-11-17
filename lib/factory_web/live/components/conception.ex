defmodule FactoryWeb.Components.Conception do
  @moduledoc """
  The approval gate of the conception flow (FAB-407.4) on the project page: while the project is
  `awaiting_approval` it shows `SUMMARY.md`, a thumbnail per style tile with its badge
  ("authored" or "inspired by <name>", FAB-407.20) and one "Approve" button per tile. The button calls `Factory.Conception.approve/2` with that tile and tells the
  page (`{:conception_approved, project}`) so it can drop the panel. The component decides
  nothing: the gate lives in `Factory.Conception`.

  The thumbnails are read from disk and inlined as data URIs, so no route has to serve files
  from the project directory. A tile whose preview could not be rendered (no browser on the
  machine) shows a placeholder, and the button still works.

  Below the gallery, a selector with `Factory.DesignLibrary.catalog/0` asks for one more
  direction in the chosen style: `Factory.Conception.add_direction/3` runs in `start_async/3`
  (a real call takes minutes), the form waits disabled, and a refusal shows its sentence.

  Expects `:id` and `:project` in the `<.live_component>` assigns.
  """

  use FactoryWeb, :live_component

  alias Factory.Conception
  alias Factory.DesignLibrary

  @impl true
  def update(%{project: project} = assigns, socket) do
    {:ok,
     socket
     |> assign(assigns)
     |> assign_new(:error, fn -> nil end)
     |> assign_new(:adding, fn -> nil end)
     |> assign_new(:add_error, fn -> nil end)
     |> assign_new(:catalog, &catalog/0)
     |> assign(summary: Conception.summary(project), tiles: load_tiles(project))}
  end

  defp load_tiles(project) do
    project
    |> Conception.tiles()
    |> Enum.map(fn tile ->
      %{number: tile.number, image: data_uri(tile.png), badge: badge(tile)}
    end)
  end

  defp badge(%{kind: :preset, name: name}), do: "inspired by #{name}"
  defp badge(_authored), do: "authored"

  # The options of the selector, design languages first, then the styles.
  defp catalog do
    entries = DesignLibrary.catalog()

    [
      {"Design languages", for({id, name, :language} <- entries, do: {name, id})},
      {"Styles", for({id, name, :style} <- entries, do: {name, id})}
    ]
  end

  defp data_uri(nil), do: nil
  defp data_uri(path), do: "data:image/png;base64," <> Base.encode64(File.read!(path))

  @impl true
  def handle_event("approve", %{"tile" => tile}, socket) do
    case Integer.parse(tile) do
      {number, ""} -> approve(socket, number)
      _ -> {:noreply, assign(socket, error: "unknown tile")}
    end
  end

  def handle_event("add_direction", %{"preset" => preset}, socket) do
    if socket.assigns.adding do
      {:noreply, socket}
    else
      project = socket.assigns.project

      {:noreply,
       socket
       |> assign(adding: preset, add_error: nil)
       |> start_async(:add_direction, fn -> Conception.add_direction(project, preset) end)}
    end
  end

  @impl true
  def handle_async(:add_direction, {:ok, {:ok, _tile}}, socket) do
    {:noreply, assign(socket, adding: nil, tiles: load_tiles(socket.assigns.project))}
  end

  def handle_async(:add_direction, {:ok, {:error, sentence}}, socket) do
    {:noreply, assign(socket, adding: nil, add_error: sentence)}
  end

  def handle_async(:add_direction, {:exit, _reason}, socket) do
    {:noreply,
     assign(socket, adding: nil, add_error: "the new direction stopped before it was drawn")}
  end

  defp approve(socket, number) do
    case Conception.approve(socket.assigns.project, tile: number) do
      {:ok, project} ->
        send(self(), {:conception_approved, project})
        {:noreply, assign(socket, error: nil)}

      {:error, reason} ->
        {:noreply, assign(socket, error: "approval refused: #{inspect(reason)}")}
    end
  end

  @impl true
  def render(assigns) do
    ~H"""
    <div id={@id} class="rounded border border-warning/60 p-4">
      <div class="flex items-center justify-between">
        <span class="font-semibold">Conception awaiting your approval</span>
        <span class="badge badge-warning">awaiting approval</span>
      </div>

      <div :if={@summary} id={"#{@id}-summary"} class="mt-3 whitespace-pre-wrap text-sm">
        {@summary}
      </div>
      <p :if={is_nil(@summary)} id={"#{@id}-no-summary"} class="mt-3 text-sm text-base-content/70">
        No summary was written for this conception.
      </p>

      <div id={"#{@id}-tiles"} class="mt-4 grid grid-cols-1 gap-4 md:grid-cols-3">
        <div :for={tile <- @tiles} id={"#{@id}-tile-#{tile.number}"} class="flex flex-col gap-2">
          <img
            :if={tile.image}
            src={tile.image}
            alt={"Style tile #{tile.number}"}
            class="rounded border border-base-300"
          />
          <div
            :if={is_nil(tile.image)}
            class="flex h-32 items-center justify-center rounded border border-dashed border-base-300 text-xs text-base-content/70"
          >
            Preview not captured
          </div>
          <span id={"#{@id}-badge-#{tile.number}"} class="badge badge-ghost badge-sm">
            {tile.badge}
          </span>
          <button
            type="button"
            id={"#{@id}-approve-#{tile.number}"}
            class="btn btn-primary btn-sm"
            phx-click="approve"
            phx-value-tile={tile.number}
            phx-target={@myself}
          >
            Approve tile {tile.number}
          </button>
        </div>
      </div>

      <div :if={@tiles == []} class="mt-4">
        <button
          type="button"
          id={"#{@id}-approve-default"}
          class="btn btn-primary btn-sm"
          phx-click="approve"
          phx-value-tile="1"
          phx-target={@myself}
        >
          Approve
        </button>
      </div>

      <form
        id={"#{@id}-add"}
        class="mt-4 flex flex-wrap items-end gap-2"
        phx-submit="add_direction"
        phx-target={@myself}
      >
        <label for={"#{@id}-preset"} class="text-sm">See it in the style of</label>
        <select
          id={"#{@id}-preset"}
          name="preset"
          class="select select-bordered select-sm"
          disabled={@adding != nil}
        >
          <optgroup :for={{group, options} <- @catalog} label={group}>
            <option :for={{name, id} <- options} value={id}>{name}</option>
          </optgroup>
        </select>
        <button
          type="submit"
          id={"#{@id}-add-button"}
          class="btn btn-sm"
          disabled={@adding != nil}
        >
          {if @adding, do: "Drawing the new direction...", else: "Add this direction"}
        </button>
      </form>
      <p :if={@add_error} id={"#{@id}-add-error"} class="mt-2 text-sm text-error">{@add_error}</p>

      <p :if={@error} id={"#{@id}-error"} class="mt-3 text-sm text-error">{@error}</p>
    </div>
    """
  end
end
