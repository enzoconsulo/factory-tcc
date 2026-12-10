defmodule FactoryWeb.Components.Console do
  @moduledoc """
  The two drawings of the console (FAB-702.10): the strip of activity (one bar per dispatch of the
  last hours, drawn on the server) and the feed of what happened, grouped by task.
  """

  use FactoryWeb, :html

  alias FactoryWeb.ConsoleLog

  @bars 72
  @slot 10
  @height 120

  @doc "The bars of the strip: `{x, y, height, class}`, plus the first and last clock."
  @spec bars([map()]) :: %{bars: [tuple()], from: DateTime.t(), to: DateTime.t(), longest: term()}
  def bars(items) do
    items = Enum.take(items, -@bars)
    seconds = Enum.map(items, &max(DateTime.diff(&1.finished_at, &1.started_at), 1))
    longest = Enum.max(seconds)

    bars =
      for {{item, d}, i} <- Enum.with_index(Enum.zip(items, seconds)) do
        height = round(12 + (@height - 16) * :math.sqrt(d / longest))
        {i * @slot + 2, @height - height, height, class(item)}
      end

    %{
      bars: bars,
      from: hd(items).started_at,
      to: List.last(items).finished_at,
      longest: longest
    }
  end

  defp class(%{passed?: false}), do: "back"
  defp class(%{role: role}), do: role

  attr :items, :list, required: true

  @doc "The strip."
  def strip(%{items: []} = assigns) do
    ~H"""
    <section id="strip" class="panel strip">
      <div class="top-line">
        <h2>Activity</h2>
      </div>
      <p class="note mt-3">
        No agent has finished a dispatch yet. The strip draws every one that does.
      </p>
    </section>
    """
  end

  def strip(assigns) do
    assigns = assign(assigns, bars(assigns.items))

    ~H"""
    <section id="strip" class="panel strip">
      <div class="top-line">
        <h2>Activity</h2>
        <p class="span">
          {length(@bars)} dispatches, {clock(@from)} to {clock(@to)}, the longest {mmss(@longest)}
        </p>
        <div class="key">
          <span class="builder"><i></i>Building</span>
          <span class="verifier"><i></i>Testing</span>
          <span class="reviewer"><i></i>In review</span>
          <span class="sent-back"><i class="cut"></i>Sent back</span>
        </div>
      </div>
      <svg
        viewBox={"0 0 #{length(@bars) * 10 + 2} 120"}
        preserveAspectRatio="none"
        role="img"
        aria-label="Activity of the agents over the last hours, one bar per dispatch"
      >
        <rect :for={{x, y, h, class} <- @bars} class={class} x={x} y={y} width="6" height={h} rx="3" />
      </svg>
    </section>
    """
  end

  defp clock(at), do: Calendar.strftime(ConsoleLog.local(at), "%H:%M")

  defp mmss(s),
    do: "#{div(s, 60)}:#{s |> rem(60) |> Integer.to_string() |> String.pad_leading(2, "0")}"

  @filters [{"all", "All"}, {"back", "Sent back"}, {"ok", "Approved"}]

  @doc "The lines of the feed that a filter lets through, grouped by consecutive task."
  @spec groups([map()], String.t()) :: [{{String.t(), String.t()}, [map()]}]
  def groups(lines, filter) do
    lines
    |> Enum.filter(&(filter == "all" or Atom.to_string(&1.kind) == filter))
    |> Enum.chunk_by(&{&1.project, &1.code})
    |> Enum.map(&{{hd(&1).project, hd(&1).code}, &1})
  end

  attr :lines, :list, required: true
  attr :filter, :string, required: true

  @doc "The feed with its filter."
  def feed(assigns) do
    assigns = assign(assigns, groups: groups(assigns.lines, assigns.filter), filters: @filters)

    ~H"""
    <section id="events" class="feed">
      <div class="views">
        <h2 class="section-title">What happened</h2>
        <nav class="pills" aria-label="Filter the events">
          <button
            :for={{key, label} <- @filters}
            type="button"
            phx-click="filter"
            phx-value-filter={key}
            aria-pressed={to_string(key == @filter)}
            aria-current={key == @filter && "page"}
          >
            {label}
          </button>
        </nav>
      </div>
      <p :if={@groups == []} id="event-log-empty" class="empty">
        {if @filter == "all",
          do: "No event yet. The log fills as agents work on tasks.",
          else: "No event of this kind yet."}
      </p>
      <div :if={@groups != []} id="event-log" class="groups" aria-live="polite">
        <article :for={{{project, code}, lines} <- @groups} class="group panel">
          <header>
            <b>{code}</b>
            <span>{hd(lines).title}</span>
            <small>{project}</small>
          </header>
          <ul>
            <li :for={line <- lines} class={line.kind}>
              <.icon name={mark(line.kind)} class="size-[18px]" />
              <span>
                {line.phrase}
                <small>{line.role}{if line.model, do: ", #{line.model}"}</small>
              </span>
              <em>{if cost(line), do: "US$ #{cost(line)}"}</em>
              <time>{Calendar.strftime(ConsoleLog.local(line.at), "%H:%M:%S")}</time>
            </li>
          </ul>
        </article>
      </div>
    </section>
    """
  end

  defp mark(:back), do: "hero-arrow-uturn-left"
  defp mark(:ok), do: "hero-check-circle"
  defp mark(_kind), do: "hero-arrow-right"

  defp cost(%{cost: cost}) when not is_nil(cost) do
    if Decimal.gt?(cost, 0), do: cost |> Decimal.round(2) |> Decimal.to_string(:normal)
  end

  defp cost(_line), do: nil
end
