defmodule FactoryWeb.Components.Team do
  @moduledoc """
  The specialists of a project (FAB-702.10): one panel each, with a ring for the share of tasks
  that went through on the first attempt, what it finished and how many rounds it took.
  """

  use FactoryWeb, :html

  attr :rows, :list, required: true

  @doc "The grid of specialist versions, as `Factory.Team.Performance.by_version/1` returns them."
  def cards(assigns) do
    ~H"""
    <div id="team-table" class="specs">
      <article
        :for={row <- @rows}
        id={"team-#{row.identifier}-v#{row.version}"}
        class={["spec", "panel", !row.active && "off"]}
      >
        <div
          class="ring"
          style={"--p:#{row.first_attempt_percent || 0}"}
          role="img"
          aria-label="First attempt"
        >
          <b>{decimal(row.first_attempt_percent)}%</b>
          <small>first try</small>
        </div>
        <div class="body">
          <h3>
            {row.identifier}
            <span class="chip">v{row.version}{if !row.active, do: ", inactive"}</span>
          </h3>
          <p class="note">{row.origin || "no origin"}</p>
          <dl>
            <div>
              <dt>Done</dt>
              <dd>{row.tasks_done}</dd>
            </div>
            <div>
              <dt>Rounds</dt>
              <dd>{decimal(row.average_cycles)}</dd>
            </div>
            <div :if={row.delta_points}>
              <dt>Δ pp</dt>
              <dd class={if row.delta_points < 0, do: "tone-bad", else: "tone-ok"}>
                {delta(row.delta_points)}
              </dd>
            </div>
          </dl>
          <p :if={row.top_rejection} class="reject">
            <.icon name="hero-arrow-uturn-left" class="size-4" />
            Most sent back: {String.replace(row.top_rejection, "_", " ")}
          </p>
        </div>
      </article>
    </div>
    """
  end

  defp delta(value), do: if(value > 0, do: "+", else: "") <> decimal(value)

  defp decimal(nil), do: "-"
  defp decimal(value), do: :erlang.float_to_binary(value / 1, decimals: 1)
end
