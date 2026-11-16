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
  3b. **foundation done** (only with `foundation_only?`, FAB-704.7) — every task of the
      FOUNDATION LAYER (`foundation/1`) is terminal: the short real run of a new stack is over.
      After replanning, because the task being split is `blocked` (terminal) until its
      substitutes are written.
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

  ## Foundation only (FAB-704.7)

  Once per new stack, a short real run of the foundation alone comes before any long run.
  With `foundation_only?: true` the autopilot launches only the foundation layer — the tasks with
  no dependency and the substitutes that descend from them by `replanned_from` — (`launchable/2`)
  and stops with `:foundation_done` when all of them are `done`, `cancelled` or `blocked` (rule
  3b). The caps on spend and rounds stay mandatory.

  ## Foundation and then continue (FAB-704.8)

  With the long run's caps also given (`enable_then/2`), `{:stop, :foundation_done}` is where
  the caller asks for the VERDICT (`foundation_verdict/2`): passed, it turns to the long run
  (`turn_to_long_run/2`: the long run's caps, spend and rounds from zero, the foundation's use
  kept apart) and decides again; failed, it stops with `:foundation_failed`. The brakes stay the
  same in both halves.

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
          | :foundation_done
          | :foundation_failed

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

  @typedoc """
  A task as `foundation/1` and `launchable/2` see it: `dependencies` is the list of what it
  depends on (any shape; only its emptiness matters), `replanned_from_id` the original it
  substitutes.
  """
  @type plan_task :: %{
          required(:id) => term(),
          required(:status) => atom(),
          required(:dependencies) => list(),
          optional(:replanned_from_id) => term() | nil,
          optional(atom()) => term()
        }

  @typedoc "The foundation layer of a plan (`foundation/1`)."
  @type foundation :: %{
          ids: [term()],
          finished?: boolean(),
          done: non_neg_integer(),
          blocked: non_neg_integer(),
          cancelled: non_neg_integer()
        }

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
          capacity: capacity(),
          # Both may be absent (the option off): `foundation/1` of the plan, or nil.
          foundation_only?: boolean(),
          foundation: foundation() | nil
        }

  @stall_threshold 2
  @terminal_states [:done, :cancelled, :blocked]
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

      foundation_finished?(situation) ->
        {:stop, :foundation_done}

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

  defp foundation_finished?(situation) do
    case situation do
      %{foundation_only?: true, foundation: %{finished?: true}} -> true
      _other -> false
    end
  end

  @doc """
  The foundation layer of a plan: the tasks with no dependency and the substitutes that descend
  from them (following `replanned_from_id` up to the original, which must have no dependency).
  A substitute of a task that depends on something is not in the layer, even when it inherited
  no dependency of its own. `finished?` is true when the layer is not empty and every task of it
  is `done`, `cancelled` or `blocked`; `cancelled` counts only the ones no substitute replaced.
  """
  @spec foundation([plan_task()]) :: foundation()
  def foundation(tasks) do
    layer = layer(tasks)
    replaced = MapSet.new(layer, &Map.get(&1, :replanned_from_id))

    %{
      ids: Enum.map(layer, & &1.id),
      finished?: layer != [] and Enum.all?(layer, &(&1.status in @terminal_states)),
      done: Enum.count(layer, &(&1.status == :done)),
      blocked: Enum.count(layer, &(&1.status == :blocked)),
      cancelled:
        Enum.count(layer, &(&1.status == :cancelled and not MapSet.member?(replaced, &1.id)))
    }
  end

  defp layer(tasks) do
    by_id = Map.new(tasks, &{&1.id, &1})
    Enum.filter(tasks, &(origin(&1, by_id, []).dependencies == []))
  end

  ## Foundation and then continue (FAB-704.8)
  #
  # With the long run's caps given at `enable`, the end of the foundation layer is a VERDICT
  # instead of a stop: passed, the same autopilot goes on with those caps counted from zero
  # (`turn_to_long_run/2`); failed, it stops with `:foundation_failed`, naming the rule and the
  # task. Without them, `:foundation_done` as before.

  @typedoc "The caps of the long run that follows a passed foundation."
  @type then :: %{spend_cap: number(), max_rounds: pos_integer()}

  @typedoc "What the long run starts from, and what the foundation used (kept apart)."
  @type verdict :: %{
          passed?: boolean(),
          detail: String.t() | nil,
          spent: number(),
          rounds: non_neg_integer()
        }

  @doc """
  The long run's caps, given with "foundation only": both (a real cap each, as `enable/2`) or
  neither (`{:ok, nil}`, the option off). Only one is an error.

  ## Examples

      iex> Factory.Autopilot.Decision.enable_then(nil, nil)
      {:ok, nil}

      iex> Factory.Autopilot.Decision.enable_then(50.0, nil)
      {:error, [:then_incomplete]}
  """
  @spec enable_then(number() | nil, pos_integer() | nil) ::
          {:ok, then() | nil} | {:error, [:then_incomplete, ...]}
  def enable_then(spend_cap, max_rounds) do
    case {absent?(spend_cap), absent?(max_rounds)} do
      {true, true} -> {:ok, nil}
      {false, false} -> {:ok, %{spend_cap: spend_cap, max_rounds: max_rounds}}
      _one -> {:error, [:then_incomplete]}
    end
  end

  @doc """
  The verdict of a finished foundation layer. Passes only when (a) every task of the layer is
  `done`, (b) none is `blocked`, (c) no environment wall was seen on a task of the layer
  (`walls`: task id => walls counted since the autopilot was enabled) and (d) no task of the
  PROJECT has `replanned_from_id` (no substitute was born). Failed, it lists every failure, in
  the order of the task code: "T-001 blocked", "environment wall on T-001", "T-012 replaces
  T-001". A foundation task cancelled and replaced reads only as its substitute (rule d).
  """
  @spec foundation_verdict([plan_task()], %{optional(term()) => non_neg_integer()}) ::
          :passed | {:failed, String.t()}
  def foundation_verdict(tasks, walls) do
    by_id = Map.new(tasks, &{&1.id, &1})
    replaced = MapSet.new(tasks, &Map.get(&1, :replanned_from_id))

    failures =
      tasks
      |> Enum.sort_by(&{label(&1), &1.id})
      |> Enum.flat_map(&task_failures(&1, by_id, replaced, walls))

    case failures do
      [] -> :passed
      failures -> {:failed, Enum.join(failures, "; ")}
    end
  end

  # The failures of one task: of the layer (rules a to c) and as a substitute (rule d).
  defp task_failures(task, by_id, replaced, walls) do
    in_layer? = origin(task, by_id, []).dependencies == []
    layer_failures = if in_layer?, do: layer_failures(task, replaced, walls), else: []
    layer_failures ++ substitute_failure(task, by_id)
  end

  defp layer_failures(task, replaced, walls) do
    wall = if Map.get(walls, task.id, 0) > 0, do: ["environment wall on #{label(task)}"], else: []

    not_done =
      cond do
        task.status == :done -> []
        task.status == :cancelled and MapSet.member?(replaced, task.id) -> []
        true -> ["#{label(task)} #{task.status}"]
      end

    wall ++ not_done
  end

  defp substitute_failure(task, by_id) do
    case Map.get(task, :replanned_from_id) do
      nil -> []
      from -> ["#{label(task)} replaces #{by_id |> Map.get(from, %{id: from}) |> label()}"]
    end
  end

  defp label(task), do: Map.get(task, :code) || "task #{task.id}"

  @doc """
  The turn to the long run after a passed verdict: the caps become the long run's, the spend
  and the rounds count from zero, and what the foundation used goes to `foundation_verdict`
  (`passed?: true`). `foundation_only?` turns off.
  """
  @spec turn_to_long_run(map(), then()) :: map()
  def turn_to_long_run(counters, then) do
    Map.merge(counters, %{
      spend_cap: then.spend_cap,
      max_rounds: then.max_rounds,
      total_spent: 0,
      rounds_done: 0,
      rounds_without_progress: 0,
      foundation_only?: false,
      foundation_verdict: %{
        passed?: true,
        detail: nil,
        spent: counters.total_spent,
        rounds: counters.rounds_done
      }
    })
  end

  # The first original of a chain of substitutes; `seen` guards against a cycle in the data. A
  # plain list of ids: an opaque `MapSet` crossing the recursion trips Dialyzer, and a chain of
  # substitutes is short (one link per replan).
  defp origin(task, by_id, seen) do
    with from when not is_nil(from) <- Map.get(task, :replanned_from_id),
         false <- from in seen,
         %{} = original <- Map.get(by_id, from) do
      origin(original, by_id, [task.id | seen])
    else
      _root -> task
    end
  end

  @doc """
  The ids of the `ready` tasks the next launch may take, in the order given: all of them, or
  only the foundation layer's with `foundation_only?: true` (the layer from `foundation`, else
  computed from `tasks`).
  """
  @spec launchable(map(), [plan_task()]) :: [term()]
  def launchable(situation, tasks) do
    ready = for %{status: :ready, id: id} <- tasks, do: id

    case launch_scope(situation, tasks) do
      :all -> ready
      {:only, ids} -> Enum.filter(ready, &(&1 in ids))
    end
  end

  @doc """
  `:all`, or `{:only, ids}` — the tasks a launch may take — with `foundation_only?: true`.
  """
  @spec launch_scope(map(), [plan_task()]) :: :all | {:only, [term()]}
  def launch_scope(situation, tasks \\ []) do
    case situation do
      %{foundation_only?: true, foundation: %{ids: ids}} -> {:only, ids}
      %{foundation_only?: true} -> {:only, foundation(tasks).ids}
      _other -> :all
    end
  end

  @doc "The readable detail of `{:stop, :foundation_done}`: how many finished and how many blocked."
  @spec foundation_message(map()) :: String.t()
  def foundation_message(%{foundation: foundation}) do
    cancelled = if foundation.cancelled > 0, do: ", #{foundation.cancelled} cancelled", else: ""

    "foundation layer finished: #{foundation.done} done, #{foundation.blocked} blocked" <>
      cancelled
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

  ## The elastic limit (FAB-503.7)
  #
  # One number between 1 and the boot plan, `nil` being the whole plan. Going DOWN is always on
  # (it is safety): each wall halves the CURRENT limit, and free memory below the floor with
  # sessions in flight brings it down to what is in flight (nothing is ever cut). Going UP needs
  # the user's "grow back" toggle: one slot per finished task, or one slot after
  # `@room_readings` heartbeat readings in a row with room for one more session; after any
  # descent `@cooldown_readings` readings count for nothing, and a reading without room zeroes
  # the streak. Reaching the plan lifts the limit.

  @typedoc """
  The elastic limit: `limit` (`nil` = the whole plan), the heartbeat readings still in the
  cooldown after a descent, the streak of readings with room, and why the limit is where it is.
  """
  @type elastic :: %{
          limit: pos_integer() | nil,
          cooldown: non_neg_integer(),
          streak: non_neg_integer(),
          why: nil | {:walls, pos_integer()} | {:memory, integer()} | {:growing, :memory | :task}
        }

  @typedoc "One heartbeat reading of the machine, as `memory_reading/2` takes it."
  @type reading :: %{
          plan: pos_integer(),
          in_flight: non_neg_integer(),
          free_mb: integer(),
          room: non_neg_integer(),
          below_floor?: boolean(),
          grow?: boolean()
        }

  @cooldown_readings 2
  @room_readings 3

  @doc "No limit: the whole plan."
  @spec elastic() :: elastic()
  def elastic, do: %{limit: nil, cooldown: 0, streak: 0, why: nil}

  @doc "Readings with room in a row that give one slot back."
  @spec room_readings() :: pos_integer()
  def room_readings, do: @room_readings

  @doc "Readings after a descent that count for nothing."
  @spec cooldown_readings() :: pos_integer()
  def cooldown_readings, do: @cooldown_readings

  @doc """
  A wall: half of the CURRENT limit (the plan when there is none), never below 1 — the second
  wall shrinks again (7 -> 3 -> 1 -> 1).

  ## Examples

      iex> alias Factory.Autopilot.Decision
      iex> e = Decision.elastic() |> Decision.shrink_on_wall(7)
      iex> {e.limit, e.why}
      {3, {:walls, 1}}
      iex> e = e |> Decision.shrink_on_wall(7) |> Decision.shrink_on_wall(7)
      iex> {e.limit, e.why}
      {1, {:walls, 3}}
  """
  @spec shrink_on_wall(elastic(), pos_integer()) :: elastic()
  def shrink_on_wall(elastic, plan) do
    walls =
      case elastic.why do
        {:walls, n} -> n + 1
        _other -> 1
      end

    descend(elastic, max(div(elastic.limit || plan, 2), 1), {:walls, walls})
  end

  @doc """
  At every decision: free memory below the floor with sessions in flight brings the limit down
  to what is in flight (never below 1), so nothing more is launched; nothing in flight is cut.
  """
  @spec memory_guard(elastic(), pos_integer(), non_neg_integer(), integer(), boolean()) ::
          elastic()
  def memory_guard(elastic, plan, in_flight, free_mb, below_floor?) do
    if below_floor? and in_flight > 0 and in_flight < (elastic.limit || plan),
      do: descend(elastic, in_flight, {:memory, free_mb}),
      else: elastic
  end

  @doc "A task finished without a wall: one slot back, with the toggle on."
  @spec grow_on_task(elastic(), pos_integer(), boolean()) :: elastic()
  def grow_on_task(%{limit: limit} = elastic, plan, true) when is_integer(limit),
    do: step_up(elastic, plan, :task)

  def grow_on_task(elastic, _plan, _grow?), do: elastic

  @doc """
  One heartbeat reading (`:reconcile`). Below the floor it descends as `memory_guard/5`; in the
  cooldown it only counts the cooldown down; with the toggle on and room for one more session
  (`room >= in_flight + 1`) the streak grows, and at `room_readings/0` it gives one slot back.
  Any other reading zeroes the streak.
  """
  @spec memory_reading(elastic(), reading()) :: elastic()
  def memory_reading(elastic, reading) do
    guarded =
      memory_guard(
        elastic,
        reading.plan,
        reading.in_flight,
        reading.free_mb,
        reading.below_floor?
      )

    cond do
      guarded != elastic -> guarded
      elastic.cooldown > 0 -> %{elastic | cooldown: elastic.cooldown - 1, streak: 0}
      not reading.grow? or is_nil(elastic.limit) -> %{elastic | streak: 0}
      reading.room >= reading.in_flight + 1 -> count_room(elastic, reading.plan)
      true -> %{elastic | streak: 0}
    end
  end

  @doc """
  What the panel says about the limit, `nil` without one.

  ## Examples

      iex> alias Factory.Autopilot.Decision
      iex> Decision.capacity_message(%{Decision.elastic() | limit: 1, why: {:memory, 900}}, 7)
      "capacity 1 of 7: free memory 900 MB"
      iex> Decision.capacity_message(%{Decision.elastic() | limit: 3, why: {:walls, 2}}, 7)
      "capacity 3 of 7 after 2 walls"
      iex> Decision.capacity_message(%{Decision.elastic() | limit: 4, why: {:growing, :memory}}, 7)
      "growing: 4 of 7, memory has room"
      iex> Decision.capacity_message(Decision.elastic(), 7)
      nil
  """
  @spec capacity_message(elastic(), pos_integer()) :: String.t() | nil
  def capacity_message(%{limit: nil}, _plan), do: nil

  def capacity_message(%{limit: limit, why: why}, plan) do
    of = "#{limit} of #{plan}"

    case why do
      {:memory, free} -> "capacity #{of}: free memory #{free} MB"
      {:walls, 1} -> "capacity #{of} after 1 wall"
      {:walls, n} -> "capacity #{of} after #{n} walls"
      {:growing, :memory} -> "growing: #{of}, memory has room"
      {:growing, :task} -> "growing: #{of}, a task finished"
      _unknown -> "capacity #{of}"
    end
  end

  defp descend(elastic, limit, why),
    do: %{elastic | limit: limit, cooldown: @cooldown_readings, streak: 0, why: why}

  defp count_room(elastic, plan) do
    streak = elastic.streak + 1

    if streak >= @room_readings,
      do: step_up(elastic, plan, :memory),
      else: %{elastic | streak: streak}
  end

  defp step_up(elastic, plan, by) do
    limit = elastic.limit + 1

    if limit >= plan,
      do: elastic(),
      else: %{elastic | limit: limit, streak: 0, why: {:growing, by}}
  end
end
