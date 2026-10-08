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
  3. **no ready task** — nothing left to do; end of work, not a failure.
  4. **replanning requested** — the planner, not the autopilot, decides the new size.
  5. **two consecutive rounds without finishing anything** — spinning without output.
  6. **failure** — an error the round cannot absorb.
  7. **spend cap reached**.
  8. **max rounds reached**.
  """

  @typedoc "Why the autopilot stopped."
  @type stop_reason ::
          :disabled
          | :no_ready_task
          | :replanning
          | :stalled
          | :failure
          | :spend_cap
          | :max_rounds

  @typedoc "Continue, sleep until a time (`nil` = unknown), or stop with a reason."
  @type decision :: :continue | {:sleep, DateTime.t() | nil} | {:stop, stop_reason()}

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
          quota: quota()
        }

  @stall_threshold 2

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
      not situation.ready_task? ->
        {:stop, :no_ready_task}

      situation.replan_requested? ->
        {:stop, :replanning}

      situation.rounds_without_progress >= @stall_threshold ->
        {:stop, :stalled}

      situation.failed? ->
        {:stop, :failure}

      true ->
        check_brakes(situation)
    end
  end

  # Rules 7 and 8: the two mandatory brakes.
  defp check_brakes(situation) do
    cond do
      situation.total_spent >= situation.spend_cap -> {:stop, :spend_cap}
      situation.rounds_done >= situation.max_rounds -> {:stop, :max_rounds}
      true -> :continue
    end
  end
end
