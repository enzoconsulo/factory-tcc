defmodule Factory.Tools.ProcessTree do
  @moduledoc """
  Kills an external process AND ITS CHILDREN.

  Killing the launched process does not kill its children, and the factory rarely launches
  the process that matters: it launches `mix`, which launches `erl`, or `cmd`, which launches
  `npm`, which launches `node`. Killing only the first leaves orphans holding memory.

  | platform | how | why |
  |---|---|---|
  | Windows | `taskkill /PID <pid> /T /F` | `/T` is the tree |
  | Unix | `kill -TERM -<pgid>`, then `-KILL` | a signal to the GROUP (negative pid) reaches the children |
  """

  alias Factory.Tools.Command

  require Logger

  # How many times an EMPTY `tasklist` output is asked again before it reads as "dead".
  @tasklist_attempts 5

  # How long, in total, a pid just killed may still read as alive, and the pause between reads.
  @kill_wait_ms 2_000
  @kill_wait_step_ms 100

  @doc "The platform, so tests know which branch they exercise."
  @spec platform() :: :windows | :unix
  def platform do
    case :os.type() do
      {:win32, _} -> :windows
      _ -> :unix
    end
  end

  @doc """
  Kills the process and the whole tree below it.

  Returns `:ok` even when the process already died on its own: that is the normal race
  between a timeout and the end of the command. On Windows a root that left before (or during)
  the kill may leave its children behind; those are found under the dead root's pid and killed,
  and the answer is `:ok` only when none of them is alive afterwards.
  """
  @spec kill(pos_integer()) :: :ok | {:error, term()}
  def kill(pid) when is_integer(pid) and pid > 0 do
    case platform() do
      :windows -> kill_windows(pid)
      :unix -> kill_unix(pid)
    end
  end

  def kill(_pid), do: {:error, :invalid_pid}

  # A command runner with the shape of `System.cmd/3`, so tests can play Windows.
  @typep runner :: (String.t(), [String.t()], keyword() -> {String.t(), integer()})

  # `taskkill /T` codes that say the ROOT was not there: 128 is "not found" (it left before the
  # kill), 255 is "the children ended, the root had already left" (it left during the kill).
  @rootless_codes [128, 255]

  # One row per process: pid, parent pid, creation in Unix ms. Single quotes only, so the line
  # survives the argv quoting of `System.cmd/3` on Windows untouched.
  @process_table "Get-CimInstance Win32_Process | ForEach-Object { '{0} {1} {2}' -f " <>
                   "$_.ProcessId, $_.ParentProcessId, " <>
                   "([DateTimeOffset]$_.CreationDate).ToUnixTimeMilliseconds() }"

  defp kill_windows(pid), do: kill_windows(pid, &system_cmd/3, vm_started_ms())

  # Public (but `@doc false`) only so the rootless verdict can be tested with a runner that
  # plays the process table. `since` is when this VM started: the root was launched by it, so
  # its children cannot be older.
  @doc false
  @spec kill_windows(pos_integer(), runner(), integer()) :: :ok | {:error, term()}
  def kill_windows(pid, run, since) do
    case run.("taskkill", ["/PID", to_string(pid), "/T", "/F"], stderr_to_stdout: true) do
      {_output, 0} ->
        :ok

      {output, code} when code in @rootless_codes ->
        settle_rootless(pid, code, output, run, since)

      {output, code} ->
        taskkill_failed(pid, code, output, nil)
    end
  rescue
    error -> {:error, {:taskkill_unavailable, error}}
  end

  # The root was missing, so `taskkill /T` may have left part of the tree: it walks the tree
  # from the root, and with the root gone it does not walk (128), or it walked only part of it
  # while the root was leaving (255). Windows does not re-parent orphans, so what is left is
  # still in the process table under the dead root's pid: it is killed here, and the verdict is
  # the liveness of those pids afterwards, never the text of the output (it comes in the
  # language of Windows). A table that cannot be read verifies nothing, so it stays an error.
  defp settle_rootless(pid, code, output, run, since) do
    with {:root, false} <- {:root, tasklist_alive?(pid, run)},
         {:table, {:ok, table}} <- {:table, process_table(run)},
         [_ | _] = alive <- kill_left(descendants(table, pid, since), run) do
      taskkill_failed(pid, code, output, "descendants still alive: #{Enum.join(alive, ", ")}")
    else
      [] -> :ok
      {:root, true} -> taskkill_failed(pid, code, output, "root still alive")
      {:table, :error} -> taskkill_failed(pid, code, output, "process table not read")
    end
  end

  # Kills what the root left behind and answers which of those pids are still alive. A killed
  # process may still be in the table for a moment after `taskkill` returns, so its liveness is
  # read again until none is alive or `@kill_wait_ms` is over.
  defp kill_left([], _run), do: []

  defp kill_left(left, run) do
    kill_args = Enum.flat_map(left, &["/PID", to_string(&1)]) ++ ["/T", "/F"]
    _ = run.("taskkill", kill_args, stderr_to_stdout: true)
    still_alive(left, run, System.monotonic_time(:millisecond) + @kill_wait_ms)
  end

  defp still_alive(pids, run, deadline) do
    case Enum.filter(pids, &tasklist_alive?(&1, run)) do
      [] ->
        []

      alive ->
        if System.monotonic_time(:millisecond) >= deadline do
          alive
        else
          Process.sleep(@kill_wait_step_ms)
          still_alive(alive, run, deadline)
        end
    end
  end

  # `path` names which check failed, so a warning tells the paths apart. The output comes in the
  # console code page (a lone byte for "ã" on a Windows in Portuguese), and a message that is not
  # UTF-8 is dropped WHOLE by the `Logger`: it is made valid here, only to be printed.
  defp taskkill_failed(pid, code, output, path) do
    why = if path, do: " (#{path})", else: ""
    text = output |> String.replace_invalid() |> String.trim()
    Logger.warning("taskkill of pid #{pid} returned #{code}: #{text}#{why}")
    {:error, {:taskkill, code}}
  end

  # The same lost-output repetition as `tasklist_alive?/3`: the table always has rows (the
  # System process at least), so an empty one is not an answer.
  defp process_table(run, attempts \\ @tasklist_attempts) do
    args = ["-NoProfile", "-NonInteractive", "-Command", @process_table]

    case run.("powershell", args, stderr_to_stdout: true) do
      {output, 0} ->
        case parse_table(output) do
          [] when attempts > 1 -> process_table(run, attempts - 1)
          [] -> :error
          rows -> {:ok, rows}
        end

      _ ->
        :error
    end
  end

  defp parse_table(output) do
    for line <- String.split(output, ["\r\n", "\n"], trim: true),
        [pid, parent, created] <- [String.split(line)],
        {pid, ""} <- [Integer.parse(pid)],
        {parent, ""} <- [Integer.parse(parent)],
        {created, ""} <- [Integer.parse(created)],
        do: {pid, parent, created}
  end

  # The descendants of `root` in the table. A parent pid on Windows may be a REUSED number, so an
  # edge only counts when the child is not older than its parent (for the root, not older than
  # the VM that launched it): otherwise the child belonged to an earlier owner of that pid.
  defp descendants(table, root, since) do
    children = Enum.group_by(table, fn {_pid, parent, _created} -> parent end)
    walk([{root, since}], children, MapSet.new([root]), [])
  end

  defp walk([], _children, _seen, found), do: Enum.reverse(found)

  defp walk([{parent, born} | rest], children, seen, found) do
    next =
      for {pid, _parent, created} <- Map.get(children, parent, []),
          created >= born,
          not MapSet.member?(seen, pid),
          do: {pid, created}

    seen = Enum.reduce(next, seen, fn {pid, _created}, acc -> MapSet.put(acc, pid) end)
    walk(rest ++ next, children, seen, Enum.reverse(Enum.map(next, &elem(&1, 0)), found))
  end

  defp vm_started_ms do
    {since_start, _} = :erlang.statistics(:wall_clock)
    System.os_time(:millisecond) - since_start
  end

  defp kill_unix(pid) do
    # The signal goes to the GROUP (negative pid), otherwise only the leader dies.
    _ = system_cmd("kill", ["-TERM", "--", "-#{pid}"], stderr_to_stdout: true)
    Process.sleep(100)
    _ = system_cmd("kill", ["-KILL", "--", "-#{pid}"], stderr_to_stdout: true)
    :ok
  rescue
    error -> {:error, {:kill_unavailable, error}}
  end

  @doc "Tells whether an OS process is still alive. Lets tests check the grandchild."
  @spec alive?(pos_integer()) :: boolean()
  def alive?(pid) when is_integer(pid) and pid > 0 do
    case platform() do
      :windows -> alive_windows?(pid)
      :unix -> match?({_, 0}, system_cmd("kill", ["-0", to_string(pid)], stderr_to_stdout: true))
    end
  rescue
    _ -> false
  end

  def alive?(_pid), do: false

  defp alive_windows?(pid), do: tasklist_alive?(pid, &system_cmd/3)

  # `System.cmd/3` with the program's absolute path, searched once on the inherited PATH and
  # kept (`Command.executable/1`): given the bare name, `System.cmd/3` searches the PATH again
  # on every call, a read through `file_server_2` per directory and extension (5 thousand calls
  # of `taskkill`/`tasklist` in the suite, FAB-503.5). A program not found is passed as it came,
  # so `System.cmd/3` raises the same `:enoent` as before.
  defp system_cmd(program, args, opts) do
    case Command.executable(program) do
      {:ok, executable} -> System.cmd(executable, args, opts)
      {:error, _missing} -> System.cmd(program, args, opts)
    end
  end

  # `tasklist` exits 0 even when nothing matches, so the verdict is the PID in the output. It
  # ALWAYS prints something (the row, or "INFO: No tasks are running..."), so an empty output is
  # not an answer: under load `System.cmd/3` on Windows can lose the whole output and still
  # report exit code 0 (FAB-503.5), and read as is that would be "dead". The query is repeated
  # instead, a few times; only a run of empty outputs falls back to "dead".
  #
  # Public (but `@doc false`) only so the repetition can be tested with a runner that loses.
  @doc false
  @spec tasklist_alive?(
          pos_integer(),
          (String.t(), [String.t()], keyword() ->
             {String.t(), integer()}),
          pos_integer()
        ) :: boolean()
  def tasklist_alive?(pid, run, attempts \\ @tasklist_attempts) do
    case run.("tasklist", ["/FI", "PID eq #{pid}", "/NH"], stderr_to_stdout: true) do
      {"", _code} when attempts > 1 -> tasklist_alive?(pid, run, attempts - 1)
      {output, _code} -> String.contains?(output, to_string(pid))
    end
  end
end
