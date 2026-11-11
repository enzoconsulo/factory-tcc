defmodule Factory.Budget do
  @moduledoc """
  Stops a round from STARTING work that does not fit. It never cuts an agent in flight:
  interrupting mid-way costs the same and delivers nothing, so no function here even sees a
  running dispatch — only what has been spent and what the next task should cost.

  Pure: no database, no process. The caller fetches the numbers and applies the decision.

  | cap | what it prevents |
  |---|---|
  | **round** | starting the next task if `spent + estimate` exceeds the cap |
  | **per task** | dispatching the SAME task again, even with round budget left |

  The per-task cap is a FRACTION of the round cap (`default_task_fraction/0`), so it follows
  whatever cap the user declares.

  The estimate calibrates itself: it is the mean cost per COMPLETED TASK measured in this job
  (never per stage, which would underestimate a whole task). With no measurement yet it falls
  back to the declared default of US$ 0.36 per completed task. That number is the top of what
  generated projects were measured to cost per task (US$ 0.14 to 0.36), from token counts, not
  an invoice. Every project this system runs is a generated one, so there is no second constant;
  the earlier US$ 11.04 came from the factory's own much larger tasks and made a 5 dollar cap
  refuse the very first round of a project with no history.
  """

  @default_estimate 0.36

  @default_task_fraction 0.3

  # A task that already cost this many times the mean task is not worth another dispatch.
  @task_mean_multiple 10

  @typedoc "Why the dispatch cannot start."
  @type reason :: :budget | :task_budget

  @typedoc "The decision: start, or stop cleanly with a reason."
  @type decision :: :ok | {:stop, reason()}

  @doc "The declared default for when the job has measured nothing yet (US$ 0.36)."
  @spec default_estimate() :: float()
  def default_estimate, do: @default_estimate

  @doc "How many times the mean task cost a single task may reach before it is not redispatched."
  @spec task_mean_multiple() :: pos_integer()
  def task_mean_multiple, do: @task_mean_multiple

  @doc "The fraction of the round cap used as the per-task cap when the caller declares none."
  @spec default_task_fraction() :: float()
  def default_task_fraction, do: @default_task_fraction

  @doc """
  How much the next task should cost: the mean of `completed_task_costs`, one total per
  completed task (all stages summed). An empty list falls back to the default.

  ## Examples

      iex> Factory.Budget.estimate_next_task([4.0, 6.0])
      5.0

      iex> Factory.Budget.estimate_next_task([])
      0.36
  """
  @spec estimate_next_task([number()]) :: float()
  def estimate_next_task([]), do: @default_estimate

  def estimate_next_task(completed_task_costs) do
    case Enum.sum(completed_task_costs) / length(completed_task_costs) do
      mean when mean > 0 -> mean
      # Costs that all read zero measured nothing: the default stands in, never a free task.
      _zero -> @default_estimate
    end
  end

  @doc """
  The cascade of estimates: the costs measured in the round, else the project's history of
  `done` tasks, else (empty list) the declared default. Returns the list to hand to
  `estimate_next_task/1`.

  ## Examples

      iex> Factory.Budget.cascade([4.0], [0.33])
      [4.0]

      iex> Factory.Budget.cascade([], [0.33])
      [0.33]

      iex> Factory.Budget.cascade([], [])
      []
  """
  @spec cascade([number()], [number()]) :: [number()]
  def cascade([], history_costs), do: history_costs
  def cascade(round_costs, _history_costs), do: round_costs

  @doc "Does the next task FIT in the round cap? `spent + estimate <= cap`."
  @spec fits_round?(number(), number(), number()) :: boolean()
  def fits_round?(spent_so_far, next_estimate, round_cap) do
    spent_so_far + next_estimate <= round_cap
  end

  @doc """
  Decides whether the next task may start, given the round cap. Returns `:ok` or
  `{:stop, :budget}`; it is called BEFORE any dispatch exists, so nothing in flight is affected.

  ## Examples

      iex> Factory.Budget.check_round(60.0, 100.0, [10.0, 10.0])
      :ok

      iex> Factory.Budget.check_round(95.0, 100.0, [10.0])
      {:stop, :budget}
  """
  @spec check_round(number(), number(), [number()]) :: decision()
  def check_round(spent_so_far, round_cap, completed_task_costs \\ []) do
    estimate = estimate_next_task(completed_task_costs)

    if fits_round?(spent_so_far, estimate, round_cap) do
      :ok
    else
      {:stop, :budget}
    end
  end

  @doc """
  How many NEW tasks fit under the cap when `in_flight` tasks are already running, each of them
  reserving one `estimate`: `max(floor((cap - spent - in_flight * estimate) / estimate), 0)`.
  An estimate that is not positive (a history of unpriced or free turns) is replaced by the
  declared default, so a zero never frees the whole batch.

  ## Examples

      iex> Factory.Budget.fit_batch(0.0, 1.0, 0.36, 0)
      2

      iex> Factory.Budget.fit_batch(0.0, 1.0, 0.36, 1)
      1

      iex> Factory.Budget.fit_batch(0.5, 1.0, 0.36, 1)
      0

      iex> Factory.Budget.fit_batch(2.0, 1.0, 0.36, 0)
      0

      iex> Factory.Budget.fit_batch(0.0, 1.0, 0.0, 0)
      2
  """
  @spec fit_batch(number(), number(), number(), non_neg_integer()) :: non_neg_integer()
  def fit_batch(spent, cap, estimate, in_flight) when estimate > 0 do
    max(floor((cap - spent - in_flight * estimate) / estimate), 0)
  end

  def fit_batch(spent, cap, _estimate, in_flight),
    do: fit_batch(spent, cap, @default_estimate, in_flight)

  @doc """
  The cap for REDISPATCHING a task: the smaller of the fraction of the round cap and
  `task_mean_multiple/0` times the mean task cost. With no mean (`nil`), only the fraction.

  ## Examples

      iex> Factory.Budget.redispatch_cap(20.0, 0.5)
      5.0

      iex> Factory.Budget.redispatch_cap(20.0, nil)
      6.0
  """
  @spec redispatch_cap(number(), number() | nil) :: float()
  def redispatch_cap(round_cap, nil), do: task_cap(round_cap)

  def redispatch_cap(round_cap, mean) do
    min(task_cap(round_cap), @task_mean_multiple * mean)
  end

  @doc """
  A readable sentence for a `:budget` stop: what the next task is estimated at and why it
  does not fit.
  """
  @spec explain(number(), number(), [number()]) :: String.t()
  def explain(spent_so_far, round_cap, costs) do
    estimate = estimate_next_task(costs)

    "the next task, estimated at US$ #{money(estimate)}, does not fit: " <>
      "spent #{money(spent_so_far)} of #{money(round_cap)}"
  end

  defp money(number), do: :erlang.float_to_binary(number / 1, decimals: 2)

  @doc """
  The cap a single task may consume: a fraction of the round cap. It catches a task eating most
  of the budget without delivering while the round still has room.

  ## Examples

      iex> Factory.Budget.task_cap(100.0)
      30.0

      iex> Factory.Budget.task_cap(100.0, 0.5)
      50.0
  """
  @spec task_cap(number(), number()) :: float()
  def task_cap(round_cap, fraction \\ @default_task_fraction) do
    round_cap * fraction
  end

  @doc "Does the task still fit in its own cap?"
  @spec fits_task?(number(), number()) :: boolean()
  def fits_task?(task_spent, task_cap) do
    task_spent < task_cap
  end

  @doc """
  Decides whether the SAME task may get another dispatch, independently of the round cap.

  ## Examples

      iex> Factory.Budget.check_task(20.0, 30.0)
      :ok

      iex> Factory.Budget.check_task(31.0, 30.0)
      {:stop, :task_budget}
  """
  @spec check_task(number(), number()) :: decision()
  def check_task(task_spent, task_cap) do
    if fits_task?(task_spent, task_cap) do
      :ok
    else
      {:stop, :task_budget}
    end
  end
end
