defmodule Factory.Queue.ExclusionTest do
  @moduledoc """
  `areas` as the parallelism mutex at both enforcement points. Structs are built by hand, no
  database. `async: false` because one block mutates the global `:max_builders` app env.
  """

  use ExUnit.Case, async: false

  alias Factory.Queue.Exclusion
  alias Factory.Tasks.Area
  alias Factory.Tasks.Scheduler
  alias Factory.Tasks.Task

  defp task(code, status, areas) do
    %Task{
      id: :erlang.phash2(code),
      code: code,
      title: code,
      status: status,
      priority: :medium,
      attempts: 0,
      replanned_from_id: nil,
      dependencies: [],
      areas: Enum.map(areas, &%Area{path: &1})
    }
  end

  defp step_codes(steps), do: Enum.map(steps, & &1.task.code)

  describe "batch/2 — point 1: before dispatching" do
    test "two tasks with overlapping areas are never dispatched together" do
      tasks = [
        task("T-001", :ready, ["lib/a.ex"]),
        task("T-002", :ready, ["lib/a.ex"]),
        task("T-003", :ready, ["lib/c.ex"])
      ]

      steps = Exclusion.batch(tasks)

      # T-002 is left out: it shares "lib/a.ex" with T-001, which sorts first.
      assert step_codes(steps) == ["T-001", "T-003"]
    end

    test "the verifier is not dispatched while a builder is active in the same project" do
      tasks = [
        task("T-001", :in_progress, ["lib/a.ex"]),
        task("T-002", :in_testing, ["lib/b.ex"])
      ]

      steps = Exclusion.batch(tasks)

      # The batch is only the verifier: no builder goes with it, not even the running one.
      assert [%{role: :verifier, task: %{code: "T-002"}}] = steps
    end

    test "isolation: a pending verifier goes with the builders in :worktree, alone in :shared" do
      tasks = [
        task("T-001", :ready, ["lib/a.ex"]),
        task("T-002", :ready, ["lib/b.ex"]),
        task("T-003", :in_testing, ["lib/c.ex"])
      ]

      assert [:verifier] = tasks |> Exclusion.batch(isolation: :shared) |> Enum.map(& &1.role)

      assert [:verifier, :builder, :builder] =
               tasks |> Exclusion.batch(isolation: :worktree) |> Enum.map(& &1.role)
    end

    test "by default, at most 3 builders run together when areas are disjoint" do
      tasks =
        for n <- 1..5, do: task("T-00#{n}", :ready, ["lib/#{n}.ex"])

      steps = Exclusion.batch(tasks)

      assert length(steps) == 3
      assert Enum.all?(steps, &(&1.role == :builder))
    end

    test "the builder cap can be set by option" do
      tasks =
        for n <- 1..5, do: task("T-00#{n}", :ready, ["lib/#{n}.ex"])

      assert length(Exclusion.batch(tasks, max_builders: 1)) == 1
    end
  end

  describe "batch/2 — the areas guard checks what the batch launches (FAB-503.1)" do
    import ExUnit.CaptureLog

    test "two running tasks that overlap are logged, not raised" do
      tasks = [
        task("T-001", :in_progress, ["lib/a.ex"]),
        task("T-002", :in_progress, ["lib/a.ex"]),
        task("T-003", :ready, ["lib/c.ex"])
      ]

      log = capture_log(fn -> assert length(Exclusion.batch(tasks)) == 3 end)
      assert log =~ "T-001/T-002"
    end

    test "a ready step overlapping a running one still raises" do
      steps = [
        %Scheduler.Step{task: task("T-001", :in_progress, ["lib/a.ex"]), role: :builder},
        %Scheduler.Step{task: task("T-002", :ready, ["lib/a.ex"]), role: :builder}
      ]

      assert_raise RuntimeError, ~r/mutex invariant broken/, fn ->
        Exclusion.check_disjoint_areas(steps)
      end
    end
  end

  describe "the builder cap has a single source" do
    test "by default, Scheduler and Exclusion use the configured cap (the suite pins 3)" do
      # The queue widths follow `Factory.Capacity.apply/1` (see `capacity_test.exs`).
      assert Scheduler.default_max_builders() == 3
      assert Scheduler.default_max_builders() == Application.fetch_env!(:factory, :max_builders)
    end

    test "configuring :max_builders to 2 makes Scheduler and Exclusion run 2 together (the 8 GB profile)" do
      previous = Application.get_env(:factory, :max_builders)
      on_exit(fn -> Application.put_env(:factory, :max_builders, previous) end)

      Application.put_env(:factory, :max_builders, 2)

      assert Scheduler.default_max_builders() == 2

      tasks = for n <- 1..5, do: task("T-00#{n}", :ready, ["lib/#{n}.ex"])
      assert length(Exclusion.batch(tasks)) == 2
    end
  end

  describe "all_disjoint?/1 — the invariant guarded by batch/2" do
    test "IDENTICAL sets are not disjoint" do
      # Regression: comparing by value (`a != b`) produced zero pairs for two equal sets.
      a = MapSet.new(["lib/a.ex"])

      refute Exclusion.all_disjoint?([a, a])
    end

    test "a partial overlap is not disjoint" do
      refute Exclusion.all_disjoint?([
               MapSet.new(["lib/a.ex", "lib/b.ex"]),
               MapSet.new(["lib/b.ex"])
             ])
    end

    test "a directory and a file below it are not disjoint (FAB-407.5)" do
      refute Exclusion.all_disjoint?([MapSet.new(["lib/"]), MapSet.new(["lib/a.ex"])])
      assert Exclusion.all_disjoint?([MapSet.new(["lib/"]), MapSet.new(["libx/a.ex"])])
    end

    test "truly disjoint sets pass" do
      assert Exclusion.all_disjoint?([MapSet.new(["lib/a.ex"]), MapSet.new(["lib/b.ex"])])
    end

    test "a single set, or none, is vacuously disjoint" do
      assert Exclusion.all_disjoint?([MapSet.new(["lib/a.ex"])])
      assert Exclusion.all_disjoint?([])
    end
  end

  describe "allow?/2 — point 2: inside the write tool" do
    test "a path declared in the task's areas is allowed" do
      areas = [%Area{path: "lib/factory/queue/exclusion.ex"}]

      assert Exclusion.allow?(areas, "lib/factory/queue/exclusion.ex") == :ok
    end

    test "a path outside the task's areas is refused with a named error" do
      areas = [%Area{path: "lib/factory/queue/exclusion.ex"}]

      assert Exclusion.allow?(areas, "lib/factory/tasks/scheduler.ex") ==
               {:error, :outside_areas}
    end

    test "a directory area allows what is below it and refuses siblings (FAB-407.5)" do
      for dir <- ["lib/factory/", "lib/factory", "lib\\factory"] do
        areas = [%Area{path: dir}]

        assert Exclusion.allow?(areas, "lib/factory/queue/exclusion.ex") == :ok
        assert Exclusion.allow?(areas, "lib/factory_x/a.ex") == {:error, :outside_areas}
        assert Exclusion.allow?(areas, "lib/other.ex") == {:error, :outside_areas}
      end
    end

    test "a task without declared areas allows any path" do
      assert Exclusion.allow?([], "lib/any/thing.ex") == :ok
    end

    test "the comparison ignores backslashes, and case only on Windows — like confinement" do
      areas = [%Area{path: "lib/factory/queue/exclusion.ex"}]

      # Backslash is a separator on BOTH platforms.
      assert Exclusion.allow?(areas, "lib\\factory\\queue\\exclusion.ex") == :ok

      if match?({:win32, _}, :os.type()) do
        assert Exclusion.allow?(areas, "lib\\FACTORY\\queue\\Exclusion.ex") == :ok
      else
        # On Linux a different case is a DIFFERENT file, so writing it leaves the areas.
        assert Exclusion.allow?(areas, "lib\\FACTORY\\queue\\Exclusion.ex") ==
                 {:error, :outside_areas}

        assert Exclusion.allow?(areas, "lib/factory/queue/Exclusion.ex") ==
                 {:error, :outside_areas}
      end
    end
  end
end
