defmodule Factory.Tools.ProcessTreeTest do
  @moduledoc """
  Locks the liveness query against the lost output of `System.cmd/3` on Windows under load: an
  EMPTY `tasklist` output with exit code 0 is not "dead" (FAB-503.5).
  """

  use ExUnit.Case, async: true

  alias Factory.Tools.ProcessTree

  # A runner that answers with the given outputs, one per call, and counts the calls.
  defp runner(outputs) do
    agent = start_supervised!({Agent, fn -> outputs end})

    run = fn "tasklist", ["/FI", "PID eq 4242", "/NH"], [stderr_to_stdout: true] ->
      Agent.get_and_update(agent, fn [next | rest] -> {{next, 0}, rest} end)
    end

    {run, fn -> length(outputs) - length(Agent.get(agent, & &1)) end}
  end

  @row "erl.exe                       4242 Console                    1     75.840 K\r\n"
  @none "INFO: No tasks are running which match the specified criteria.\r\n"

  test "an empty output is asked again, and the row that comes after it says alive" do
    {run, calls} = runner(["", "", @row])

    assert ProcessTree.tasklist_alive?(4242, run)
    assert calls.() == 3
  end

  test "an empty output followed by the no-match line says dead" do
    {run, calls} = runner(["", @none])

    refute ProcessTree.tasklist_alive?(4242, run)
    assert calls.() == 2
  end

  test "a non-empty first answer is taken at once" do
    {run, calls} = runner([@row])

    assert ProcessTree.tasklist_alive?(4242, run)
    assert calls.() == 1
  end

  test "the repetition is bounded: only empty outputs end as dead after the attempts" do
    {run, calls} = runner(["", "", ""])

    refute ProcessTree.tasklist_alive?(4242, run, 3)
    assert calls.() == 3
  end

  if match?({:win32, _}, :os.type()) do
    test "the real query sees this VM alive" do
      assert ProcessTree.alive?(String.to_integer(System.pid()))
    end
  end
end
