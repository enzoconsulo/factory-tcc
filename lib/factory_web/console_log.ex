defmodule FactoryWeb.ConsoleLog do
  @moduledoc """
  The event log of the console and of the project list: the newest cycles of every task, one line
  each (FAB-702.7).

  A cycle is the event the database already keeps: when it happened, which task and role, the
  outcome (when it has one) and what its dispatches cost. One bounded query; nothing is invented
  that the database does not hold.
  """

  use Phoenix.Component

  import Ecto.Query, only: [from: 2]

  alias Factory.Repo
  alias Factory.Tasks.Cycle

  @failing ~w(fail failed rejected blocked)
  @passing ~w(pass passed approved planned replanned)

  @doc "The `limit` newest cycles, newest first: `%{at, text, result, tone}` per line."
  @spec recent(pos_integer()) :: [map()]
  def recent(limit \\ 20) do
    from(c in Cycle,
      join: t in assoc(c, :task),
      left_join: d in assoc(c, :dispatches),
      left_join: u in assoc(d, :usages),
      group_by: [c.id, t.code],
      order_by: [desc: c.updated_at, desc: c.id],
      limit: ^limit,
      select: %{
        at: c.updated_at,
        code: t.code,
        role: c.role,
        outcome: c.outcome,
        model: max(d.model),
        cost: sum(u.cost_usd)
      }
    )
    |> Repo.all()
    |> Enum.map(&line/1)
  end

  defp line(row) do
    spent = if row.cost && Decimal.gt?(row.cost, 0), do: "US$ " <> cost(row.cost)
    detail = [row.model, spent] |> Enum.reject(&is_nil/1) |> Enum.join(", ")

    %{
      at: row.at,
      text: Enum.join([row.code, row.role] ++ if(detail == "", do: [], else: [detail]), " "),
      result: row.outcome || "running",
      tone: tone(row.outcome)
    }
  end

  defp cost(value), do: value |> Decimal.round(2) |> Decimal.to_string(:normal)

  defp tone(nil), do: "tone-ok"
  defp tone(outcome) when outcome in @failing, do: "tone-bad"
  defp tone(outcome) when outcome in @passing, do: "tone-ok"
  defp tone(_outcome), do: nil

  attr :id, :string, required: true
  attr :lines, :list, required: true
  attr :empty, :string, required: true

  @doc "The \"Console line\" list: time, event, outcome at the right; a polite live region."
  def lines(assigns) do
    ~H"""
    <p :if={@lines == []} id={"#{@id}-empty"} class="empty">{@empty}</p>
    <ul :if={@lines != []} id={@id} class="log events" aria-live="polite">
      <li :for={line <- @lines}>
        <time>{Calendar.strftime(line.at, "%H:%M:%S")}</time>
        <span>{line.text}</span>
        <span class={line.tone}>{line.result}</span>
      </li>
    </ul>
    """
  end
end
