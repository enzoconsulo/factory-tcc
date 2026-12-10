defmodule Factory.Team.Performance do
  @moduledoc """
  "Did it get better after I changed the prompt?" - the question `Factory.Team` versions but
  nothing answered until now (FAB-707.7).

  `by_version/1` returns one row per specialist version of the project (every row of the
  `specialists` table, active or not), numbered by the order of the history itself - 1 is the
  oldest. Each number is aggregated in SQL from the tasks that point at that row
  (`tasks.specialist_id`), never recomputed by walking structs in Elixir.

  ## "First attempt" is `attempts == 1`, not "no cycle"

  `Factory.Tasks.Transition` increments `attempts` only on ENTERING `in_progress` - it counts
  how many times the task was handed to a builder. A done task with `attempts == 1` never went
  back to the builder after the first hand-off.

  ## The top rejection is the MODE over cycles, not over tasks

  A task can be rejected more than once before it is done; each rejection is a row in
  `cycles`. The mode (`mode() WITHIN GROUP`, aggregated by Postgres) is taken over those rows,
  excluding the outcomes that are not a rejection: `"approved"`, and `"end_turn"`, which is the
  builder ending its turn normally.
  """

  import Ecto.Query, only: [from: 2]

  alias Factory.Projects.Specialist
  alias Factory.Repo
  alias Factory.Tasks.Cycle
  alias Factory.Tasks.Task

  @type row :: %{
          identifier: String.t(),
          version: pos_integer(),
          origin: atom() | nil,
          base: String.t() | nil,
          active: boolean(),
          tasks_done: non_neg_integer(),
          first_attempt_percent: float(),
          average_cycles: float() | nil,
          top_rejection: String.t() | nil
        }

  @doc """
  One row per specialist version of the project, in history order (identifier, then version -
  oldest first).
  """
  @spec by_version(pos_integer()) :: [row()]
  def by_version(project_id) do
    performance = performance_per_specialist(project_id)
    rejections = top_rejection_per_specialist(project_id)

    project_id
    |> specialists_with_version()
    |> Enum.map(fn {specialist, version} ->
      %{
        identifier: specialist.identifier,
        version: version,
        origin: specialist.origin,
        base: specialist.base,
        active: specialist.active,
        tasks_done: tasks_done(performance, specialist.id),
        first_attempt_percent: first_attempt_percent(performance, specialist.id),
        average_cycles: average_cycles(performance, specialist.id),
        top_rejection: Map.get(rejections, specialist.id)
      }
    end)
  end

  # Each identifier numbered 1..N in the order its rows were inserted - the same order
  # `Factory.Team.history/2` reads, but for ALL of the project's identifiers in one pass.
  defp specialists_with_version(project_id) do
    {rows, _counters} =
      project_id
      |> list_specialists()
      |> Enum.map_reduce(%{}, fn specialist, counters ->
        version = Map.get(counters, specialist.identifier, 0) + 1
        {{specialist, version}, Map.put(counters, specialist.identifier, version)}
      end)

    rows
  end

  defp list_specialists(project_id) do
    Repo.all(
      from(s in Specialist,
        where: s.project_id == ^project_id,
        order_by: [asc: s.identifier, asc: s.id]
      )
    )
  end

  defp performance_per_specialist(project_id) do
    Repo.all(
      from(t in Task,
        where: t.project_id == ^project_id and not is_nil(t.specialist_id),
        group_by: t.specialist_id,
        select: %{
          specialist_id: t.specialist_id,
          done: fragment("count(*) filter (where ?)", t.status == :done),
          first_attempt:
            fragment("count(*) filter (where ? and ?)", t.status == :done, t.attempts == 1),
          average_cycles: fragment("avg(?) filter (where ?)", t.attempts, t.status == :done)
        }
      )
    )
    |> Map.new(&{&1.specialist_id, &1})
  end

  # The mode over the rejection cycles (anything that is not "approved") of the version's
  # tasks - aggregated by Postgres, never counted in Elixir.
  defp top_rejection_per_specialist(project_id) do
    Repo.all(
      from(c in Cycle,
        join: t in assoc(c, :task),
        where:
          t.project_id == ^project_id and not is_nil(t.specialist_id) and
            c.outcome not in ["approved", "end_turn"],
        group_by: t.specialist_id,
        select: {t.specialist_id, fragment("mode() within group (order by ?)", c.outcome)}
      )
    )
    |> Map.new()
  end

  defp tasks_done(performance, specialist_id) do
    case Map.get(performance, specialist_id) do
      nil -> 0
      %{done: done} -> done
    end
  end

  defp first_attempt_percent(performance, specialist_id) do
    case Map.get(performance, specialist_id) do
      %{done: done, first_attempt: first} when done > 0 ->
        Float.round(first / done * 100, 1)

      _none_done ->
        0.0
    end
  end

  defp average_cycles(performance, specialist_id) do
    case Map.get(performance, specialist_id) do
      %{average_cycles: %Decimal{} = average} -> average |> Decimal.to_float() |> Float.round(1)
      _none_done -> nil
    end
  end
end
