defmodule Factory.Autopilot.History do
  @moduledoc """
  What a project has already cost, read from the recorded `usages` — the numbers
  `Factory.Budget` needs and, being pure, cannot fetch.

  A generated project costs cents per task (the declared default is US$ 0.36, the top of what was
  measured). So the estimate for the next task is taken from the project's
  own `done` tasks whenever there are any.
  """

  import Ecto.Query, only: [from: 2]

  alias Factory.Autopilot.Server
  alias Factory.Budget
  alias Factory.Projects.PlanningRun
  alias Factory.Repo
  alias Factory.Tasks.Task

  @doc "One total per `done` task of the project: the sum of its turns' `cost_usd`."
  @spec done_task_costs(term()) :: [float()]
  def done_task_costs(project_id) do
    from(t in Task,
      join: c in assoc(t, :cycles),
      join: d in assoc(c, :dispatches),
      join: u in assoc(d, :usages),
      where: t.project_id == ^project_id and t.status == :done and c.role != "plan",
      group_by: t.id,
      select: sum(u.cost_usd)
    )
    |> Repo.all()
    |> Enum.map(&to_float/1)
  end

  @doc "Everything one task has cost so far (all its dispatches, all stages)."
  @spec task_spent(integer()) :: float()
  def task_spent(task_id) do
    from(c in Factory.Tasks.Cycle,
      join: d in assoc(c, :dispatches),
      join: u in assoc(d, :usages),
      where: c.task_id == ^task_id and c.role != "plan",
      select: sum(u.cost_usd)
    )
    |> Repo.one()
    |> to_float()
  end

  @doc """
  What planning the project cost: the usages of the cycles with role `plan`, which sit on the
  first task of each plan, plus the responses of plans that were REFUSED (`PlanningRun`: no
  task to sit on, FAB-407.12). They never pass through a `[:factory, :dispatch, :stop]` event, so
  the autopilot reads them here when it is enabled (and they stay out of `task_spent/1` and of
  the per-task mean, which would otherwise carry the planner's bill).
  """
  @spec planning_spent(term()) :: float()
  def planning_spent(project_id) do
    written =
      from(t in Task,
        join: c in assoc(t, :cycles),
        join: d in assoc(c, :dispatches),
        join: u in assoc(d, :usages),
        where: t.project_id == ^project_id and c.role == "plan",
        select: sum(u.cost_usd)
      )
      |> Repo.one()
      |> to_float()

    written + refused_planning_spent(project_id)
  end

  # Plans that were refused wrote no task to hang their cost on: it sits in `planning_runs`.
  defp refused_planning_spent(project_id) do
    from(r in PlanningRun, where: r.project_id == ^project_id, select: sum(r.cost_usd))
    |> Repo.one()
    |> to_float()
  end

  @doc """
  The costs of the given tasks that are `done` now — the round's own measurement, used before
  falling back to the project history.
  """
  @spec done_costs_of([{integer(), number()}]) :: [float()]
  def done_costs_of([]), do: []

  def done_costs_of(spend_by_task) do
    ids = Enum.map(spend_by_task, &elem(&1, 0))
    done = from(t in Task, where: t.id in ^ids and t.status == :done, select: t.id) |> Repo.all()

    for {id, spent} <- spend_by_task, id in done, do: spent / 1
  end

  @doc """
  Checks whether a task may be dispatched AGAIN. The cap is the smaller of the fraction of the
  autopilot's spend cap and 10 times the project's mean task cost (fraction only when there is
  no history). Without an enabled autopilot there is no declared cap, so nothing is checked.
  Asked only BEFORE launching; it never touches a dispatch in flight.
  """
  @spec check_redispatch(Task.t()) :: Budget.decision()
  def check_redispatch(%Task{} = task) do
    case redispatch_cap(task) do
      nil -> :ok
      cap -> Budget.check_task(task_spent(task.id), cap)
    end
  end

  @doc """
  The cap `check_redispatch/1` compares the task's spend with, or `nil` when no autopilot is
  enabled (no declared cap, nothing to check). Public so the motive of a stop can quote it.
  """
  @spec redispatch_cap(Task.t()) :: float() | nil
  def redispatch_cap(%Task{} = task) do
    case autopilot_state(task.project_id) do
      %{enabled?: true, spend_cap: cap} ->
        mean =
          case done_task_costs(task.project_id) do
            [] -> nil
            costs -> Budget.estimate_next_task(costs)
          end

        Budget.redispatch_cap(cap, mean)

      _no_cap ->
        nil
    end
  end

  defp autopilot_state(project_id) do
    case GenServer.whereis(Server.name(project_id)) do
      nil -> nil
      pid -> Server.state(pid)
    end
  catch
    :exit, _ -> nil
  end

  defp to_float(nil), do: 0.0
  defp to_float(%Decimal{} = d), do: Decimal.to_float(d)
  defp to_float(n), do: n / 1
end
