defmodule Factory.Tasks.History do
  @moduledoc """
  What the agents of one project did and are doing, for the project page (FAB-702.9): the past
  dispatches, the ones in flight and where every attempt went.

  A row of `dispatches` is written when the dispatch ENDS (`Factory.Queue.Worker.Settle`), so a
  dispatch in flight has no row yet. What runs now is the queue's own record: the `executing`
  jobs of `Factory.Queue.Worker`, whose `attempted_at` is the start. A verification done by code
  runs in the job with no agent process, so the registry of agents would miss it.
  """

  import Ecto.Query, only: [from: 2]

  alias Factory.Queue.Worker
  alias Factory.Repo
  alias Factory.Tasks.Dispatch
  alias Factory.Tasks.Task

  @limit 1000
  @worker inspect(Worker)

  @typedoc """
  One dispatch; `passed?` is `nil` for a role that does not judge or build (the planner) and for
  a dispatch in flight, which also carries `:attempts`.
  """
  @type entry :: %{
          optional(:attempts) => non_neg_integer(),
          id: integer() | nil,
          task_id: integer(),
          code: String.t(),
          title: String.t(),
          role: String.t(),
          model: String.t() | nil,
          passed?: boolean() | nil,
          started_at: DateTime.t() | nil,
          finished_at: DateTime.t() | nil,
          cost_usd: Decimal.t()
        }

  @doc """
  The newest `limit` dispatches of the project, oldest first, with what each one cost. A dispatch
  of the planner has no `started_at`: it counts as spend and has no place in time.
  """
  @spec recent(integer(), pos_integer()) :: [entry()]
  def recent(project_id, limit \\ @limit) do
    from(d in Dispatch,
      join: c in assoc(d, :cycle),
      join: t in assoc(c, :task),
      left_join: u in assoc(d, :usages),
      where: t.project_id == ^project_id,
      group_by: [d.id, c.role, t.id],
      order_by: [desc: d.id],
      limit: ^limit,
      select: %{
        id: d.id,
        task_id: t.id,
        code: t.code,
        title: t.title,
        role: c.role,
        model: d.model,
        outcome: d.outcome,
        started_at: d.started_at,
        finished_at: d.finished_at,
        cost_usd: coalesce(sum(u.cost_usd), 0)
      }
    )
    |> Repo.all()
    |> Enum.reverse()
    |> Enum.map(fn row ->
      {outcome, row} = Map.pop(row, :outcome)
      Map.put(row, :passed?, passed?(row.role, outcome))
    end)
  end

  @doc "The dispatches running right now, the oldest first."
  @spec in_flight(integer()) :: [entry()]
  def in_flight(project_id) do
    Repo.all(
      from(j in Oban.Job,
        join: t in Task,
        on: fragment("?->>'task_id'", j.args) == fragment("?::text", t.id),
        where: j.worker == @worker and j.state == "executing" and t.project_id == ^project_id,
        order_by: [asc: j.attempted_at, asc: j.id],
        select: %{
          id: nil,
          task_id: t.id,
          code: t.code,
          title: t.title,
          role: fragment("?->>'role'", j.args),
          model: nil,
          attempts: t.attempts,
          passed?: nil,
          started_at: j.attempted_at,
          finished_at: nil,
          cost_usd: 0
        }
      )
    )
  end

  @doc "How many dispatches of each role passed and were sent back, over the whole project."
  @spec attempts(integer()) :: %{
          String.t() => %{passed: non_neg_integer(), failed: non_neg_integer()}
        }
  def attempts(project_id) do
    from(d in Dispatch,
      join: c in assoc(d, :cycle),
      join: t in assoc(c, :task),
      where: t.project_id == ^project_id and c.role in ["builder", "verifier", "reviewer"],
      group_by: [c.role, d.outcome],
      select: {c.role, d.outcome, count(d.id)}
    )
    |> Repo.all()
    |> Enum.reduce(
      Map.new(["builder", "verifier", "reviewer"], &{&1, %{passed: 0, failed: 0}}),
      fn {role, outcome, count}, acc ->
        key = if passed?(role, outcome), do: :passed, else: :failed
        update_in(acc, [role, key], &(&1 + count))
      end
    )
  end

  # The outcome `Factory.Queue.Worker.Settle` records for work that goes forward; any other one
  # sent the task back.
  defp passed?("builder", outcome), do: outcome == "end_turn"
  defp passed?(role, outcome) when role in ["verifier", "reviewer"], do: outcome == "approved"
  defp passed?(_role, _outcome), do: nil
end
