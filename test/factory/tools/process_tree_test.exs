defmodule Factory.Tools.ProcessTreeTest do
  @moduledoc """
  Locks the liveness query against the lost output of `System.cmd/3` on Windows under load: an
  EMPTY `tasklist` output with exit code 0 is not "dead" (FAB-503.5). And locks the Windows kill
  of a tree whose root had already left: `taskkill` answers 128 or 255, and the verdict is the
  liveness of the rest of the tree, not the code (FAB-703.1).
  """

  use ExUnit.Case, async: true

  import ExUnit.CaptureLog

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

  # A small Windows. `processes` is `%{pid => {parent_pid, created_ms}}`, the live process table.
  # The first `taskkill` (the root's tree) answers `code` and kills nothing, as when the root had
  # already left, with `:output` as its text; the next ones kill the pids they name, except the
  # `:immortal`. `table: :lost` makes every process-table query come back empty, as
  # `System.cmd/3` does under load. `lingers: %{pid => n}` keeps a killed pid answering alive to
  # `tasklist` for n more reads, as a process on its way out of the table.
  defp windows(processes, code, opts \\ []) do
    immortal = Keyword.get(opts, :immortal, [])
    lost? = Keyword.get(opts, :table) == :lost
    first_output = Keyword.get(opts, :output, "")
    lingers = Keyword.get(opts, :lingers, %{})
    agent = start_supervised!({Agent, fn -> %{alive: processes, first?: true, kills: []} end})

    run = fn
      "taskkill", args, [stderr_to_stdout: true] ->
        named = named_pids(args)

        Agent.get_and_update(agent, fn
          %{first?: true} = state ->
            {{first_output, code}, %{state | first?: false}}

          state ->
            alive = Map.drop(state.alive, named -- immortal)
            {{"", 0}, %{state | alive: alive, kills: state.kills ++ named}}
        end)

      "tasklist", ["/FI", "PID eq " <> pid, "/NH"], [stderr_to_stdout: true] ->
        Agent.get_and_update(agent, &tasklist(&1, String.to_integer(pid), lingers))

      "powershell", _args, [stderr_to_stdout: true] ->
        if lost?, do: {"", 0}, else: {table(Agent.get(agent, & &1.alive)), 0}
    end

    {run, fn -> Agent.get(agent, & &1) end}
  end

  # A killed pid named in `lingers` reads alive for that many reads after its kill.
  defp tasklist(state, pid, lingers) do
    read = Map.get(state, {:read, pid}, 0)
    row = {"x.exe   #{pid} Console   1   1.000 K\r\n", 0}

    cond do
      Map.has_key?(state.alive, pid) ->
        {row, state}

      pid in state.kills and read < Map.get(lingers, pid, 0) ->
        {row, Map.put(state, {:read, pid}, read + 1)}

      true ->
        {{@none, 0}, state}
    end
  end

  defp named_pids(["/PID", pid | rest]), do: [String.to_integer(pid) | named_pids(rest)]
  defp named_pids([_flag | rest]), do: named_pids(rest)
  defp named_pids([]), do: []

  defp table(processes) do
    Enum.map_join(processes, fn {pid, {parent, created}} -> "#{pid} #{parent} #{created}\r\n" end)
  end

  # The VM "started" at 1000 ms in these tables.
  @since 1000

  describe "kill_windows/3 when the root had already left" do
    test "255 with no descendant left is :ok, without a warning" do
      {run, state} = windows(%{4 => {0, 0}}, 255)

      log = capture_log(fn -> assert ProcessTree.kill_windows(4242, run, @since) == :ok end)

      refute log =~ "taskkill"
      assert state.().kills == []
    end

    test "128 with an orphaned subtree alive: the subtree is killed, and that is :ok" do
      {run, state} = windows(%{4243 => {4242, 2000}, 4244 => {4243, 2001}, 4 => {0, 0}}, 128)

      assert ProcessTree.kill_windows(4242, run, @since) == :ok
      assert Enum.sort(state.().kills) == [4243, 4244]
      assert Map.keys(state.().alive) == [4]
    end

    test "a descendant that survives keeps the error" do
      {run, _state} = windows(%{4243 => {4242, 2000}}, 255, immortal: [4243])

      log =
        capture_log(fn ->
          assert ProcessTree.kill_windows(4242, run, @since) == {:error, {:taskkill, 255}}
        end)

      assert log =~ "4243"
    end

    test "an output that is not UTF-8 still reaches the log, with the root and the survivor" do
      # The console code page of a Windows in Portuguese: the "ã" comes as a lone byte.
      output = <<"ERRO: o processo \"4242\" n", 0xC6, "o foi encontrado.">>
      {run, _state} = windows(%{4243 => {4242, 2000}}, 128, immortal: [4243], output: output)

      log =
        capture_log(fn ->
          assert ProcessTree.kill_windows(4242, run, @since) == {:error, {:taskkill, 128}}
        end)

      assert String.valid?(log)
      assert log =~ "4242"
      assert log =~ "4243"
    end

    test "a root still alive keeps the error" do
      {run, _state} = windows(%{4242 => {4, 1500}, 4 => {0, 0}}, 255)

      log =
        capture_log(fn ->
          assert ProcessTree.kill_windows(4242, run, @since) == {:error, {:taskkill, 255}}
        end)

      assert log =~ "root still alive"
    end

    test "a process table that cannot be read keeps the error: nothing was verified" do
      {run, _state} = windows(%{}, 255, table: :lost)

      log =
        capture_log(fn ->
          assert ProcessTree.kill_windows(4242, run, @since) == {:error, {:taskkill, 255}}
        end)

      assert log =~ "process table not read"
    end

    test "a killed pid still in the table for two reads is waited for, and that is :ok" do
      {run, _state} = windows(%{4243 => {4242, 2000}}, 128, lingers: %{4243 => 2})

      assert ProcessTree.kill_windows(4242, run, @since) == :ok
    end

    test "a killed pid that never leaves the table is an error once the wait runs out" do
      {run, _state} = windows(%{4243 => {4242, 2000}}, 128, immortal: [4243])
      started = System.monotonic_time(:millisecond)

      capture_log(fn ->
        assert ProcessTree.kill_windows(4242, run, @since) == {:error, {:taskkill, 128}}
      end)

      # The wait is 2 s; a second of slack for the reads themselves.
      assert System.monotonic_time(:millisecond) - started < 3_000
    end

    test "a process older than the launch is not a descendant: its parent pid was reused" do
      # 4243 points at 4242, but was created before the VM launched anything, so its parent was
      # an earlier owner of the pid; and 4245, created before its own parent 4244, likewise.
      processes = %{4243 => {4242, 500}, 4244 => {4242, 2000}, 4245 => {4244, 1900}}
      {run, state} = windows(processes, 128)

      assert ProcessTree.kill_windows(4242, run, @since) == :ok
      assert state.().kills == [4244]
      assert Enum.sort(Map.keys(state.().alive)) == [4243, 4245]
    end
  end

  if match?({:win32, _}, :os.type()) do
    test "the real query sees this VM alive" do
      assert ProcessTree.alive?(String.to_integer(System.pid()))
    end

    test "a root that left before the kill: kill/1 is :ok and the grandchild it left dies" do
      cmd = System.find_executable("cmd")

      # The short ping keeps the root alive long enough for `Port.info/2` to read its pid; the root
      # still leaves before the kill, with only the long ping under it.
      line = "start /b ping -n 60 127.0.0.1 >nul & ping -n 2 127.0.0.1 >nul"
      port = Port.open({:spawn_executable, cmd}, [:exit_status, args: ["/c", line]])
      {:os_pid, root} = Port.info(port, :os_pid)
      assert_receive {^port, {:exit_status, _}}, 10_000

      grandchild = ping_under(root)
      on_exit(fn -> System.cmd("taskkill", ["/PID", to_string(grandchild), "/F"]) end)
      assert ProcessTree.alive?(grandchild)
      refute ProcessTree.alive?(root)

      assert ProcessTree.kill(root) == :ok
      refute ProcessTree.alive?(grandchild)
    end

    # Asked of Windows here, not of the module under test.
    defp ping_under(root) do
      script =
        "Get-CimInstance Win32_Process -Filter 'ParentProcessId=#{root}' | " <>
          "Where-Object Name -eq PING.EXE | ForEach-Object ProcessId"

      {output, 0} =
        System.cmd("powershell", ["-NoProfile", "-NonInteractive", "-Command", script])

      output |> String.trim() |> String.to_integer()
    end
  end
end
