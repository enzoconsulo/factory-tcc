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
end
