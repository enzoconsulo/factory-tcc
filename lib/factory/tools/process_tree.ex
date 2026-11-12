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

  require Logger

  # How many times an EMPTY `tasklist` output is asked again before it reads as "dead".
  @tasklist_attempts 5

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
  between a timeout and the end of the command.
  """
  @spec kill(pos_integer()) :: :ok | {:error, term()}
  def kill(pid) when is_integer(pid) and pid > 0 do
    case platform() do
      :windows -> kill_windows(pid)
      :unix -> kill_unix(pid)
    end
  end

  def kill(_pid), do: {:error, :invalid_pid}

  defp kill_windows(pid) do
    case System.cmd("taskkill", ["/PID", to_string(pid), "/T", "/F"], stderr_to_stdout: true) do
      {_output, 0} ->
        :ok

      # 128 is "process not found": it already died.
      {_output, 128} ->
        :ok

      {output, code} ->
        Logger.warning("taskkill of pid #{pid} returned #{code}: #{String.trim(output)}")
        {:error, {:taskkill, code}}
    end
  rescue
    error -> {:error, {:taskkill_unavailable, error}}
  end

  defp kill_unix(pid) do
    # The signal goes to the GROUP (negative pid), otherwise only the leader dies.
    _ = System.cmd("kill", ["-TERM", "--", "-#{pid}"], stderr_to_stdout: true)
    Process.sleep(100)
    _ = System.cmd("kill", ["-KILL", "--", "-#{pid}"], stderr_to_stdout: true)
    :ok
  rescue
    error -> {:error, {:kill_unavailable, error}}
  end

  @doc "Tells whether an OS process is still alive. Lets tests check the grandchild."
  @spec alive?(pos_integer()) :: boolean()
  def alive?(pid) when is_integer(pid) and pid > 0 do
    case platform() do
      :windows -> alive_windows?(pid)
      :unix -> match?({_, 0}, System.cmd("kill", ["-0", to_string(pid)], stderr_to_stdout: true))
    end
  rescue
    _ -> false
  end

  def alive?(_pid), do: false

  defp alive_windows?(pid), do: tasklist_alive?(pid, &System.cmd/3)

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
