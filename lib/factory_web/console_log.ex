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

  # The outcomes the pipeline really records (`Factory.Queue.Worker`); any other stays uncoloured.
  @failing ~w(blocked failed error criterion_failed defects nonconforming uncommitted_work)
  @passing ~w(approved planned)

  @doc "The `limit` newest cycles, newest first: `%{at, text, result, tone}` per line."
  @spec recent(pos_integer()) :: [map()]
  def recent(limit \\ 20) do
    from(c in Cycle,
      join: t in assoc(c, :task),
      join: p in assoc(t, :project),
      left_join: d in assoc(c, :dispatches),
      left_join: u in assoc(d, :usages),
      group_by: [c.id, t.code, t.title, p.name],
      order_by: [desc: c.updated_at, desc: c.id],
      limit: ^limit,
      select: %{
        at: c.updated_at,
        code: t.code,
        title: t.title,
        project: p.name,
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
    # "none" is the verification done by code: no model ran.
    detail = [row.model, spent] |> Enum.reject(&(&1 in [nil, "none"])) |> Enum.join(", ")

    %{
      at: row.at,
      text: Enum.join([row.code, row.role] ++ if(detail == "", do: [], else: [detail]), " "),
      result: result(row.outcome),
      tone: tone(row.outcome),
      project: row.project,
      code: row.code,
      title: row.title,
      role: row.role,
      model: if(row.model not in [nil, "none"], do: row.model),
      cost: row.cost,
      phrase: phrase(row.role, row.outcome),
      kind: kind(row.outcome)
    }
  end

  # What happened, in words: the role and the outcome it recorded.
  defp phrase(_role, nil), do: "is working"
  defp phrase("builder", "end_turn"), do: "built it"
  defp phrase("verifier", "approved"), do: "passed the tests"
  defp phrase("verifier", _outcome), do: "failed the tests"
  defp phrase("reviewer", "approved"), do: "approved it"
  defp phrase("reviewer", _outcome), do: "sent it back"
  defp phrase(_role, outcome), do: result(outcome)

  # `:back` is a gate that sent the work back; `:ok` a gate that let it through.
  defp kind(outcome) when outcome in @failing, do: :back
  defp kind(outcome) when outcome in @passing, do: :ok
  defp kind(_outcome), do: :step

  defp cost(value), do: value |> Decimal.round(2) |> Decimal.to_string(:normal)

  defp result(nil), do: "running"
  defp result("end_turn"), do: "finished"
  defp result(outcome), do: String.replace(outcome, "_", " ")

  defp tone(nil), do: "tone-ok"
  defp tone(outcome) when outcome in @failing, do: "tone-bad"
  defp tone(outcome) when outcome in @passing, do: "tone-ok"
  defp tone(_outcome), do: nil

  @doc "The clock the operator reads: the database keeps UTC, the screen shows the machine's time."
  @spec local(DateTime.t()) :: NaiveDateTime.t()
  def local(at) do
    at
    |> DateTime.to_naive()
    |> NaiveDateTime.to_erl()
    |> :calendar.universal_time_to_local_time()
    |> NaiveDateTime.from_erl!()
  end

  attr :id, :string, required: true
  attr :lines, :list, required: true
  attr :empty, :string, required: true

  @doc "The \"Console line\" list: time, event, outcome at the right; a polite live region."
  def lines(assigns) do
    ~H"""
    <p :if={@lines == []} id={"#{@id}-empty"} class="empty">{@empty}</p>
    <ul :if={@lines != []} id={@id} class="log events" aria-live="polite">
      <li :for={line <- @lines}>
        <time>{Calendar.strftime(local(line.at), "%H:%M:%S")}</time>
        <span>{line.text}</span>
        <span class={line.tone}>{line.result}</span>
      </li>
    </ul>
    """
  end
end
