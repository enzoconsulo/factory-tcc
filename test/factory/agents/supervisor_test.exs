defmodule Factory.Agents.SupervisorTest do
  @moduledoc """
  Isolation between agents, the reason reported on death (without restarting the
  conversation) and listing through the `Registry`.

  Runs against the application's single `Factory.Agents.Supervisor`, so each test uses its own
  `task_id` to avoid colliding with other async tests.
  """

  use ExUnit.Case, async: true

  @moduletag :capture_log

  alias Factory.Agents.Supervisor

  defp task_id, do: System.unique_integer([:positive])

  # An agent that only ends when it receives `:finish_normally`, so it stays alive long enough
  # to be observed or killed from outside.
  defp wait_for_order do
    fn ->
      receive do
        :finish_normally -> :ok
      end
    end
  end

  describe "isolation between agents" do
    test "killing one agent does not affect the other two" do
      [t1, t2, t3] = [task_id(), task_id(), task_id()]

      {:ok, p1} = Supervisor.start_agent(t1, :builder, wait_for_order())
      {:ok, p2} = Supervisor.start_agent(t2, :builder, wait_for_order())
      {:ok, p3} = Supervisor.start_agent(t3, :builder, wait_for_order())

      ref = Process.monitor(p1)
      Supervisor.stop_agent(t1)

      # p1's death is asynchronous: wait for the DOWN, then for the Registry to drop its entry.
      assert_receive {:DOWN, ^ref, _, _, _}, 5_000
      wait_until(fn -> t1 not in listed_ids() end)

      assert Process.alive?(p2)
      assert Process.alive?(p3)
      refute Process.alive?(p1)

      listed = Supervisor.list() |> Enum.map(& &1.task_id) |> MapSet.new()
      assert MapSet.new([t2, t3]) |> MapSet.subset?(listed)
      refute t1 in listed

      send(p2, :finish_normally)
      send(p3, :finish_normally)
    end
  end

  describe "death returns the task to the queue, with a reason, without restarting" do
    test "the on_crash callback receives the task and the reason when the agent dies" do
      task = task_id()
      owner = self()

      {:ok, pid} =
        Supervisor.start_agent(
          task,
          :builder,
          fn -> raise "crashed on purpose" end,
          on_crash: fn task_id, reason -> send(owner, {:returned, task_id, reason}) end
        )

      assert_receive {:returned, ^task, reason}, 1000
      assert reason != nil

      # Nobody restarted it: the old pid is dead and no NEW process is registered for the task.
      refute Process.alive?(pid)
      refute task in (Supervisor.list() |> Enum.map(& &1.task_id))
    end

    test "Process.exit(:kill) also fires the callback" do
      task = task_id()
      owner = self()

      {:ok, pid} =
        Supervisor.start_agent(
          task,
          :builder,
          wait_for_order(),
          on_crash: fn task_id, reason -> send(owner, {:returned, task_id, reason}) end
        )

      Process.exit(pid, :kill)

      assert_receive {:returned, ^task, :killed}, 1000
    end

    test "finishing normally does NOT fire on_crash" do
      task = task_id()
      owner = self()

      {:ok, _pid} =
        Supervisor.start_agent(
          task,
          :builder,
          fn -> :ok end,
          on_crash: fn task_id, reason -> send(owner, {:returned, task_id, reason}) end
        )

      refute_receive {:returned, ^task, _reason}, 200
    end
  end

  describe "list/0 queries the Registry" do
    test "returns the task and role of each agent in flight" do
      t1 = task_id()
      t2 = task_id()

      {:ok, _} = Supervisor.start_agent(t1, :builder, wait_for_order())
      {:ok, _} = Supervisor.start_agent(t2, :verifier, wait_for_order())

      found =
        Supervisor.list()
        |> Enum.filter(&(&1.task_id in [t1, t2]))
        |> Map.new(&{&1.task_id, &1.role})

      assert found[t1] == :builder
      assert found[t2] == :verifier

      Supervisor.stop_agent(t1)
      Supervisor.stop_agent(t2)
    end

    test "an agent that already finished no longer appears in the list" do
      task = task_id()

      {:ok, pid} = Supervisor.start_agent(task, :builder, fn -> :ok end)
      ref = Process.monitor(pid)

      assert_receive {:DOWN, ^ref, _, _, _}, 5_000
      wait_until(fn -> task not in listed_ids() end)
    end
  end

  defp listed_ids, do: Enum.map(Supervisor.list(), & &1.task_id)

  # Polls a condition with a deadline (the Registry drops an entry a moment after the DOWN).
  defp wait_until(fun, tries \\ 100) do
    cond do
      fun.() ->
        :ok

      tries == 0 ->
        flunk("condition never became true")

      true ->
        Process.sleep(20)
        wait_until(fun, tries - 1)
    end
  end

  describe "stop_agent/1" do
    test "returns an error when there is no agent for the task" do
      assert {:error, :not_found} = Supervisor.stop_agent(task_id())
    end
  end
end
