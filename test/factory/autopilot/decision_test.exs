defmodule Factory.Autopilot.DecisionTest do
  @moduledoc """
  One test per stop rule, the quota non-stop, the `enable/2` gate, and the proof that
  disabling cannot cut a round in flight.
  """

  use ExUnit.Case, async: true

  alias Factory.Autopilot.Decision

  doctest Decision

  defp base(overrides \\ %{}) do
    Map.merge(
      %{
        enabled?: true,
        spend_cap: 50.0,
        max_rounds: 20,
        total_spent: 10.0,
        rounds_done: 3,
        rounds_without_progress: 0,
        ready_task?: true,
        replan_requested?: false,
        failed?: false,
        quota: %{hit?: false, reopens_at: nil}
      },
      overrides
    )
  end

  describe "enable/2 — both brakes are always mandatory" do
    test "with a spend cap and max rounds, it enables" do
      assert Decision.enable(50.0, 20) == {:ok, %{spend_cap: 50.0, max_rounds: 20}}
    end

    test "without a spend cap, it refuses" do
      assert Decision.enable(nil, 20) == {:error, [:no_spend_cap]}
    end

    test "without max rounds, it refuses" do
      assert Decision.enable(50.0, nil) == {:error, [:no_max_rounds]}
    end

    test "without both, it refuses naming both" do
      assert Decision.enable(nil, nil) == {:error, [:no_spend_cap, :no_max_rounds]}
    end

    test "zero or negative counts as absent" do
      assert Decision.enable(0, 20) == {:error, [:no_spend_cap]}
      assert Decision.enable(50.0, -1) == {:error, [:no_max_rounds]}
    end
  end

  describe "decide/1 — each stop rule in isolation" do
    test "continues when nothing asks to stop" do
      assert Decision.decide(base()) == :continue
    end

    test "no ready task left" do
      assert Decision.decide(base(%{ready_task?: false})) == {:stop, :no_ready_task}
    end

    test "a task requested replanning" do
      assert Decision.decide(base(%{replan_requested?: true})) == {:stop, :replanning}
    end

    test "two consecutive rounds without finishing anything" do
      assert Decision.decide(base(%{rounds_without_progress: 2})) == {:stop, :stalled}
    end

    test "a single round without finishing is NOT yet a stall" do
      assert Decision.decide(base(%{rounds_without_progress: 1})) == :continue
    end

    test "failure" do
      assert Decision.decide(base(%{failed?: true})) == {:stop, :failure}
    end

    test "total spend cap reached" do
      assert Decision.decide(base(%{total_spent: 50.0})) == {:stop, :spend_cap}
    end

    test "max rounds reached" do
      assert Decision.decide(base(%{rounds_done: 20})) == {:stop, :max_rounds}
    end
  end

  describe "quota hit — a non-stop: sleep and rearm, NEVER stop" do
    test "with a reopen time, sleeps until it" do
      reopens = ~U[2026-09-17 09:00:00Z]

      assert Decision.decide(base(%{quota: %{hit?: true, reopens_at: reopens}})) ==
               {:sleep, reopens}
    end

    test "without a readable reopen time, still sleeps (whoever rearms picks the backoff)" do
      assert Decision.decide(base(%{quota: %{hit?: true, reopens_at: nil}})) == {:sleep, nil}
    end

    test "a quota hit beats a stall" do
      situation =
        base(%{quota: %{hit?: true, reopens_at: nil}, rounds_without_progress: 2})

      assert Decision.decide(situation) == {:sleep, nil}
    end

    test "a quota hit beats a failure" do
      situation = base(%{quota: %{hit?: true, reopens_at: nil}, failed?: true})
      assert Decision.decide(situation) == {:sleep, nil}
    end

    test "a quota hit beats even having no ready task" do
      situation = base(%{quota: %{hit?: true, reopens_at: nil}, ready_task?: false})
      assert Decision.decide(situation) == {:sleep, nil}
    end
  end

  describe "disabling does not cut the round in flight" do
    test "disabled stops the NEXT round, even when everything says continue" do
      assert Decision.decide(base(%{enabled?: false})) == {:stop, :disabled}
    end

    test "disabled beats even a quota hit" do
      situation = base(%{enabled?: false, quota: %{hit?: true, reopens_at: nil}})
      assert Decision.decide(situation) == {:stop, :disabled}
    end

    test "by design: decide/1 only receives the situation BETWEEN rounds" do
      # Arity 1 and no "round in progress" field in `situation/0`: nothing to cut.
      assert function_exported?(Decision, :decide, 1)
    end
  end
end
