defmodule FactoryWeb.Components.Projects do
  @moduledoc """
  One project of the list (FAB-702.10): the name and the state at the left; in the middle its
  tasks as ONE bar split by state, in the colours of the roles, with the part an agent works on
  alive; at the right the spend, with its curve. The whole row leads to the Run view.
  """

  use FactoryWeb, :html

  alias FactoryWeb.Components.Run

  # {key, label, the task states, the role whose work shows here}.
  @parts [
    {"done", "done", [:done], nil},
    {"review", "in review", [:in_review], "reviewer"},
    {"test", "testing", [:in_testing], "verifier"},
    {"build", "building", [:in_progress], "builder"},
    {"wait", "waiting", [:backlog, :ready], nil},
    {"stop", "blocked", [:blocked], nil}
  ]

  @doc "The parts of the bar that hold tasks: `{key, label, count, alive?}`."
  @spec parts(map()) :: [{String.t(), String.t(), pos_integer(), boolean()}]
  def parts(%{counts: counts} = project) do
    for {key, label, states, role} <- @parts,
        n = states |> Enum.map(&Map.get(counts, &1, 0)) |> Enum.sum(),
        n > 0 do
      {key, label, n, role != nil and role in Map.get(project, :live, [])}
    end
  end

  @doc "The spend curve of a project, or `nil` before the first dollar."
  @spec spark(map(), [float()]) :: map() | nil
  def spark(project, costs) do
    total = Decimal.to_float(project.cost_usd)
    before = max(total - Enum.sum(costs), 0.0)
    if total > 0, do: Run.curve(costs, before, total, nil)
  end

  attr :project, :map, required: true
  attr :tone, :string, required: true
  attr :icon, :string, required: true
  attr :words, :string, required: true
  attr :spark, :map, default: nil
  attr :cost, :string, required: true
  attr :cap, :string, default: nil
  attr :percent, :integer, default: nil

  @doc "The row."
  def row(assigns) do
    assigns = assign(assigns, parts: parts(assigns.project))

    ~H"""
    <article
      id={"project-#{@project.id}"}
      class={[
        "project",
        "panel",
        Enum.any?(@parts, &elem(&1, 3)) && "alive",
        @parts == [] && "unplanned"
      ]}
    >
      <div class="who">
        <h2>
          <.link navigate={~p"/board?project_id=#{@project.id}"}>{@project.name}</.link>
        </h2>
        <small>{@project.domain}</small>
        <p class={["state", @tone]}>
          <span class={[@icon, "size-4"]} aria-hidden="true"></span>{@words}
        </p>
      </div>
      <div
        class="split"
        role="img"
        aria-label={Enum.map_join(@parts, ", ", fn {_, label, n, _} -> "#{n} #{label}" end)}
      >
        <div :if={@parts != []} class="seg">
          <i
            :for={{key, _label, n, alive?} <- @parts}
            class={[key, alive? && "live"]}
            style={"flex:#{n}"}
          ></i>
        </div>
        <ul>
          <li :for={{key, label, n, _alive} <- @parts} class={key}>
            <b>{n}</b> {label}
          </li>
          <li :if={@parts == []}>No tasks yet: they appear here when the plan is ready</li>
        </ul>
      </div>
      <div class="cost">
        <span class="whitespace-nowrap">US$ {@cost}</span>
        <div :if={@spark} class="curve spark" aria-hidden="true">
          <svg viewBox="0 0 300 112" preserveAspectRatio="none">
            <path class="area" d={@spark.area} />
            <path class="stroke" d={@spark.line} vector-effect="non-scaling-stroke" />
          </svg>
          <span class="head" style={"left:#{@spark.x}%;top:#{@spark.y}%"}></span>
        </div>
        <div :if={!@spark and @parts != []} class="curve spark flat" aria-hidden="true"></div>
        <span :if={@percent} class="meter">
          <i class={@percent == 100 && "full"} style={"width:#{@percent}%"}></i>
        </span>
        <small :if={@cap || @parts != []}>
          {if @cap, do: "cap US$ #{@cap}", else: "no cap set"}
        </small>
      </div>
    </article>
    """
  end
end
