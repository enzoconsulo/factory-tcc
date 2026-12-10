defmodule FactoryWeb.Components.Flow do
  @moduledoc """
  The Flow view of a project (FAB-702.9): every attempt so far and where it went, as one drawing.
  Waiting, builds, tests, reviews, approved, and the two ways back in coral; the thickness is
  the real count (`Factory.Tasks.History.attempts/1`). Light runs along the lines only while an
  agent works.

  The drawing is SVG from the server, lying down on a wide screen and standing on a phone: the
  standing one is the same shapes transposed, with its own labels.
  """

  use FactoryWeb, :html

  alias FactoryWeb.Components.Run

  # The x of each stage, the y of the top, the width of a node; the thickest line is @thick.
  @x %{waiting: 6, builder: 250, verifier: 500, reviewer: 750, approved: 1010}
  @y 84
  @node 12
  @thick 120
  # A handful of attempts must not fill the drawing.
  @least 12

  attr :run, :map, required: true
  attr :columns, :list, required: true
  attr :cost, Decimal, required: true
  attr :cap, :any, required: true

  @doc "The whole view."
  def view(assigns) do
    assigns =
      assign(assigns,
        shape: shape(assigns.run.attempts, waiting(assigns.columns)),
        live?: assigns.run.live != []
      )

    ~H"""
    <div id="flow" class="rise">
      <section class="panel flow" aria-label="Flow">
        <div class="top-line">
          <h2>How the work is flowing</h2>
          <span class="note">Every attempt so far, and where it went</span>
        </div>
        <p :if={@shape.builds == 0} id="flow-empty" class="note mt-3 mb-5">
          Nothing has flowed yet. Start the autopilot, and the first build draws the first line.
        </p>
        <.drawing :if={@shape.builds > 0} shape={@shape} live={@run.live} />
      </section>
      <div class="two">
        <Run.working entries={Run.workers(@run)} live?={@live?} />
        <Run.spend recent={@run.recent} cost={@cost} cap={@cap} />
      </div>
    </div>
    """
  end

  defp waiting(columns) do
    columns
    |> Enum.filter(fn {state, _tasks} -> state in [:backlog, :ready] end)
    |> Enum.map(fn {_state, tasks} -> length(tasks) end)
    |> Enum.sum()
  end

  # Every measure of the drawing, from the counts.
  defp shape(attempts, waiting) do
    %{
      "builder" => builder,
      "verifier" => verifier,
      "reviewer" => reviewer
    } = attempts

    builds = builder.passed + builder.failed
    tests = verifier.passed + verifier.failed
    reviews = reviewer.passed + reviewer.failed
    unit = @thick / Enum.max([builds, tests, reviews, @least])
    new = max(builds - verifier.failed - reviewer.failed, 1)

    heights = %{
      new: new * unit,
      failed: verifier.failed * unit,
      back: reviewer.failed * unit,
      tested: tests * unit,
      passed: verifier.passed * unit,
      reviewed: reviews * unit,
      approved: reviewer.passed * unit
    }

    built = heights.new + heights.failed + heights.back
    near = @y + built + 44 + heights.failed / 2
    far = near + heights.failed / 2 + 12 + heights.back / 2

    Map.merge(heights, %{
      waiting: waiting,
      builds: builds,
      tests: tests,
      reviews: reviews,
      approvals: reviewer.passed,
      failures: verifier.failed,
      returns: reviewer.failed,
      built: built,
      near: near,
      far: far,
      bottom: far + heights.back / 2
    })
  end

  attr :shape, :map, required: true
  attr :live, :list, required: true

  defp drawing(assigns) do
    s = assigns.shape
    # The standing drawing: the same shapes with x and y exchanged, 250 wide.
    across = 250 / (s.bottom - @y)

    assigns =
      assign(assigns,
        x: @x,
        stages: [
          {:waiting, s.waiting, "waiting"},
          {:builder, s.builds, "builds"},
          {:verifier, s.tests, "tests"},
          {:reviewer, s.reviews, "reviews"},
          {:approved, s.approvals, "approved"}
        ],
        height: s.bottom + if(s.returns > 0, do: 44, else: 20),
        scale: {0.6, across},
        turn: "matrix(0 #{n(0.6)} #{n(across)} 0 #{n(104 - @y * across)} #{n(@node)})",
        label:
          Enum.join(
            [
              "#{s.waiting} waiting, #{s.builds} builds, #{s.tests} tests,",
              "#{s.reviews} reviews, #{s.approvals} approved,",
              "#{s.failures} failed the tests, #{s.returns} sent back by review"
            ],
            " "
          )
      )

    ~H"""
    <svg width="0" height="0" class="absolute" style="width:0" aria-hidden="true">
      <defs>
        <linearGradient id="flow-in">
          <stop class="stop-build" stop-opacity=".12" /><stop
            offset="1"
            class="stop-build"
            stop-opacity=".85"
          />
        </linearGradient>
        <linearGradient id="flow-build">
          <stop class="stop-build" /><stop offset=".58" class="stop-pale" />
          <stop offset="1" class="stop-test" />
        </linearGradient>
        <linearGradient id="flow-test">
          <stop class="stop-test" /><stop offset="1" class="stop-review" />
        </linearGradient>
        <linearGradient id="flow-review">
          <stop class="stop-review" /><stop offset="1" class="stop-done" />
        </linearGradient>
        <linearGradient
          id="flow-back"
          gradientUnits="userSpaceOnUse"
          x1="100"
          x2="860"
        >
          <stop class="stop-build" stop-opacity=".9" />
          <stop offset=".16" class="stop-bad" /><stop offset="1" class="stop-bad" />
        </linearGradient>
        <linearGradient id="flow-gloss" x2="0" y2="1">
          <stop class="stop-done" stop-opacity=".28" />
          <stop offset=".5" class="stop-done" stop-opacity="0" />
        </linearGradient>
      </defs>
    </svg>
    <svg class="wide" viewBox={"0 0 1028 #{n(@height)}"} role="img" aria-label={@label}>
      <.shapes shape={@shape} live?={@live != []} id="wide" />
      <g :for={{stage, count, word} <- @stages}>
        <% {x, anchor} =
          if stage == :approved, do: {@x.approved + 12, "end"}, else: {@x[stage], "start"} %>
        <text x={x} y="36" class="n" text-anchor={anchor}>{count}</text>
        <text x={x} y="60" text-anchor={anchor}>{word}</text>
      </g>
      <text
        :if={@shape.failures > 0}
        class="back"
        text-anchor="middle"
        x={(@x.builder + @x.verifier) / 2}
        y={n(@shape.near + if(@shape.failed >= 22, do: 5, else: -@shape.failed / 2 - 10))}
      >
        {@shape.failures} failed the tests
      </text>
      <text
        :if={@shape.returns > 0}
        class="back"
        text-anchor="end"
        x={@x.reviewer - 20}
        y={n(@shape.bottom + 26)}
      >
        {@shape.returns} sent back by review
      </text>
      <.chip
        :for={{entry, place} <- places(@live)}
        entry={entry}
        x={@x[String.to_existing_atom(entry.role)] + 34}
        y={96 + place * 36}
      />
    </svg>
    <svg
      class="tall"
      viewBox={"0 0 362 #{if @shape.failures + @shape.returns > 0, do: 700, else: 640}"}
      role="img"
      aria-label={@label}
    >
      <g transform={@turn}>
        <.shapes
          shape={@shape}
          live?={@live != []}
          id="tall"
          scale={@scale}
        />
      </g>
      <g :for={{stage, count, word} <- @stages}>
        <text x="0" y={n(@x[stage] * 0.6 + 30)} class="n">{count}</text>
        <text x="0" y={n(@x[stage] * 0.6 + 50)}>{word}</text>
      </g>
      <text :if={@shape.failures > 0} class="back" text-anchor="end" x="358" y="662">
        {@shape.failures} failed the tests
      </text>
      <text :if={@shape.returns > 0} class="back" text-anchor="end" x="358" y="686">
        {@shape.returns} sent back by review
      </text>
      <.chip
        :for={{entry, place} <- places(@live)}
        entry={entry}
        x={112}
        y={@x[String.to_existing_atom(entry.role)] * 0.6 + 34 + place * 34}
      />
    </svg>
    """
  end

  # The ribbons, the ways back, the nodes and the running lights, lying down.
  attr :shape, :map, required: true
  attr :live?, :boolean, required: true
  attr :id, :string, required: true

  attr :scale, :any,
    default: {1, 1},
    doc: "what the drawing is stretched by, so a light stays round"

  defp shapes(assigns) do
    s = assigns.shape
    x = @x

    ribbons = [
      {"flow-in", x.waiting, x.builder, s.new, s.new},
      {"flow-build", x.builder + @node, x.verifier, s.built, s.tested},
      {"flow-test", x.verifier + @node, x.reviewer, s.passed, s.reviewed},
      {"flow-review", x.reviewer + @node, x.approved, s.approved, s.approved}
    ]

    near =
      loop(
        x.verifier + @node,
        @y + s.passed + s.failed / 2,
        s.near,
        @y + s.new + s.back + s.failed / 2,
        {46, 64, max(34, s.failed / 2 + 8)}
      )

    far =
      loop(
        x.reviewer + @node,
        @y + s.approved + s.back / 2,
        s.far,
        @y + s.new + s.back / 2,
        {46, 110 + max(s.failed / 2 - 20, 0), max(34, s.back / 2 + 8)}
      )

    lights =
      for {{_fill, x1, x2, _h1, h2}, {count, seconds}} <-
            Enum.zip(ribbons, [{2, 5}, {4, 4}, {3, 4}, {2, 4}]),
          h2 > 0,
          do: {"M#{x1} #{n(@y + h2 / 2)}H#{x2}", count, seconds}

    lights = if s.failed > 0, do: lights ++ [{near, 3, 9}], else: lights
    lights = if s.back > 0, do: lights ++ [{far, 2, 12}], else: lights

    assigns =
      assign(assigns,
        y: @y,
        ribbons: Enum.filter(ribbons, fn {_, _, _, h1, h2} -> h1 > 0 and h2 > 0 end),
        near: s.failed > 0 && near,
        far: s.back > 0 && far,
        lights: Enum.with_index(lights),
        nodes:
          for(
            {class, stage, height} <- [
              {"builder", :builder, s.built},
              {"verifier", :verifier, s.tested},
              {"reviewer", :reviewer, s.reviewed},
              {"approved", :approved, s.approved}
            ],
            height > 0,
            do: {class, x[stage], height}
          )
      )

    ~H"""
    <path :if={@far} class="loop far" d={@far} stroke-width={n(@shape.back)} />
    <path :if={@near} class="loop near" d={@near} stroke-width={n(@shape.failed)} />
    <g :for={{fill, x1, x2, h1, h2} <- @ribbons} class="ribbon">
      <path d={ribbon(x1, x2, h1, h2)} fill={"url(##{fill})"} />
      <path d={ribbon(x1, x2, h1, h2)} class="gloss" />
    </g>
    <g :for={{{path, count, seconds}, index} <- @lights} :if={@live?}>
      <path id={"flow-#{@id}-#{index}"} class="path" d={path} />
      <ellipse
        :for={i <- 1..count}
        rx={n(3.2 / elem(@scale, 0))}
        ry={n(3.2 / elem(@scale, 1))}
        class="dot"
      >
        <animateMotion
          dur={"#{seconds}s"}
          begin={"-#{n(i * seconds / count)}s"}
          repeatCount="indefinite"
        >
          <mpath href={"#flow-#{@id}-#{index}"} />
        </animateMotion>
      </ellipse>
    </g>
    <rect
      :for={{class, x, height} <- @nodes}
      class={["node", class]}
      x={x}
      y={@y - 3}
      width="12"
      height={n(height + 6)}
      rx="6"
    />
    """
  end

  attr :entry, :map, required: true
  attr :x, :any, required: true
  attr :y, :any, required: true

  # An agent at work, over its stage.
  defp chip(assigns) do
    ~H"""
    <g class={["chip", @entry.role]} transform={"translate(#{n(@x)},#{n(@y)})"}>
      <rect width={38 + 8 * String.length(@entry.code)} height="28" rx="14" />
      <circle cx="16" cy="14" r="4.5" />
      <text x="27" y="18.5">{@entry.code}</text>
    </g>
    """
  end

  # Each agent with its place in the pile of its role.
  defp places(live) do
    live
    |> Enum.group_by(& &1.role)
    |> Enum.flat_map(fn {_role, entries} -> entries |> Enum.take(3) |> Enum.with_index() end)
  end

  defp ribbon(x1, x2, h1, h2) do
    middle = (x1 + x2) / 2

    "M#{x1} #{@y}H#{x2}V#{n(@y + h2)}C#{n(middle)} #{n(@y + h2)} #{n(middle)} #{n(@y + h1)} " <>
      "#{x1} #{n(@y + h1)}Z"
  end

  # Out of a stage to the right, under everything, and into the builds from the left.
  defp loop(x, y, bottom, y_in, {out, back, r}) do
    right = x + out - @node
    left = @x.builder - back
    r = min(r, (bottom - max(y, y_in)) / 2)

    "M#{x} #{n(y)}H#{n(right)}A#{n(r)} #{n(r)} 0 0 1 #{n(right + r)} #{n(y + r)}" <>
      "V#{n(bottom - r)}A#{n(r)} #{n(r)} 0 0 1 #{n(right)} #{n(bottom)}H#{n(left)}" <>
      "A#{n(r)} #{n(r)} 0 0 1 #{n(left - r)} #{n(bottom - r)}V#{n(y_in + r)}" <>
      "A#{n(r)} #{n(r)} 0 0 1 #{n(left)} #{n(y_in)}H#{@x.builder}"
  end

  # A number for an SVG attribute.
  defp n(value), do: Float.round(value * 1.0, 2)
end
