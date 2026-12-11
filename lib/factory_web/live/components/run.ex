defmodule FactoryWeb.Components.Run do
  @moduledoc """
  The Run view of a project (FAB-702.9): the timeline of the agents, the grid of tasks, the spend
  and the latest events, drawn from `Factory.Tasks.History`.

  The server renders everything but the tape. `assets/js/run_timeline.js` draws the tape from the
  `data-run` of the root (the state when the view opened) and from the "run" events pushed after,
  so a reload never sends the whole history again. `payload/2` builds both.
  """

  use FactoryWeb, :html

  alias FactoryWeb.ConsoleLog

  @roles ~w(builder verifier reviewer)
  @icons %{"builder" => "hero-pencil", "verifier" => "hero-beaker", "reviewer" => "hero-eye"}
  @working %{"builder" => "Building", "verifier" => "Testing", "reviewer" => "In review"}

  # How many points the spend curve keeps: more would be under one pixel each.
  @curve_points 150

  @doc "The entries with a place in time: what the tape draws."
  @spec timed([map()]) :: [map()]
  def timed(entries), do: Enum.filter(entries, &(&1.role in @roles and &1.started_at))

  @doc """
  What the tape needs, as a map ready for JSON: the machine's clock, the dispatches newer than
  `after_id` and the ones in flight.
  """
  @spec payload(map(), integer()) :: map()
  def payload(run, after_id \\ 0) do
    now = DateTime.utc_now()
    entries = for entry <- timed(run.recent), entry.id > after_id, do: entry

    %{
      now: seconds(now),
      offset: NaiveDateTime.diff(ConsoleLog.local(now), DateTime.to_naive(now)),
      live: Enum.map(run.live, &item/1),
      items: Enum.map(entries, &item/1),
      tasks: Map.new(run.live ++ entries, &{&1.task_id, [&1.code, &1.title]})
    }
  end

  @doc "The newest dispatch of the history, `0` without one."
  @spec last_id(map()) :: integer()
  def last_id(%{recent: []}), do: 0
  def last_id(%{recent: recent}), do: List.last(recent).id

  defp item(entry) do
    %{
      id: entry.id || "live-#{entry.task_id}-#{entry.role}",
      task: entry.task_id,
      role: entry.role,
      model: model(entry.model),
      start: seconds(entry.started_at),
      finish: entry.finished_at && seconds(entry.finished_at),
      passed: entry.passed?,
      cost: to_float(entry.cost_usd)
    }
  end

  defp seconds(at), do: DateTime.to_unix(at, :millisecond) / 1000

  defp to_float(%Decimal{} = value), do: Decimal.to_float(value)
  defp to_float(value), do: value

  # "none" is the verification done by code: no model ran.
  defp model(model) when model in [nil, "none"], do: nil
  defp model(model), do: model

  attr :project, :map, required: true
  attr :run, :map, required: true
  attr :columns, :list, required: true
  attr :cost, Decimal, required: true
  attr :cap, :any, required: true

  @doc "The whole view."
  def view(assigns) do
    assigns =
      assign(assigns,
        timed: timed(assigns.run.recent),
        live?: assigns.run.live != [],
        finished?: finished?(assigns.columns)
      )

    ~H"""
    <div id="run" class="rise" phx-hook="RunTimeline" data-run={@run.seed}>
      <section class="panel run" aria-label="Timeline">
        <div class="replay-bar" id="replay-bar" phx-update="ignore"></div>
        <div class="top-line">
          <h2>
            {@project.name}{cond do
              @live? -> ", live"
              @timed == [] -> ""
              true -> ", last active #{day(List.last(@timed).finished_at)}"
            end}
          </h2>
          <div class="key">
            <span class="builder"><i></i>Building</span>
            <span class="verifier"><i></i>Testing</span>
            <span class="reviewer"><i></i>In review</span>
            <span class="sent-back"><i class="cut"></i>Sent back</span>
          </div>
          <button
            :if={not @live? and @timed != []}
            type="button"
            id="replay"
            class={["btn replay-button", @finished? && "btn-primary"]}
            data-replay-toggle
          >
            <.icon name="hero-play-solid" class="size-4" /><span>Replay</span>
          </button>
        </div>

        <div :if={@timed == [] and not @live?} id="run-empty" class="lanes ghost">
          <i
            :for={{role, left, top, width} <- ghosts()}
            class={role}
            style={"left:#{left}%;top:#{top}px;width:#{width}%"}
          ></i>
          <p>
            <b>No agent has run yet</b>
            Start the autopilot, and every attempt shows up here as it happens.
          </p>
        </div>
        <div :if={@timed != [] or @live?} class="lanes" id="lanes" phx-update="ignore">
          <div class="names" data-names></div>
          <div class="field" data-field>
            <div data-ticks></div>
            <div data-lanes></div>
            <div class="after" data-after></div>
            <div class="tape" data-tape></div>
            <div class="nowl" data-now></div>
          </div>
        </div>

        <div class="agents" id="agents-now" data-now>
          <.agent :for={entry <- shown(@run.live, @timed)} entry={entry} />
        </div>
        <div class="agents" id="agents-replay" data-replay phx-update="ignore" aria-hidden="true">
        </div>
      </section>

      <div class="lower rise">
        <.tasks columns={@columns} live={@run.live} />
        <.spend recent={@run.recent} cost={@cost} cap={@cap} />
        <.latest timed={@timed} />
      </div>
    </div>
    """
  end

  # Every task that counts is done.
  defp finished?(columns) do
    tasks = for {state, tasks} <- columns, state != :cancelled, task <- tasks, do: task
    tasks != [] and Enum.all?(tasks, &(&1.status == :done))
  end

  # The bars of the empty state: role, left %, top px, width %.
  defp ghosts,
    do: [
      {"builder", 6, 43, 17},
      {"verifier", 23.5, 43, 6},
      {"reviewer", 30, 43, 3},
      {"builder", 24, 77, 20},
      {"verifier", 44.5, 77, 7},
      {"builder", 38, 213, 24},
      {"verifier", 62.5, 213, 8},
      {"reviewer", 71, 213, 4},
      {"builder", 60, 247, 21}
    ]

  # Four cards: who works now, or else the last ones that did. A free slot only shows while the
  # others work.
  defp shown([], timed), do: timed |> Enum.take(-4) |> Enum.reverse()

  defp shown(live, _timed) do
    cards = Enum.take(live, 4)
    cards ++ List.duplicate(nil, 4 - length(cards))
  end

  attr :entry, :map, required: true

  defp agent(%{entry: nil} = assigns) do
    ~H"""
    <div class="agent idle">
      <div class="r">Free slot</div>
      <p>Waiting for a ready task</p>
      <small>&nbsp;</small>
    </div>
    """
  end

  defp agent(assigns) do
    ~H"""
    <div class={["agent", @entry.role]}>
      <div class="r">
        <.icon name={icon_of(@entry.role)} class="size-[18px]" /><span>{word(@entry)}</span><.clock entry={
          @entry
        } />
      </div>
      <p>{@entry.title}</p>
      <small>{@entry.code}, {detail(@entry)}</small>
    </div>
    """
  end

  attr :entries, :list, required: true
  attr :live?, :boolean, required: true

  @doc "The same agents as a list, for the Flow view."
  def working(assigns) do
    ~H"""
    <section class="panel pad">
      <h2>{if @live?, do: "Working now", else: "Last to finish"}</h2>
      <p :if={@entries == []} class="note mt-3">
        No agent has run yet. Start the autopilot to put the first one to work.
      </p>
      <ul class="working">
        <li :for={entry <- @entries} class={entry.role}>
          <span class="tile"><.icon name={icon_of(entry.role)} class="size-[21px]" /></span>
          <div class="min-w-0">
            <p>{entry.title}</p>
            <small>{word(entry)}, {entry.code}, {detail(entry)}</small>
          </div>
          <.clock entry={entry} />
        </li>
      </ul>
    </section>
    """
  end

  @doc "Who works now, or else the last four that finished."
  @spec workers(map()) :: [map()]
  def workers(%{live: [], recent: recent}), do: shown([], timed(recent))
  def workers(%{live: live}), do: Enum.take(live, 4)

  # The hook counts the seconds of a clock that has `data-since`.
  defp clock(assigns) do
    ~H"""
    <time data-since={is_nil(@entry.finished_at) && seconds(@entry.started_at)}>{duration(@entry)}</time>
    """
  end

  defp duration(%{started_at: from, finished_at: to}) do
    total = max(DateTime.diff(to || DateTime.utc_now(), from), 0)
    clock_text(total)
  end

  # "2:05", and "4h 46m" once it passes the hour: the same as the hook writes.
  defp clock_text(total) when total >= 3600,
    do: "#{div(total, 3600)}h #{div(rem(total, 3600), 60)}m"

  defp clock_text(total),
    do:
      "#{div(total, 60)}:#{total |> rem(60) |> Integer.to_string() |> String.pad_leading(2, "0")}"

  defp icon_of(role), do: Map.fetch!(@icons, role)

  defp word(%{finished_at: nil, role: role}), do: Map.fetch!(@working, role)
  defp word(%{role: "verifier", passed?: passed?}), do: if(passed?, do: "Passed", else: "Failed")
  defp word(%{role: "reviewer", passed?: false}), do: "Sent back"
  defp word(entry), do: entry |> result() |> String.capitalize()

  defp detail(%{finished_at: nil} = entry) when entry.attempts == 0, do: "first attempt"
  defp detail(%{finished_at: nil} = entry), do: "attempt #{entry.attempts + 1}"
  defp detail(entry), do: model(entry.model) || "checked by code"

  defp result(%{role: "builder", passed?: true}), do: "built"
  defp result(%{role: "builder"}), do: "build refused"
  defp result(%{role: "verifier", passed?: true}), do: "passed the tests"
  defp result(%{role: "verifier"}), do: "failed the tests"
  defp result(%{role: "reviewer", passed?: true}), do: "approved"
  defp result(_entry), do: "sent back by review"

  attr :columns, :list, required: true
  attr :live, :list, required: true

  defp tasks(assigns) do
    live = Map.new(assigns.live, &{&1.task_id, &1.role})

    cells =
      for {state, tasks} <- assigns.columns, state != :cancelled, task <- tasks do
        {task, cell(task, live)}
      end

    counts = Enum.frequencies_by(cells, fn {_task, kind} -> kind end)
    count = fn kinds -> kinds |> Enum.map(&Map.get(counts, &1, 0)) |> Enum.sum() end
    total = length(cells)

    assigns =
      assign(assigns,
        cells: Enum.sort_by(cells, fn {task, kind} -> {order(kind), task.code} end),
        total: total,
        done: count.(["done"]),
        legend:
          for(
            {word, kinds} <- [
              {"done", ["done"]},
              {"in review", ["review"]},
              {"testing", ["test"]},
              {"building", ["build"]},
              {"blocked", ["blocked"]},
              {"waiting", ["rework", "queued"]}
            ],
            word == "done" or count.(kinds) > 0,
            do: {word, count.(kinds)}
          ),
        cols: total |> Kernel.*(7) |> :math.sqrt() |> ceil() |> max(8) |> min(48)
      )

    ~H"""
    <div class="panel pad">
      <h2>Tasks</h2>
      <div class="big">
        <b id="tasks-percent">{if @total == 0, do: 0, else: round(@done / @total * 100)}%</b>
        <span id="tasks-left">
          {cond do
            @total == 0 -> "no task planned yet"
            @done == @total -> "all #{@total} tasks done"
            true -> "#{@total - @done} to go"
          end}
        </span>
      </div>
      <div
        id="cells"
        class="cells"
        style={"--cols:#{@cols};--cols-narrow:#{max(8, ceil(@cols * 0.6))}"}
        role="img"
        aria-label={Enum.map_join(@legend, ", ", fn {word, n} -> "#{n} #{word}" end)}
      >
        <i
          :for={{task, kind} <- @cells}
          class={if kind == "blocked", do: "rework", else: kind}
          data-task={task.id}
          title={"#{task.code} #{task.title}"}
        ></i>
      </div>
      <div class="legend">
        <span :for={{word, n} <- @legend}><b>{n}</b> {word}</span>
      </div>
    </div>
    """
  end

  @working %{"builder" => "build", "verifier" => "test", "reviewer" => "review"}
  @standing %{
    done: "done",
    in_review: "review",
    in_testing: "test",
    in_progress: "build",
    blocked: "blocked"
  }

  # What the grid shows of a task: the agent on it, or else where it stands.
  defp cell(task, live) do
    waiting = if task.attempts > 0, do: "rework", else: "queued"
    Map.get(@working, live[task.id]) || Map.get(@standing, task.status, waiting)
  end

  defp order(kind),
    do:
      Enum.find_index(["done", "review", "test", "build", "blocked", "rework", "queued"], fn k ->
        k == kind
      end)

  attr :recent, :list, required: true
  attr :cost, Decimal, required: true
  attr :cap, :any, required: true

  @doc "What was spent, against the cap when there is one, and how it grew."
  def spend(assigns) do
    total = Decimal.to_float(assigns.cost)
    costs = Enum.map(assigns.recent, &to_float(&1.cost_usd))
    # What the limited history does not hold (older dispatches) is where the curve starts.
    before = max(total - Enum.sum(costs), 0.0)

    assigns =
      assign(assigns,
        total: total,
        curve: if(total > 0, do: curve(costs, before, total, assigns.cap))
      )

    ~H"""
    <div class="panel pad">
      <h2>Spend</h2>
      <div class="big">
        <b id="spend-total">${:erlang.float_to_binary(@total, decimals: 2)}</b>
        <span>{if @cap,
          do: "of $#{:erlang.float_to_binary(@cap / 1, decimals: 2)} cap",
          else: "no cap set"}</span>
      </div>
      <div :if={@curve} class="curve" id="spend-curve">
        <svg viewBox="0 0 300 112" preserveAspectRatio="none" aria-hidden="true">
          <defs>
            <linearGradient id="spend-fill" x2="0" y2="1">
              <stop class="stop-build" stop-opacity=".45" />
              <stop offset="1" class="stop-build" stop-opacity="0" />
            </linearGradient>
          </defs>
          <path :if={@cap} class="cap" d="M0 4H300" vector-effect="non-scaling-stroke" />
          <path class="area" d={@curve.area} fill="url(#spend-fill)" />
          <path class="stroke" d={@curve.line} vector-effect="non-scaling-stroke" />
        </svg>
        <span class="head" style={"left:#{@curve.x}%;top:#{@curve.y}%"}></span>
      </div>
      <p :if={!@curve} class="note mt-3">Nothing spent yet.</p>
    </div>
    """
  end

  # By dispatch and not by the clock, so the idle hours do not flatten it. The height is the cap,
  # or a little above the total without one.
  @doc "The path of a spend curve in a 300 by 112 box, and where its head sits (in %)."
  @spec curve([float()], float(), float(), number() | nil) :: map()
  def curve(costs, before, total, cap) do
    top = if cap, do: max(cap / 1, total), else: total * 1.12
    right = if cap && total < cap * 0.95, do: 250, else: 292
    sums = [before | Enum.scan(costs, before, &(&1 + &2))]
    last = max(length(sums) - 1, 1)
    step = max(div(last, @curve_points), 1)

    points =
      for {sum, n} <- Enum.with_index(sums), rem(n, step) == 0 or n == last do
        {Float.round(n / last * right, 1), Float.round(104 - sum / top * 100, 1)}
      end

    points = if match?([_], points), do: [{0, 104.0} | points], else: points
    {x, y} = List.last(points)
    line = "M" <> Enum.map_join(points, "L", fn {px, py} -> "#{px} #{py}" end)

    %{
      line: line,
      area: "#{line}L#{x} 112L0 112Z",
      x: Float.round(x / 3, 2),
      y: Float.round(y / 1.12, 2)
    }
  end

  attr :timed, :list, required: true

  defp latest(assigns) do
    assigns =
      assign(assigns, :events, assigns.timed |> Enum.sort_by(& &1.finished_at, {:desc, DateTime}))

    ~H"""
    <div class="panel pad">
      <h2>Latest</h2>
      <p :if={@events == []} class="note mt-3">Nothing happened yet.</p>
      <ul :if={@events != []} id="latest" class="ev" aria-live="polite">
        <li :for={entry <- Enum.take(@events, 5)}>
          <.icon name={mark(entry)} class={["size-[18px]", tone(entry)]} />
          <span>{entry.code} <em>{result(entry)}</em></span>
          <time>{Calendar.strftime(ConsoleLog.local(entry.finished_at), "%H:%M")}</time>
        </li>
      </ul>
    </div>
    """
  end

  defp mark(%{passed?: true}), do: "hero-check"
  defp mark(_entry), do: "hero-arrow-uturn-left"

  defp tone(%{passed?: true, role: "reviewer"}), do: "tone-ok"
  defp tone(%{passed?: true}), do: "tone-dim"
  defp tone(_entry), do: "tone-bad"

  # "today at 14:05", "Dec 7 at 20:30"
  defp day(at) do
    local = ConsoleLog.local(at)

    if NaiveDateTime.to_date(local) == NaiveDateTime.to_date(ConsoleLog.local(DateTime.utc_now())),
      do: Calendar.strftime(local, "today at %H:%M"),
      else: Calendar.strftime(local, "%b %-d at %H:%M")
  end
end
