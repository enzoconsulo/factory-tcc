defmodule FactoryWeb.Components.Conception do
  @moduledoc """
  The approval gate of the conception flow (FAB-407.4) on the project page: while the project is
  `awaiting_approval` it shows `SUMMARY.md` and a thumbnail per style tile with its badge
  ("authored" or "inspired by <name>", FAB-407.20). The component decides nothing: the gate
  lives in `Factory.Conception`.

  ## Choose, see the refined screen, then approve (FAB-407.21)

  Each preview has a "Choose" button: `Factory.Conception.choose_direction/2` refines that tile
  once in the strong model, in `start_async/3` (a real call takes minutes), while the panel says
  "refining…" and the buttons wait disabled. Then the final screen shows beside the original,
  with "Approve" (`Factory.Conception.approve/2` on the choice, then
  `{:conception_approved, project}` to the page so it drops the panel) and "Choose another"
  (back to the gallery). A refine that failed shows its sentence and the original alone, and
  "Approve" still approves it. A choice on disk (`Factory.Conception.chosen/1`) opens the panel
  on the final screen. A conception with no tiles keeps the single "Approve" button.

  The thumbnails are read from disk and inlined as data URIs, so no route has to serve files
  from the project directory. Under the final screen, "All screens" shows the sketch of every
  screen of the product (`Factory.Conception.Screens`, FAB-407.32), each opened in motion in a
  native popover with a sandboxed iframe, no script. While a choice runs, the panel says what it
  is doing (`:on_progress`). A tile whose preview could not be rendered (no browser on the
  machine) shows a placeholder, and the buttons still work.

  Below the gallery, a selector with `Factory.DesignLibrary.catalog/0` asks for one more
  direction in the chosen style: `Factory.Conception.add_direction/3` runs in `start_async/3`,
  the form waits disabled, and a refusal shows its sentence.

  Expects `:id` and `:project` in the `<.live_component>` assigns.
  """

  use FactoryWeb, :live_component

  alias Factory.Conception
  alias Factory.Conception.Screens
  alias Factory.Conception.Surface
  alias Factory.DesignLibrary

  @impl true
  def update(%{stage: stage}, socket), do: {:ok, assign(socket, stage: stage)}

  def update(%{project: project} = assigns, socket) do
    {:ok,
     socket
     |> assign(assigns)
     |> assign_new(:error, fn -> nil end)
     |> assign_new(:adding, fn -> nil end)
     |> assign_new(:add_error, fn -> nil end)
     |> assign_new(:sketching, fn -> false end)
     |> assign_new(:refining, fn -> nil end)
     |> assign_new(:choose_error, fn -> nil end)
     |> assign_new(:stage, fn -> nil end)
     |> assign_new(:browsing, fn -> false end)
     |> assign_new(:catalog, &catalog/0)
     |> assign(
       summary: Conception.summary(project),
       tiles: load_tiles(project),
       choice: load_choice(project)
     )}
  end

  defp load_tiles(project) do
    project
    |> Conception.tiles()
    |> Enum.map(fn tile ->
      %{number: tile.number, image: data_uri(tile.png), badge: badge(tile)}
    end)
  end

  # The choice on disk, with the original's thumbnail and the final screen's.
  defp load_choice(project) do
    case Conception.chosen(project) do
      nil ->
        nil

      choice ->
        original = Enum.find(Conception.tiles(project), &(&1.number == choice.tile))

        Map.merge(choice, %{
          original: data_uri(original && original.png),
          final: data_uri(choice.png),
          screens: load_screens(project)
        })
    end
  end

  defp load_screens(project) do
    for screen <- Screens.list(project) do
      {width, height} = project |> Conception.surface() |> Surface.frame()

      %{
        id: screen.id,
        title: screen.title,
        purpose: screen.purpose,
        image: data_uri(screen.png),
        sketch: screen.html && screen.html |> File.read!() |> inline_photos(project),
        size: "width: #{width}px; height: #{height}px"
      }
    end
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

  # A `srcdoc` has no folder: the sketch's `../photos/<file>` go in as data URIs (FAB-407.34).
  defp inline_photos(html, project) do
    dir = Conception.photos_dir(project)

    Regex.replace(~r{\.\./photos/([A-Za-z0-9._-]+)}, html, fn whole, file ->
      case File.read(Path.join(dir, file)) do
        {:ok, bytes} -> "data:#{MIME.from_path(file)};base64," <> Base.encode64(bytes)
        {:error, _} -> whole
      end
    end)
  end

  @impl true
  def handle_event("approve", %{"tile" => tile}, socket) do
    case Integer.parse(tile) do
      {number, ""} -> approve(socket, tile: number)
      _ -> {:noreply, assign(socket, error: "that tile does not exist")}
    end
  end

  def handle_event("approve_choice", _params, socket), do: approve(socket, [])

  def handle_event("choose", %{"tile" => tile}, socket) do
    case {socket.assigns.refining, Integer.parse(tile)} do
      {nil, {number, ""}} ->
        %{project: project, id: id} = socket.assigns
        page = self()
        tell = &send_update(page, __MODULE__, id: id, stage: &1)

        {:noreply,
         socket
         |> assign(refining: number, choose_error: nil, error: nil, stage: nil)
         |> start_async(:choose, fn ->
           Conception.choose_direction(project, tile: number, on_progress: tell)
         end)}

      _busy_or_unknown ->
        {:noreply, socket}
    end
  end

  def handle_event("choose_another", _params, socket),
    do: {:noreply, assign(socket, browsing: true, error: nil)}

  # The screens that did not come are drawn again; a sketch already on disk is kept.
  def handle_event("sketch_screens", _params, %{assigns: %{sketching: true}} = socket),
    do: {:noreply, socket}

  def handle_event("sketch_screens", _params, socket) do
    %{project: project, id: id} = socket.assigns
    page = self()
    tell = &send_update(page, __MODULE__, id: id, stage: &1)

    {:noreply,
     socket
     |> assign(sketching: true, stage: nil)
     |> start_async(:sketch_screens, fn -> Screens.sketch(project, on_progress: tell) end)}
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
  def handle_async(:choose, {:ok, {:ok, _choice}}, socket) do
    {:noreply,
     assign(socket,
       refining: nil,
       browsing: false,
       choice: load_choice(socket.assigns.project)
     )}
  end

  def handle_async(:choose, {:ok, {:error, sentence}}, socket) do
    {:noreply, assign(socket, refining: nil, choose_error: sentence)}
  end

  def handle_async(:choose, {:exit, _reason}, socket) do
    {:noreply,
     assign(socket,
       refining: nil,
       choose_error: "the refine stopped before it finished; choose the tile again"
     )}
  end

  # Success or not, the outcome is on disk (`screens_error` of the choice).
  def handle_async(:sketch_screens, _result, socket) do
    {:noreply,
     assign(socket, sketching: false, stage: nil, choice: load_choice(socket.assigns.project))}
  end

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

  defp approve(socket, opts) do
    case Conception.approve(socket.assigns.project, opts) do
      {:ok, project} ->
        send(self(), {:conception_approved, project})
        {:noreply, assign(socket, error: nil)}

      {:error, reason} ->
        {:noreply, assign(socket, error: "approval refused: " <> approval_problem(reason))}
    end
  end

  defp approval_problem({:not_awaiting_approval, state}),
    do: "the conception is no longer awaiting approval (it is #{state})"

  defp approval_problem({:unknown_tile, number}), do: "there is no style tile #{number}"

  defp approval_problem({:not_the_chosen_tile, number}),
    do: "tile #{number} is the chosen one; choose another tile first"

  defp approval_problem(_other), do: "the approval could not be recorded"

  @impl true
  def render(assigns) do
    ~H"""
    <section id={@id} class="conception">
      <h2>Choose the visual direction</h2>
      <p class="conception-lead">
        Planning starts when you approve. Pick a direction: it is refined into the final screen and its design contract, then you approve it.
      </p>

      <div :if={@summary} id={"#{@id}-summary"} class="conception-summary" phx-no-format>{headed(@summary)}</div>
      <p :if={is_nil(@summary)} id={"#{@id}-no-summary"} class="conception-lead">
        No summary was written for this conception.
      </p>

      <div
        :if={@choice && !@browsing && is_nil(@refining)}
        id={"#{@id}-final"}
        class="mt-4 flex flex-col gap-3"
      >
        <span class="text-sm font-semibold">
          Tile {@choice.tile}{if @choice.refined, do: ", refined", else: ""}
        </span>
        <div class="grid grid-cols-1 gap-4 md:grid-cols-2">
          <figure class="flex flex-col gap-1">
            <img
              :if={@choice.original}
              src={@choice.original}
              alt={"Style tile #{@choice.tile}"}
              class="rounded border border-base-300"
            />
            <div :if={is_nil(@choice.original)} class={placeholder()}>Preview not captured</div>
            <figcaption class="text-xs text-base-content/70">The tile you chose</figcaption>
          </figure>
          <figure :if={@choice.refined} id={"#{@id}-final-screen"} class="flex flex-col gap-1">
            <img
              :if={@choice.final}
              src={@choice.final}
              alt="Final screen"
              class="rounded border border-base-300"
            />
            <div :if={is_nil(@choice.final)} class={placeholder()}>Preview not captured</div>
            <figcaption class="text-xs text-base-content/70">
              The final screen; its design contract is in _management/DESIGN.md
            </figcaption>
          </figure>
        </div>
        <p
          :if={@choice.refined && @choice.error}
          id={"#{@id}-final-note"}
          class="text-xs text-base-content/70"
        >
          {@choice.error}
        </p>
        <p :if={!@choice.refined} id={"#{@id}-refine-error"} class="text-sm text-error">
          {@choice.error}
        </p>
        <p
          :if={@choice.screens_error}
          id={"#{@id}-screens-error"}
          class="text-xs text-base-content/70"
        >
          {@choice.screens_error}
        </p>
        <button
          :if={@choice.screens_error}
          type="button"
          id={"#{@id}-sketch-screens"}
          class="btn btn-sm"
          phx-click="sketch_screens"
          phx-target={@myself}
          disabled={@sketching}
        >
          {if @sketching, do: @stage || "Drawing the screens...", else: "Draw the missing screens"}
        </button>
        <div :if={@choice.screens != []} id={"#{@id}-screens"}>
          <span class="text-sm font-semibold">All screens</span>
          <div class="tile-grid">
            <div :for={screen <- @choice.screens} id={"#{@id}-screen-#{screen.id}"} class="tile-card">
              <div class="tile-frame">
                <img :if={screen.image} src={screen.image} alt={"Sketch of #{screen.title}"} />
                <span :if={is_nil(screen.image)}>
                  {if screen.sketch, do: "Preview not captured", else: "No sketch"}
                </span>
              </div>
              <div class="tile-body">
                <div>
                  <h3>{screen.title}</h3>
                  <span class="tile-kind">{screen.purpose}</span>
                </div>
                <button
                  :if={screen.sketch}
                  type="button"
                  aria-label={"Open #{screen.title}"}
                  class="btn btn-sm"
                  popovertarget={"#{@id}-sketch-#{screen.id}"}
                >
                  Open
                </button>
              </div>
              <dialog
                :if={screen.sketch}
                id={"#{@id}-sketch-#{screen.id}"}
                popover
                aria-label={screen.title}
                class="m-auto max-h-full max-w-full overflow-auto rounded border border-base-300 bg-base-100 p-2"
              >
                <button
                  type="button"
                  class="btn btn-sm"
                  popovertarget={"#{@id}-sketch-#{screen.id}"}
                  popovertargetaction="hide"
                >
                  Close
                </button>
                <iframe
                  sandbox
                  srcdoc={screen.sketch}
                  title={screen.title}
                  loading="lazy"
                  class="mt-2 block max-w-full"
                  style={screen.size}
                ></iframe>
              </dialog>
            </div>
          </div>
        </div>
        <div class="flex gap-2">
          <button
            type="button"
            id={"#{@id}-approve-chosen"}
            class="btn btn-primary btn-sm"
            phx-click="approve_choice"
            phx-target={@myself}
          >
            Approve
          </button>
          <button
            type="button"
            id={"#{@id}-choose-another"}
            class="btn btn-sm"
            phx-click="choose_another"
            phx-target={@myself}
          >
            Choose another
          </button>
        </div>
      </div>

      <div :if={is_nil(@choice) || @browsing || @refining}>
        <p :if={@refining} id={"#{@id}-refining"} class="mt-4 text-sm">
          Tile {@refining}: refining… the final screen and its design contract take a few minutes.
          <span :if={@stage} id={"#{@id}-stage"}>Now: {@stage}.</span>
        </p>
        <p :if={@choose_error} id={"#{@id}-choose-error"} class="mt-4 text-sm text-error">
          {@choose_error}
        </p>

        <div id={"#{@id}-tiles"} class="tile-grid">
          <div
            :for={tile <- @tiles}
            id={"#{@id}-tile-#{tile.number}"}
            class={["tile-card", @choice && @choice.tile == tile.number && "is-chosen"]}
          >
            <div class="tile-frame">
              <img :if={tile.image} src={tile.image} alt={"Style tile #{tile.number}"} />
              <span :if={is_nil(tile.image)}>Preview not captured</span>
            </div>
            <div class="tile-body">
              <div>
                <h3>Direction {tile.number}</h3>
                <span id={"#{@id}-badge-#{tile.number}"} class="tile-kind">{tile.badge}</span>
              </div>
              <button
                type="button"
                id={"#{@id}-choose-#{tile.number}"}
                aria-label={"Choose direction #{tile.number}"}
                class="btn btn-sm"
                phx-click="choose"
                phx-value-tile={tile.number}
                phx-target={@myself}
                disabled={@refining != nil}
              >
                {if @refining == tile.number, do: "Refining…", else: "Choose"}
              </button>
            </div>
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
      </div>

      <p :if={@error} id={"#{@id}-error"} class="mt-3 text-sm text-error">{@error}</p>
    </section>
    """
  end

  defp placeholder,
    do:
      "flex h-32 items-center justify-center rounded border border-dashed border-base-300 " <>
        "text-xs text-base-content/70"

  # The summary is escaped BEFORE its heading marks become headings: it is text of a model.
  defp headed(summary) do
    {:safe, escaped} = Phoenix.HTML.html_escape(summary)

    escaped
    |> IO.iodata_to_binary()
    |> String.replace(~r/^#+ +(.+)$/m, "<strong>\\1</strong>")
    |> Phoenix.HTML.raw()
  end
end
