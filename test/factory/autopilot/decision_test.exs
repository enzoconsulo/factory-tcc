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

  describe "decide/1 — the budget is asked BEFORE launching the round" do
    test "spent 15 of 20, mean 7: the next task does not fit, stops" do
      situation = base(%{spend_cap: 20.0, total_spent: 15.0, round_costs: [7.0]})

      assert Decision.decide(situation) == {:stop, :budget}

      assert Decision.budget_message(situation) ==
               "the next task, estimated at US$ 7.00, does not fit: spent 15.00 of 20.00"
    end

    test "spent 15 of 20, mean 3: fits, continues" do
      situation = base(%{spend_cap: 20.0, total_spent: 15.0, round_costs: [3.0]})

      assert Decision.decide(situation) == :continue
    end

    test "a round with no measurement uses the project history (0.33)" do
      situation =
        base(%{spend_cap: 20.0, total_spent: 19.0, round_costs: [], history_costs: [0.33]})

      assert Decision.decide(situation) == :continue

      too_much = %{situation | total_spent: 19.9}
      assert Decision.budget_message(too_much) =~ "estimated at US$ 0.33"
    end

    test "no round and no history: falls back to the declared default" do
      situation = base(%{spend_cap: 20.0, total_spent: 19.9})

      assert Decision.decide(situation) == {:stop, :budget}
      assert Decision.budget_message(situation) =~ "estimated at US$ 0.36"
    end

    test "a project with no history launches its first round under a 5 dollar cap" do
      situation = base(%{spend_cap: 5.0, total_spent: 0.0, rounds_done: 0})

      assert Decision.decide(situation) == :continue
    end

    test "money already over the cap is still the spend_cap safety net" do
      assert Decision.decide(base(%{spend_cap: 20.0, total_spent: 20.0, round_costs: [1.0]})) ==
               {:stop, :spend_cap}
    end

    test "the round's mean beats the history" do
      situation =
        base(%{spend_cap: 20.0, total_spent: 15.0, round_costs: [3.0], history_costs: [9.0]})

      assert Decision.decide(situation) == :continue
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

    test "replanning wins over an empty queue: the substitutes are about to exist" do
      situation = base(%{ready_task?: false, replan_requested?: true})

      assert Decision.decide(situation) == {:stop, :replanning}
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

  describe "tasks in flight reserve their estimate (FAB-407.5)" do
    # Default estimate: US$ 0.36 per task.
    test "no room for another and something in flight: :hold" do
      situation = base(%{spend_cap: 1.0, total_spent: 0.5, in_flight: 1})
      assert Decision.decide(situation) == :hold
    end

    test "the same numbers with nothing in flight: {:stop, :budget}" do
      situation = base(%{spend_cap: 1.0, total_spent: 0.7, in_flight: 0})
      assert Decision.decide(situation) == {:stop, :budget}
    end

    test "the reservation is what makes it hold (without it 0.5 + 0.36 fits)" do
      assert Decision.decide(base(%{spend_cap: 1.0, total_spent: 0.5, in_flight: 0})) == :continue
      assert Decision.decide(base(%{spend_cap: 1.0, total_spent: 0.5, in_flight: 1})) == :hold
    end

    test "the spend cap already reached stops even with tasks in flight" do
      situation = base(%{spend_cap: 1.0, total_spent: 1.0, in_flight: 2})
      assert Decision.decide(situation) == {:stop, :spend_cap}
    end

    test "rounds_done + in_flight at the max: :hold with flight, {:stop, :max_rounds} without" do
      assert Decision.decide(base(%{max_rounds: 4, rounds_done: 2, in_flight: 2})) == :hold

      assert Decision.decide(base(%{max_rounds: 4, rounds_done: 4, in_flight: 0})) ==
               {:stop, :max_rounds}
    end

    test "a missing in_flight is 0" do
      assert Decision.decide(base()) == :continue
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

  describe "the machine and the quota only REDUCE what is launched (FAB-503.4)" do
    test "memory short with something in flight: :hold" do
      situation = base(%{in_flight: 1, capacity: %{memory_room: 0, quota_room: nil}})
      assert Decision.decide(situation) == :hold
    end

    test "memory short with nothing in flight: wait 30 s and look again, not a stop" do
      situation = base(%{in_flight: 0, capacity: %{memory_room: 0, quota_room: nil}})
      assert Decision.decide(situation) == {:wait, 30_000}
      assert Decision.capacity_wait_ms() == 30_000
    end

    test "utilisation above the hold (quota_room 0): :hold in flight, wait when empty" do
      held = %{memory_room: nil, quota_room: 0}
      assert Decision.decide(base(%{in_flight: 2, capacity: held})) == :hold
      assert Decision.decide(base(%{in_flight: 0, capacity: held})) == {:wait, 30_000}
    end

    test "no capacity data does not hold: neither a missing map nor nil rooms" do
      assert Decision.decide(base()) == :continue
      assert Decision.decide(base(%{capacity: %{memory_room: nil, quota_room: nil}})) == :continue
      assert Decision.batch_size(base(%{capacity: %{}})) == Decision.batch_size(base())
    end

    test "the batch is the minimum of budget, rounds and capacity" do
      roomy = base(%{max_rounds: 100, rounds_done: 0, total_spent: 0.0})
      assert Decision.batch_size(roomy) > 3

      assert Decision.batch_size(Map.put(roomy, :capacity, %{memory_room: 2})) == 2
      assert Decision.batch_size(Map.put(roomy, :capacity, %{memory_room: 5, wall_room: 1})) == 1
      assert Decision.batch_size(Map.put(roomy, :capacity, %{quota_room: 0})) == 0
    end

    test "a stop reason still beats the capacity: budget gone and nothing in flight stops" do
      situation =
        base(%{spend_cap: 1.0, total_spent: 0.7, in_flight: 0, capacity: %{memory_room: 0}})

      assert Decision.decide(situation) == {:stop, :budget}
    end
  end

  # R-F8 / FAB-704.7: "foundation only" — the autopilot launches only the foundation layer (the
  # tasks with no dependency and the substitutes that descend from them) and stops once every one
  # of them is terminal.
  describe "foundation_only — the brake that stops after the foundation layer" do
    defp plan_task(id, status, opts \\ []) do
      %{
        id: id,
        status: status,
        dependencies: Keyword.get(opts, :on, []),
        replanned_from_id: Keyword.get(opts, :from)
      }
    end

    defp with_foundation(tasks, only?) do
      base(%{foundation_only?: only?, foundation: Decision.foundation(tasks)})
    end

    test "1: T-001 ready, T-002 depends on it: only T-001 is launchable" do
      tasks = [plan_task(1, :ready), plan_task(2, :ready, on: [1])]
      situation = with_foundation(tasks, true)

      assert Decision.decide(situation) == :continue
      assert Decision.launchable(situation, tasks) == [1]
      # Without the option the whole ready set is launchable.
      assert Decision.launchable(with_foundation(tasks, false), tasks) == [1, 2]
    end

    test "1: T-001 done and T-002 ready: stops with :foundation_done (without the option: continues)" do
      tasks = [plan_task(1, :done), plan_task(2, :ready, on: [1])]

      assert Decision.decide(with_foundation(tasks, true)) == {:stop, :foundation_done}
      assert Decision.decide(with_foundation(tasks, false)) == :continue
      assert Decision.launchable(with_foundation(tasks, false), tasks) == [2]
    end

    test "2: the substitutes of a foundation task are in the layer" do
      tasks = [
        plan_task(1, :cancelled),
        plan_task(11, :ready, from: 1),
        plan_task(12, :backlog, from: 1, on: [11]),
        plan_task(2, :backlog, on: [12])
      ]

      situation = with_foundation(tasks, true)
      assert Decision.decide(situation) == :continue
      assert Decision.launchable(situation, tasks) == [11]
      assert Enum.sort(situation.foundation.ids) == [1, 11, 12]

      # The first substitute done, the second (which depends on it) still to run: not finished.
      half = [plan_task(1, :cancelled), plan_task(11, :done, from: 1)] ++ Enum.drop(tasks, 2)
      assert Decision.decide(with_foundation(half, true)) == :continue

      all_terminal = [
        plan_task(1, :cancelled),
        plan_task(11, :done, from: 1),
        plan_task(12, :blocked, from: 1, on: [11]),
        plan_task(2, :ready, on: [12])
      ]

      assert Decision.decide(with_foundation(all_terminal, true)) == {:stop, :foundation_done}

      assert Decision.foundation_message(with_foundation(all_terminal, true)) ==
               "foundation layer finished: 1 done, 1 blocked"
    end

    test "a substitute of a task that depends on the foundation is not in the layer" do
      tasks = [
        plan_task(1, :done),
        plan_task(2, :cancelled, on: [1]),
        plan_task(21, :ready, from: 2, on: [1])
      ]

      situation = with_foundation(tasks, true)
      assert situation.foundation.ids == [1]
      assert Decision.decide(situation) == {:stop, :foundation_done}
    end

    test "replanning comes first: a foundation task blocked while the planner splits it" do
      tasks = [plan_task(1, :blocked), plan_task(2, :backlog, on: [1])]
      situation = %{with_foundation(tasks, true) | replan_requested?: true}

      assert Decision.decide(situation) == {:stop, :replanning}
    end

    test "a situation without the foundation keys decides as before" do
      assert Decision.decide(base()) == :continue
    end
  end

  # R-F12 / FAB-704.8: "foundation and then continue" — the verdict of the foundation layer and
  # the turn to the long run, with its own caps counted from zero.
  describe "the foundation verdict and the turn to the long run" do
    defp coded(id, code, status, opts \\ []) do
      %{
        id: id,
        code: code,
        status: status,
        dependencies: Keyword.get(opts, :on, []),
        replanned_from_id: Keyword.get(opts, :from)
      }
    end

    @counters %{
      spend_cap: 2.0,
      max_rounds: 5,
      total_spent: 1.3,
      rounds_done: 3,
      rounds_without_progress: 1
    }

    test "the layer all done and clean passes; the long run starts with its caps from zero" do
      tasks = [coded(1, "T-001", :done), coded(2, "T-002", :ready, on: [1])]

      assert Decision.foundation_verdict(tasks, %{}) == :passed

      turned = Decision.turn_to_long_run(@counters, %{spend_cap: 50.0, max_rounds: 20})

      assert turned.spend_cap == 50.0
      assert turned.max_rounds == 20
      assert turned.total_spent == 0
      assert turned.rounds_done == 0
      assert turned.rounds_without_progress == 0
      refute turned.foundation_only?
      assert turned.foundation_verdict == %{passed?: true, detail: nil, spent: 1.3, rounds: 3}
    end

    test "one blocked task of the layer fails, naming it" do
      tasks = [
        coded(1, "T-001", :blocked),
        coded(3, "T-003", :done),
        coded(2, "T-002", :backlog, on: [1])
      ]

      assert Decision.foundation_verdict(tasks, %{}) == {:failed, "T-001 blocked"}
    end

    test "a substitute anywhere in the project fails, naming both tasks" do
      # The whole layer is done: only rule (d) can fail it.
      tasks = [
        coded(1, "T-001", :done),
        coded(2, "T-002", :cancelled, on: [1]),
        coded(21, "T-021", :ready, from: 2, on: [1])
      ]

      assert Decision.foundation_verdict(tasks, %{}) == {:failed, "T-021 replaces T-002"}
    end

    test "a cancelled foundation task replaced by a done substitute reads as the substitute" do
      tasks = [coded(1, "T-001", :cancelled), coded(12, "T-012", :done, from: 1)]

      assert Decision.foundation_verdict(tasks, %{}) == {:failed, "T-012 replaces T-001"}
    end

    test "an environment wall counted on a layer task fails even though it ended done" do
      tasks = [coded(1, "T-001", :done), coded(2, "T-002", :ready, on: [1])]

      assert Decision.foundation_verdict(tasks, %{1 => 1}) ==
               {:failed, "environment wall on T-001"}

      # A wall on a task outside the layer is not the foundation's.
      assert Decision.foundation_verdict(tasks, %{2 => 3}) == :passed
    end

    test "a layer task cancelled with no substitute is not done" do
      tasks = [coded(1, "T-001", :done), coded(3, "T-003", :cancelled)]

      assert Decision.foundation_verdict(tasks, %{}) == {:failed, "T-003 cancelled"}
    end

    test "every failure is listed, in order of the code" do
      tasks = [coded(3, "T-003", :blocked), coded(1, "T-001", :done)]

      assert Decision.foundation_verdict(tasks, %{1 => 2}) ==
               {:failed, "environment wall on T-001; T-003 blocked"}
    end

    test "the long run caps: both or neither, one alone is an error" do
      assert Decision.enable_then(nil, nil) == {:ok, nil}
      assert Decision.enable_then(50.0, 20) == {:ok, %{spend_cap: 50.0, max_rounds: 20}}
      assert Decision.enable_then(50.0, nil) == {:error, [:then_incomplete]}
      assert Decision.enable_then(nil, 20) == {:error, [:then_incomplete]}
      assert Decision.enable_then(0, 20) == {:error, [:then_incomplete]}
    end
  end

  describe "the elastic limit: down in a ladder, up slowly (FAB-503.7)" do
    # A heartbeat reading for plan 7, `in_flight` in flight and `free` MB free (floor 1000,
    # 1200 per session, the defaults).
    defp reading(in_flight, free, grow? \\ true) do
      %{
        plan: 7,
        in_flight: in_flight,
        free_mb: free,
        room: Factory.Capacity.memory_room(free),
        below_floor?: Factory.Capacity.below_floor?(free),
        grow?: grow?
      }
    end

    defp readings(elastic, list), do: Enum.reduce(list, elastic, &Decision.memory_reading(&2, &1))

    @plenty 20_000

    test "three walls in a row with plan 7: 3, 1, 1 (each wall halves the CURRENT limit)" do
      limits =
        Decision.elastic()
        |> Stream.iterate(&Decision.shrink_on_wall(&1, 7))
        |> Enum.take(4)
        |> Enum.map(& &1.limit)

      assert limits == [nil, 3, 1, 1]
    end

    test "then each finished task gives one slot back, until the limit lifts at the plan" do
      floor = Enum.reduce(1..3, Decision.elastic(), fn _, e -> Decision.shrink_on_wall(e, 7) end)

      limits =
        floor
        |> Stream.iterate(&Decision.grow_on_task(&1, 7, true))
        |> Enum.take(7)
        |> Enum.map(& &1.limit)

      assert limits == [1, 2, 3, 4, 5, 6, nil]
      assert Decision.grow_on_task(Decision.elastic(), 7, true) == Decision.elastic()
    end

    test "room in 3 heartbeats in a row gives one slot; 2 and then one without room does not" do
      at_one = %{Decision.elastic() | limit: 1}

      assert readings(at_one, List.duplicate(reading(1, @plenty), 3)).limit == 2

      two_and_none = [reading(1, @plenty), reading(1, @plenty), reading(1, 2_000)]
      assert readings(at_one, two_and_none).limit == 1
      assert readings(at_one, two_and_none ++ [reading(1, @plenty)]).limit == 1
      assert readings(at_one, two_and_none ++ List.duplicate(reading(1, @plenty), 3)).limit == 2
    end

    test "room means room for the sessions in flight plus one (memory_room >= in_flight + 1)" do
      at_two = %{Decision.elastic() | limit: 2}
      # 1000 + 2 x 1200 + change: room 2 with 2 in flight is not enough.
      assert readings(at_two, List.duplicate(reading(2, 3_500), 3)).limit == 2
      assert readings(at_two, List.duplicate(reading(2, 4_700), 3)).limit == 3
    end

    test "no sawtooth: after a descent two readings count for nothing, then three are needed" do
      fallen = Decision.shrink_on_wall(%{Decision.elastic() | limit: 2}, 7)
      assert fallen.limit == 1

      for count <- 1..4 do
        assert readings(fallen, List.duplicate(reading(1, @plenty), count)).limit == 1,
               "grew after #{count} readings"
      end

      assert readings(fallen, List.duplicate(reading(1, @plenty), 5)).limit == 2
    end

    test "memory below the floor with sessions in flight: down to what is in flight, at once" do
      e = Decision.memory_guard(Decision.elastic(), 7, 2, 900, true)
      assert {e.limit, e.why, e.cooldown} == {2, {:memory, 900}, 2}

      # Nothing in flight, or already at or below it: nothing changes.
      assert Decision.memory_guard(Decision.elastic(), 7, 0, 900, true) == Decision.elastic()
      assert Decision.memory_guard(e, 7, 2, 800, true) == e
      assert Decision.memory_guard(Decision.elastic(), 7, 2, 5_000, false) == Decision.elastic()
      assert Decision.memory_reading(Decision.elastic(), reading(3, 900)).limit == 3
    end

    test "with the toggle off neither a finished task nor room gives anything back" do
      at_one = %{Decision.elastic() | limit: 1}

      assert Decision.grow_on_task(at_one, 7, false) == at_one
      assert readings(at_one, List.duplicate(reading(1, @plenty, false), 6)).limit == 1
    end

    test "never above the plan, and without a limit there is nothing to grow" do
      assert Decision.grow_on_task(%{Decision.elastic() | limit: 6}, 7, true).limit == nil
      assert readings(Decision.elastic(), List.duplicate(reading(1, @plenty), 6)).limit == nil
    end

    test "the panel text says the limit, the ceiling and why" do
      e = %{Decision.elastic() | limit: 3, why: {:walls, 1}}
      assert Decision.capacity_message(e, 7) == "capacity 3 of 7 after 1 wall"

      assert Decision.capacity_message(%{e | why: {:growing, :task}}, 7) ==
               "growing: 3 of 7, a task finished"
    end
  end
end
