defmodule Factory.Autopilot.Decision do
  @moduledoc """
  The autopilot's decision table: continue, sleep or stop — pure and testable.

  No database, no process, no timers. The caller (`Factory.Autopilot.Server`) consults it only
  BETWEEN rounds; there is no parameter describing a round in progress, which is how the code
  guarantees that disabling never cuts work in flight.

  `enable/2` requires both brakes: a **total spend cap** and a **maximum number of rounds**.

  ## The ORDER of `decide/1` is the rule

  1. **disabled** — the user asked to stop. Beats everything, including the quota.
  2. **quota hit** — the ONLY non-stop: sleep until the announced time (`nil` when unknown;
     whoever rearms picks the backoff). Checked before every stop reason below, because a
     quota hit makes the round finish nothing and would otherwise look like a stall or failure.
  3. **replanning requested** — the planner, not the autopilot, decides the new size. It
     comes BEFORE "no ready task": the task being split is already out of the queue, and
     "nothing left to do" would hide that substitutes are about to exist.
  4. **no ready task** — nothing left to do; end of work, not a failure.
  5. **two consecutive rounds without finishing anything** — spinning without output.
  6. **failure** — an error the round cannot absorb.
  7. **spend cap reached** (the safety net: money already spent) -> stop.
  8. **no new task fits** (`Factory.Budget.fit_batch/4`), asked BEFORE launching, estimated by
     the cascade round mean -> project history -> default. Every task in flight reserves one
     estimate. Nothing in flight -> stop (`:budget`); something in flight -> `:hold`.
  9. **max rounds reached** (`rounds_done + in_flight`): nothing in flight -> stop
     (`:max_rounds`); something in flight -> `:hold`.
  10. **no capacity** (FAB-503.4): the machine and the quota only REDUCE the declared ceiling.
      `capacity` carries rooms (`nil` or absent = no limit): `memory_room` (sessions that fit
      in the free memory now), `quota_room` (one at a time once the last known utilisation
      passed the hold) and `wall_room` (slots left after a quota wall). Any room at 0: something in
      flight -> `:hold`; nothing in flight -> `{:wait, capacity_wait_ms()}`, look again — it
      is NOT a stop reason.

  `:hold` means "launch nothing, wait": the tasks in flight are not cut, and the end of any of
  them asks again, so a slot that opens is refilled without waiting for the whole batch.
  """

  alias Factory.Budget

  @typedoc "Why the autopilot stopped."
  @type stop_reason ::
          :disabled
          | :no_ready_task
          | :replanning
          | :stalled
          | :failure
          | :spend_cap
          | :budget
          | :max_rounds

  @typedoc "Continue, hold (wait for what is in flight), sleep until a time, or stop."
  @type decision ::
          :continue
          | :hold
          | {:wait, pos_integer()}
          | {:sleep, DateTime.t() | nil}
          | {:stop, stop_reason()}

  @typedoc "Admission rooms (FAB-503.4); `nil` or absent means unlimited. See rule 10."
  @type capacity :: %{
          optional(:memory_room) => non_neg_integer() | nil,
          optional(:quota_room) => non_neg_integer() | nil,
          optional(:wall_room) => non_neg_integer() | nil
        }

  @typedoc "What is known about the quota — same shape as `Factory.Quota.state/1`."
  @type quota :: %{hit?: boolean(), reopens_at: DateTime.t() | nil}

  @typedoc "What is known when one round has ended and the next has not started."
  @type situation :: %{
          enabled?: boolean(),
          spend_cap: number(),
          max_rounds: pos_integer(),
          total_spent: number(),
          rounds_done: non_neg_integer(),
          rounds_without_progress: non_neg_integer(),
          ready_task?: boolean(),
          replan_requested?: boolean(),
          failed?: boolean(),
          quota: quota(),
          round_costs: [number()],
          history_costs: [number()],
          in_flight: non_neg_integer(),
          capacity: capacity()
        }

  @stall_threshold 2
  @capacity_wait_ms :timer.seconds(30)

  @doc "How long to wait before looking again when there is no capacity and nothing in flight."
  @spec capacity_wait_ms() :: pos_integer()
  def capacity_wait_ms, do: @capacity_wait_ms

  @doc "How many consecutive rounds without finishing anything count as a stall."
  @spec stall_threshold() :: pos_integer()
  def stall_threshold, do: @stall_threshold

  @doc """
  Enables the autopilot with both MANDATORY brakes. Refuses, naming what is missing, when one
  is absent or not a real cap (zero or negative).

  ## Examples

      iex> Factory.Autopilot.Decision.enable(50.0, 20)
      {:ok, %{spend_cap: 50.0, max_rounds: 20}}

      iex> Factory.Autopilot.Decision.enable(nil, 20)
      {:error, [:no_spend_cap]}

      iex> Factory.Autopilot.Decision.enable(nil, nil)
      {:error, [:no_spend_cap, :no_max_rounds]}
  """
  @spec enable(number() | nil, pos_integer() | nil) ::
          {:ok, %{spend_cap: number(), max_rounds: pos_integer()}}
          | {:error, [:no_spend_cap | :no_max_rounds, ...]}
  def enable(spend_cap, max_rounds) do
    missing =
      [{spend_cap, :no_spend_cap}, {max_rounds, :no_max_rounds}]
      |> Enum.filter(fn {number, _reason} -> absent?(number) end)
      |> Enum.map(fn {_number, reason} -> reason end)

    case missing do
      [] -> {:ok, %{spend_cap: spend_cap, max_rounds: max_rounds}}
      reasons -> {:error, reasons}
    end
  end

  defp absent?(number), do: is_nil(number) or number <= 0

  @doc """
  The decision for the NEXT round. See `@moduledoc` for the order, which is the rule.

  ## Examples

      iex> situation = %{
      ...>   enabled?: true, spend_cap: 50.0, max_rounds: 20,
      ...>   total_spent: 10.0, rounds_done: 3, rounds_without_progress: 0,
      ...>   ready_task?: true, replan_requested?: false, failed?: false,
      ...>   quota: %{hit?: false, reopens_at: nil}
      ...> }
      iex> Factory.Autopilot.Decision.decide(situation)
      :continue
  """
  @spec decide(situation()) :: decision()
  def decide(situation) do
    cond do
      not situation.enabled? -> {:stop, :disabled}
      situation.quota.hit? -> {:sleep, situation.quota.reopens_at}
      true -> check_stops(situation)
    end
  end

  # Rules 3 to 6, in order. Split from `decide/1` only to satisfy Credo's complexity limit.
  defp check_stops(situation) do
    cond do
      situation.replan_requested? ->
        {:stop, :replanning}

      not situation.ready_task? ->
        {:stop, :no_ready_task}

      situation.rounds_without_progress >= @stall_threshold ->
        {:stop, :stalled}

      situation.failed? ->
        {:stop, :failure}

      true ->
        check_brakes(situation)
    end
  end

  # Rules 7 to 9: the brakes. The `>=` stays as the safety net; the budget check is the one
  # that normally fires, before the money is spent.
  defp check_brakes(situation) do
    cond do
      situation.total_spent >= situation.spend_cap -> {:stop, :spend_cap}
      budget_room(situation) == 0 -> hold_or_stop(situation, :budget)
      round_room(situation) == 0 -> hold_or_stop(situation, :max_rounds)
      capacity_room(situation) == 0 -> hold_or_wait(situation)
      true -> :continue
    end
  end

  defp hold_or_stop(situation, reason) do
    if in_flight(situation) > 0, do: :hold, else: {:stop, reason}
  end

  defp hold_or_wait(situation) do
    if in_flight(situation) > 0, do: :hold, else: {:wait, @capacity_wait_ms}
  end

  @doc """
  How many NEW builders the next launch may start: the smallest of what fits in the budget
  (every task in flight reserves an estimate), in the round limit and in the capacity (rule
  10). 0 when none.
  """
  @spec batch_size(situation()) :: non_neg_integer()
  def batch_size(situation) do
    brakes = min(budget_room(situation), round_room(situation))

    case capacity_room(situation) do
      nil -> brakes
      room -> min(brakes, room)
    end
  end

  # The smallest known room of `capacity`, or nil when none is known (no limit).
  defp capacity_room(situation) do
    situation
    |> Map.get(:capacity, %{})
    |> Map.take([:memory_room, :quota_room, :wall_room])
    |> Map.values()
    |> Enum.filter(&is_integer/1)
    |> Enum.min(fn -> nil end)
  end

  defp budget_room(situation) do
    estimate = Budget.estimate_next_task(estimate_costs(situation))
    Budget.fit_batch(situation.total_spent, situation.spend_cap, estimate, in_flight(situation))
  end

  defp round_room(situation) do
    max(situation.max_rounds - situation.rounds_done - in_flight(situation), 0)
  end

  defp in_flight(situation), do: Map.get(situation, :in_flight, 0)

  defp estimate_costs(situation) do
    Budget.cascade(Map.get(situation, :round_costs, []), Map.get(situation, :history_costs, []))
  end

  @doc "The readable reason for `{:stop, :budget}`, with the estimate used."
  @spec budget_message(situation()) :: String.t()
  def budget_message(situation) do
    Budget.explain(situation.total_spent, situation.spend_cap, estimate_costs(situation))
  end
end
