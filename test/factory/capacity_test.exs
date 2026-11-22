defmodule Factory.CapacityTest do
  @moduledoc """
  `Factory.Capacity`: the in-flight limit comes from the machine (FAB-503.4). `plan/2` is pure
  and covered by a table; `apply/1` takes the machine and the queue scaler as options, so no
  test depends on the RAM of the machine running it. `async: false`: `apply/1` writes the plan
  into the application env, which `Scheduler.default_max_builders/0` reads.
  """

  use Factory.DataCase, async: false

  import ExUnit.CaptureLog

  alias Factory.Capacity
  alias Factory.Tasks.Scheduler

  @gb 1024

  setup do
    previous_max = Application.get_env(:factory, :max_builders)
    previous_plan = Application.get_env(:factory, :capacity_plan)

    on_exit(fn ->
      Application.put_env(:factory, :max_builders, previous_max)

      if previous_plan,
        do: Application.put_env(:factory, :capacity_plan, previous_plan),
        else: Application.delete_env(:factory, :capacity_plan)
    end)

    :ok
  end

  describe "plan/2 — sessions = floor((ram − reserve) / session); 2/3 build, the rest review" do
    for {ram_gb, cores, builders, reviewers} <- [
          # 8 GB is today's rule: 2 builders and 1 reviewer.
          {8, 16, 2, 1},
          {16, 16, 7, 3},
          # 24 sessions: 16 builders capped at 12, the other 12 review (never more than builders).
          {32, 16, 12, 12},
          {8, 2, 2, 1},
          # Two cores cap the builders at 4; the reviewers are capped at the builders.
          {16, 2, 4, 4},
          {32, 2, 4, 4},
          # Not even one session fits: still 1 and 1, the factory never stops by itself.
          {4, 16, 1, 1}
        ] do
      test "#{ram_gb} GB and #{cores} cores → #{builders} builders and #{reviewers} reviewers" do
        assert Capacity.plan(%{ram_mb: unquote(ram_gb) * @gb, cores: unquote(cores)}) ==
                 %{builders: unquote(builders), reviewers: unquote(reviewers)}
      end
    end

    test "a machine that reports a little less than its nominal size gets the same plan" do
      assert Capacity.plan(%{ram_mb: 7_900, cores: 8}) == %{builders: 2, reviewers: 1}
      assert Capacity.plan(%{ram_mb: 16_100, cores: 8}) == %{builders: 7, reviewers: 3}
    end

    test "the configuration moves the reserve, the session size and the ceiling" do
      machine = %{ram_mb: 16 * @gb, cores: 16}

      # (16384 − 4384) / 2000 = 6 sessions → 4 builders, 2 reviewers.
      assert Capacity.plan(machine, reserve_mb: 4_384, session_mb: 2_000) ==
               %{builders: 4, reviewers: 2}

      assert Capacity.plan(machine, ceiling: 5) == %{builders: 5, reviewers: 5}
    end
  end

  describe "apply/1 — the plan reaches the scheduler and the builder and reviewer queues" do
    test ":auto derives the plan from the machine, stores it and scales only builder and reviewer" do
      Application.put_env(:factory, :max_builders, :auto)

      assert %{builders: 7, reviewers: 3} =
               Capacity.apply(machine: %{ram_mb: 16 * @gb, cores: 16}, scale: recorder())

      assert scaled() == [builder: 7, reviewer: 3]
      assert Capacity.current() == %{builders: 7, reviewers: 3}
      assert Scheduler.default_max_builders() == 7
    end

    test "in the quiet mode (FAB-505.2) there is no queue to scale: the scaler is never called" do
      previous_quiet = Application.fetch_env(:factory, :quiet)

      on_exit(fn ->
        case previous_quiet do
          {:ok, value} -> Application.put_env(:factory, :quiet, value)
          :error -> Application.delete_env(:factory, :quiet)
        end
      end)

      Application.put_env(:factory, :max_builders, :auto)
      Application.put_env(:factory, :quiet, true)

      assert %{builders: 7, reviewers: 3} =
               Capacity.apply(machine: %{ram_mb: 16 * @gb, cores: 16}, scale: recorder())

      assert scaled() == []
    end

    test "the verifier queue is never scaled (the integration bench is one per project)" do
      Application.put_env(:factory, :max_builders, :auto)
      Capacity.apply(machine: %{ram_mb: 32 * @gb, cores: 16}, scale: recorder())

      refute Keyword.has_key?(scaled(), :verifier)
    end

    test "an integer cap (FACTORY_MAX_BUILDERS) still rules: builders and reviewers both get it" do
      Application.put_env(:factory, :max_builders, 2)

      assert %{builders: 2, reviewers: 2} =
               Capacity.apply(machine: %{ram_mb: 32 * @gb, cores: 16}, scale: recorder())

      assert scaled() == [builder: 2, reviewer: 2]
      assert Scheduler.default_max_builders() == 2
    end

    test "a scaler that fails (queues not running) does not stop the plan from being stored" do
      Application.put_env(:factory, :max_builders, :auto)
      failing = fn _queue, _limit -> raise ArgumentError, "queue not running" end

      assert %{builders: 2, reviewers: 1} =
               Capacity.apply(machine: %{ram_mb: 8 * @gb, cores: 4}, scale: failing)

      assert Scheduler.default_max_builders() == 2
    end

    test "an unreadable machine falls back to the boot plan" do
      Application.put_env(:factory, :max_builders, :auto)

      log =
        capture_log(fn ->
          assert Capacity.apply(machine: :unknown, scale: recorder()) == Capacity.boot_plan()
        end)

      assert log =~ "could not be read"
    end

    test "against a running Oban, builder and reviewer change width and the verifier keeps 1" do
      Application.put_env(:factory, :max_builders, :auto)
      oban = :"oban_capacity_#{System.unique_integer([:positive])}"

      {:ok, _} =
        start_supervised(
          {Oban,
           name: oban,
           repo: Factory.Repo,
           testing: :disabled,
           notifier: Oban.Notifiers.PG,
           peer: Oban.Peers.Global,
           plugins: [],
           shutdown_grace_period: 0,
           queues: [builder: 2, verifier: 1, reviewer: 1]},
          restart: :temporary
        )

      # Right after the start, as at boot: a producer that is not listening yet would lose the
      # scale signal, so `apply/1` has to wait for it (the queues would stay at 2 and 1).
      Capacity.apply(machine: %{ram_mb: 16 * @gb, cores: 16}, oban: oban)

      limit = fn queue -> Oban.check_queue(oban, queue: queue).limit end

      wait_until(fn -> limit.(:builder) == 7 and limit.(:reviewer) == 3 end)
      assert limit.(:verifier) == 1
    end

    test "the real queue scaler tolerates the suite's manual Oban (the boot child does not crash)" do
      Application.put_env(:factory, :max_builders, :auto)

      assert %{builders: b, reviewers: r} =
               Capacity.apply(machine: %{ram_mb: 16 * @gb, cores: 16})

      assert {b, r} == {7, 3}
    end
  end

  describe "the scheduler without a stored plan, and the machine reading" do
    test ":auto before any apply uses the boot plan, the same width the queues boot with" do
      Application.put_env(:factory, :max_builders, :auto)
      Application.delete_env(:factory, :capacity_plan)

      assert Scheduler.default_max_builders() == Capacity.boot_plan().builders

      queues = Application.fetch_env!(:factory, Oban)[:queues]
      assert queues[:builder] == Capacity.boot_plan().builders
      assert queues[:reviewer] == Capacity.boot_plan().reviewers
      assert queues[:verifier] == 1
    end

    test "machine/0 reads the RAM through :memsup and the logical cores" do
      assert %{ram_mb: ram, cores: cores} = Capacity.machine()
      assert is_integer(ram) and ram > 0
      assert is_integer(cores) and cores >= 1
    end
  end

  defp wait_until(check, tries \\ 50) do
    cond do
      check.() -> :ok
      tries == 0 -> flunk("the queues were not scaled")
      true -> Process.sleep(20) && wait_until(check, tries - 1)
    end
  end

  defp recorder do
    test = self()
    fn queue, limit -> send(test, {:scaled, queue, limit}) && :ok end
  end

  defp scaled(acc \\ []) do
    receive do
      {:scaled, queue, limit} -> scaled([{queue, limit} | acc])
    after
      0 -> Enum.reverse(acc)
    end
  end

  describe "memory_room/2 — how many more sessions fit in the free memory now" do
    test "floor((free − floor) / session), never below 0" do
      assert Capacity.memory_room(1_000 + 2 * 1_200 + 100) == 2
      assert Capacity.memory_room(1_500) == 0
      assert Capacity.memory_room(200) == 0
    end

    test "the floor and the session size come from the options" do
      assert Capacity.memory_room(5_000, free_floor_mb: 0, session_mb: 1_000) == 5
    end
  end

  describe "heavy/2: the machine's gate of heavy commands (FAB-503.7)" do
    # Two callers that each report entering and then wait for the test to let them out.
    defp two_heavy(free) do
      test = self()

      for name <- [:a, :b], do: Task.async(fn -> heavy_caller(test, name, free) end)
    end

    defp heavy_caller(test, name, free),
      do: Capacity.heavy(fn -> inside(test, name) end, free_memory: fn -> free end, poll_ms: 20)

    defp inside(test, name) do
      send(test, {:in, name, self()})

      receive do
        :out -> name
      end
    end

    test "memory below the floor: two requests run one after the other, the second waits" do
      tasks = two_heavy(500)

      assert_receive {:in, first, first_pid}, 2_000
      refute_receive {:in, _second, _pid}, 300

      send(first_pid, :out)
      assert_receive {:in, second, second_pid}, 2_000
      assert second != first

      send(second_pid, :out)
      assert Enum.sort(Task.await_many(tasks)) == [:a, :b], "the one that waited did not fail"
    end

    test "with room for both they run side by side" do
      tasks = two_heavy(20_000)

      assert_receive {:in, _one, one}, 2_000
      assert_receive {:in, _other, other}, 2_000

      Enum.each([one, other], &send(&1, :out))
      assert Enum.sort(Task.await_many(tasks)) == [:a, :b]
    end

    test "free memory unknown: no gate; a holder enters again without waiting" do
      assert Capacity.heavy(fn -> :ran end, free_memory: fn -> :unknown end) == :ran

      nested =
        Capacity.heavy(
          fn -> Capacity.heavy(fn -> :inner end, free_memory: fn -> 500 end) end,
          free_memory: fn -> 500 end
        )

      assert nested == :inner
    end

    test "a waiter past its deadline gives up without running (R-U14)" do
      test = self()
      holder = Task.async(fn -> heavy_caller(test, :holder, 500) end)
      assert_receive {:in, :holder, holder_pid}, 2_000
      deadline = System.monotonic_time(:millisecond) + 100
      opts = [free_memory: fn -> 500 end, poll_ms: 20, deadline: deadline]

      assert Capacity.heavy(fn -> :ran end, opts) == :deadline
      send(holder_pid, :out)
      assert Task.await(holder) == :holder
    end

    test "below_floor?/1 compares with free_floor_mb" do
      assert Capacity.below_floor?(999)
      refute Capacity.below_floor?(1_000)
    end
  end
end
