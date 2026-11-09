defmodule Factory.Canary.QuotaWait do
  @moduledoc """
  The canary and the quota wall (FAB-707.24). A canary command is hours long and spends
  subscription quota; when the provider answers `{:error, {:quota, reopens_at}}` the execution
  that hit the wall is NOT a measurement (it would score 0 and bias the arm), so it must not
  count: the command sleeps until `reopens_at` plus `Factory.Quota.margin/0` (without a readable
  time, `Factory.Quota.exponential_backoff/3` capped at 1 h) and REPEATS that same execution.

  Budget per command, shared by all its executions: `:max_waits` (default 6) and `:max_wait_ms`
  (default 26 h of total sleeping). Past either one the command aborts with
  `Factory.Canary.QuotaWait.Exhausted` (non-zero exit under mix), never with a partial grade.

  `:sleep` (a one-argument function of milliseconds, default `Process.sleep/1`) is injectable so
  tests do not sleep for real.
  """

  alias Factory.Quota

  defmodule Exhausted do
    @moduledoc "The wait budget is spent: the canary aborts instead of grading a partial run."
    defexception [:message]
  end

  @default_max_waits 6
  @default_max_wait_ms :timer.hours(26)
  @backoff_cap :timer.hours(1)

  @doc "Puts a fresh wait budget in `opts` (kept when `opts` already carries one)."
  @spec with_budget(keyword()) :: keyword()
  def with_budget(opts) do
    if Keyword.has_key?(opts, :quota_budget),
      do: opts,
      else: Keyword.put(opts, :quota_budget, :atomics.new(2, []))
  end

  @doc """
  Signals from inside an execution that the provider hit the quota wall; `run/2` catches it.
  """
  @spec wall!(term()) :: no_return()
  def wall!(reopens_at), do: throw({:canary_quota_wall, reopens_at})

  @doc "Runs `fun`; each time it signals a wall, waits it out and runs it again."
  @spec run(keyword(), (-> result)) :: result when result: var
  def run(opts, fun) do
    opts = with_budget(opts)

    try do
      fun.()
    catch
      :throw, {:canary_quota_wall, reopens_at} ->
        wait!(opts, reopens_at)
        run(opts, fun)
    end
  end

  defp wait!(opts, reopens_at) do
    budget = Keyword.fetch!(opts, :quota_budget)
    max_waits = Keyword.get(opts, :max_waits, @default_max_waits)
    max_ms = Keyword.get(opts, :max_wait_ms, @default_max_wait_ms)
    waits = :atomics.get(budget, 1)
    spent = :atomics.get(budget, 2)
    at = Quota.reopen_time(reopens_at)
    delay = delay(at, waits)

    cond do
      waits >= max_waits ->
        raise Exhausted,
          message:
            "canary aborted: the quota wall was hit again after #{waits} waits " <>
              "(limit #{max_waits}); no partial grade is reported"

      spent + delay > max_ms ->
        raise Exhausted,
          message:
            "canary aborted: waiting out the quota wall would take #{minutes(spent + delay)} min " <>
              "in total (limit #{minutes(max_ms)} min); no partial grade is reported"

      true ->
        :atomics.put(budget, 1, waits + 1)
        :atomics.put(budget, 2, spent + delay)
        IO.puts("canary: quota wall: sleeping until #{describe(at, delay)} (+margin)")
        Keyword.get(opts, :sleep, &Process.sleep/1).(delay)
    end
  end

  defp delay(nil, waits),
    do: Quota.exponential_backoff(waits, :timer.minutes(1), @backoff_cap)

  defp delay(at, _waits),
    do: max(DateTime.diff(at, DateTime.utc_now(), :millisecond), 0) + Quota.margin()

  defp describe(nil, delay), do: "~#{minutes(delay)} min from now (reopening time unknown)"
  defp describe(at, _delay), do: Calendar.strftime(at, "%d/%m %H:%M UTC")

  defp minutes(ms), do: div(ms, 60_000)
end
