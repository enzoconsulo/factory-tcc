defmodule Factory.Queue.ProjectGateTest do
  use ExUnit.Case, async: true

  alias Factory.Queue.ProjectGate

  setup do
    name = :"gate_#{System.unique_integer([:positive])}"
    start_supervised!({ProjectGate, name: name})
    %{opts: [server: name]}
  end

  # Runs `fun` in another process that takes a slot, reports back and waits to be told to stop.
  defp holder(project, mode, opts) do
    test = self()

    pid =
      spawn(fn ->
        send(test, {:entered, self(), ProjectGate.enter(project, mode, opts)})

        receive do
          :leave ->
            ProjectGate.leave(project, opts)
            send(test, {:left, self()})

          :die ->
            :ok
        end
      end)

    assert_receive {:entered, ^pid, :ok}
    pid
  end

  defp stop(pid, message \\ :leave) do
    ref = Process.monitor(pid)
    send(pid, message)
    assert_receive {:DOWN, ^ref, :process, ^pid, _}
  end

  test "two readers enter together; the writer is refused while there is a reader", %{opts: opts} do
    r1 = holder(:p, :shared, opts)
    _r2 = holder(:p, :shared, opts)

    assert {:busy, _} = ProjectGate.enter(:p, :exclusive, opts)
    assert length(ProjectGate.state(:p, opts).readers) == 2
    stop(r1)
  end

  test "writer inside refuses readers and other writers; after leave they enter", %{opts: opts} do
    w = holder(:p, :exclusive, opts)

    assert {:busy, _} = ProjectGate.enter(:p, :shared, opts)
    assert {:busy, _} = ProjectGate.enter(:p, :exclusive, opts)
    assert ProjectGate.state(:p, opts).writer == w

    stop(w)
    assert :ok = ProjectGate.enter(:p, :exclusive, opts)
    assert :ok = ProjectGate.leave(:p, opts)
    assert :ok = ProjectGate.enter(:p, :shared, opts)
  end

  test "a refused writer leaves a mark: new readers are refused, old ones stay; the writer then enters",
       %{opts: opts} do
    r1 = holder(:p, :shared, opts)

    assert {:busy, _} = ProjectGate.enter(:p, :exclusive, opts)
    assert ProjectGate.state(:p, opts).writer_waiting?
    assert {:busy, :writer_waiting} = ProjectGate.enter(:p, :shared, opts)
    assert ProjectGate.state(:p, opts).readers == [r1]

    stop(r1)
    assert :ok = ProjectGate.enter(:p, :exclusive, opts)
    refute ProjectGate.state(:p, opts).writer_waiting?
  end

  test "the mark expires when the writer does not come back", %{opts: opts} do
    r1 = holder(:p, :shared, opts)

    assert {:busy, _} = ProjectGate.enter(:p, :exclusive, [waiting_ttl_ms: 30] ++ opts)
    assert {:busy, :writer_waiting} = ProjectGate.enter(:p, :shared, opts)

    Process.sleep(60)
    refute ProjectGate.state(:p, opts).writer_waiting?
    assert :ok = ProjectGate.enter(:p, :shared, opts)
    stop(r1)
  end

  test "a process that dies without leave frees its slot (reader and writer)", %{opts: opts} do
    reader = holder(:p, :shared, opts)
    stop(reader, :die)
    assert :ok = ProjectGate.enter(:p, :exclusive, opts)
    assert :ok = ProjectGate.leave(:p, opts)

    writer = holder(:q, :exclusive, opts)
    stop(writer, :die)
    assert :ok = ProjectGate.enter(:q, :exclusive, opts)
  end

  test "different projects do not see each other", %{opts: opts} do
    _w = holder(:a, :exclusive, opts)

    assert :ok = ProjectGate.enter(:b, :exclusive, opts)
    assert ProjectGate.state(:b, opts).writer == self()
  end

  test "reentrant: asking twice counts once, one leave releases", %{opts: opts} do
    assert :ok = ProjectGate.enter(:p, :shared, opts)
    assert :ok = ProjectGate.enter(:p, :shared, opts)
    assert ProjectGate.state(:p, opts).readers == [self()]

    assert :ok = ProjectGate.leave(:p, opts)
    assert ProjectGate.state(:p, opts).readers == []
    assert :ok = ProjectGate.leave(:p, opts)

    assert :ok = ProjectGate.enter(:p, :exclusive, opts)
    assert :ok = ProjectGate.enter(:p, :exclusive, opts)
    assert :ok = ProjectGate.leave(:p, opts)
    assert ProjectGate.state(:p, opts).writer == nil
  end

  describe "a waiting queue (wait_ms)" do
    # Takes a slot with `wait_ms`, reports the outcome and holds until told to leave or die.
    defp waiter(project, mode, opts, name, wait_ms \\ 2_000) do
      test = self()

      pid =
        spawn(fn ->
          result = ProjectGate.enter(project, mode, [wait_ms: wait_ms] ++ opts)
          send(test, {:entered, name, result})

          receive do
            :leave -> ProjectGate.leave(project, opts)
            :die -> :ok
          end
        end)

      await_queue(project, opts, pid)
      pid
    end

    # The waiter is registered in the gate's queue (or already answered): no sleeping guesses.
    defp await_queue(project, opts, pid) do
      Enum.find(1..200, fn _ ->
        Process.sleep(5)

        ProjectGate.state(project, opts).queued_pids |> Enum.member?(pid) or
          not Process.alive?(pid)
      end)
    end

    test "two waiters enter in order when the writer leaves", %{opts: opts} do
      w0 = holder(:p, :exclusive, opts)
      first = waiter(:p, :exclusive, opts, :first)
      second = waiter(:p, :exclusive, opts, :second)

      refute_receive {:entered, _, _}, 50
      stop(w0)

      assert_receive {:entered, :first, :ok}
      refute_receive {:entered, :second, _}, 50

      stop(first)
      assert_receive {:entered, :second, :ok}
      stop(second)
    end

    test "a caller that dies in the queue does not hold up those behind it", %{opts: opts} do
      w0 = holder(:p, :exclusive, opts)
      doomed = waiter(:p, :exclusive, opts, :doomed)
      next = waiter(:p, :exclusive, opts, :next)

      ref = Process.monitor(doomed)
      Process.exit(doomed, :kill)
      assert_receive {:DOWN, ^ref, :process, ^doomed, _}
      stop(w0)

      assert_receive {:entered, :next, :ok}
      refute_received {:entered, :doomed, _}
      stop(next)
    end

    test "an expired wait answers {:busy, :timeout} and leaves the queue", %{opts: opts} do
      w0 = holder(:p, :exclusive, opts)

      assert {:busy, :timeout} = ProjectGate.enter(:p, :exclusive, [wait_ms: 30] ++ opts)
      assert ProjectGate.state(:p, opts).queued_pids == []

      stop(w0)
      assert :ok = ProjectGate.enter(:p, :exclusive, opts)
    end

    test "a waiting writer goes ahead of a reader that arrived before it", %{opts: opts} do
      w0 = holder(:p, :exclusive, opts)
      reader = waiter(:p, :shared, opts, :reader)
      writer = waiter(:p, :exclusive, opts, :writer)

      stop(w0)
      assert_receive {:entered, :writer, :ok}
      refute_receive {:entered, :reader, _}, 50

      stop(writer)
      assert_receive {:entered, :reader, :ok}
      stop(reader)
    end

    test "without wait_ms nothing changes: a busy gate answers at once", %{opts: opts} do
      w0 = holder(:p, :exclusive, opts)
      assert {:busy, :writer_active} = ProjectGate.enter(:p, :exclusive, opts)
      assert ProjectGate.state(:p, opts).queued_pids == []
      stop(w0)
    end
  end
end
