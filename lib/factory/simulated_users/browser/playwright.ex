defmodule Factory.SimulatedUsers.Browser.Playwright do
  @moduledoc """
  The real browser of the simulated users (FAB-705.4): `node <driver.mjs> session` over a `Port`,
  run from the PROJECT's directory so `playwright` comes from the project's `node_modules`, not
  from the factory's.

  Protocol: one JSON line per command and one per answer.

  | command | answer |
  |---|---|
  | `{"cmd": "open", "base_url": url}` | `{"ok": true}` |
  | `{"cmd": "goto", "path": path}` | `{"ok": true}` |
  | `{"cmd": "snapshot"}` | `{"ok": true, "snapshot": aria_text}` |
  | `{"cmd": "act", "action": action}` | `{"ok": true}` |
  | `{"cmd": "satisfied", "success": %{"role", "name"}}` | `{"ok": true, "satisfied": bool}` |
  | `{"cmd": "close"}` | `{"ok": true}`, then the driver exits |

  Any command may answer `{"error": text}`: `"playwright_unavailable"` is
  `{:error, :browser_unavailable}` (the caller records that the simulation did not run, as
  `Factory.Conception.Capture` does for a missing browser); anything else is
  `{:error, {:driver, text}}`.

  Each command has a ceiling (`:timeout_ms`, 30 s): past it the answer is
  `{:error, {:timeout, cmd}}` and the `Port` is closed, so a late answer never pairs with the
  next command. `close/1` asks the driver to close, closes the `Port` and kills the driver's
  WHOLE process tree (`Factory.Tools.ProcessTree.kill/1`) even when the driver did not answer:
  nothing stays up after a session.

  `open/1` options: `:driver` (path, required), `:cd` (the project, required), `:base_url`,
  `:env` (`[{name, value}]`), `:node` (the executable; default `node` in `PATH`) and
  `:timeout_ms`.
  """

  @behaviour Factory.SimulatedUsers.Browser

  require Logger

  alias Factory.Tools.Command
  alias Factory.Tools.ProcessTree

  @timeout_ms 30_000
  @close_ms 5_000
  @line_bytes 65_536

  @enforce_keys [:port, :os_pid, :timeout_ms]
  defstruct [:port, :os_pid, :timeout_ms]

  @type t :: %__MODULE__{port: port(), os_pid: pos_integer() | nil, timeout_ms: pos_integer()}

  @impl true
  def open(opts) do
    driver = Keyword.fetch!(opts, :driver)
    cd = Keyword.fetch!(opts, :cd)

    case node_executable(opts) do
      nil ->
        {:error, :browser_unavailable}

      node ->
        handle = spawn_driver(node, driver, cd, opts)

        case call(handle, %{"cmd" => "open", "base_url" => Keyword.get(opts, :base_url)}) do
          {:ok, _answer} ->
            {:ok, handle}

          {:error, reason} ->
            :ok = close(handle)
            {:error, reason}
        end
    end
  end

  defp node_executable(opts) do
    case Keyword.get(opts, :node) do
      nil -> System.find_executable("node")
      path -> path
    end
  end

  defp spawn_driver(node, driver, cd, opts) do
    env = for {name, value} <- Keyword.get(opts, :env, []), do: {~c"#{name}", ~c"#{value}"}

    port =
      Port.open({:spawn_executable, node}, [
        :binary,
        :exit_status,
        :use_stdio,
        :hide,
        {:line, @line_bytes},
        {:cd, Command.child_dir(cd)},
        {:args, [driver, "session"]},
        {:env, env}
      ])

    os_pid =
      case Port.info(port, :os_pid) do
        {:os_pid, pid} -> pid
        _closed -> nil
      end

    %__MODULE__{
      port: port,
      os_pid: os_pid,
      timeout_ms: Keyword.get(opts, :timeout_ms, @timeout_ms)
    }
  end

  @impl true
  def goto(handle, path), do: handle |> call(%{"cmd" => "goto", "path" => path}) |> ok()

  @impl true
  def snapshot(handle) do
    case call(handle, %{"cmd" => "snapshot"}) do
      {:ok, %{"snapshot" => text}} when is_binary(text) -> {:ok, text}
      {:ok, other} -> {:error, {:driver, {:no_snapshot, other}}}
      {:error, _reason} = error -> error
    end
  end

  @impl true
  def act(handle, action), do: handle |> call(%{"cmd" => "act", "action" => action}) |> ok()

  @impl true
  def satisfied?(handle, success) do
    match?(
      {:ok, %{"satisfied" => true}},
      call(handle, %{"cmd" => "satisfied", "success" => success})
    )
  end

  @impl true
  def close(%__MODULE__{} = handle) do
    _ = call(%{handle | timeout_ms: min(handle.timeout_ms, @close_ms)}, %{"cmd" => "close"})
    _ = close_port(handle.port)
    _ = kill(handle.os_pid)
    flush(handle.port)
    :ok
  end

  defp kill(nil), do: :ok

  defp kill(os_pid) do
    case ProcessTree.kill(os_pid) do
      :ok -> :ok
      {:error, reason} -> Logger.warning("simulated users driver #{os_pid}: #{inspect(reason)}")
    end
  end

  defp ok({:ok, _answer}), do: :ok
  defp ok({:error, _reason} = error), do: error

  # --- the line protocol ------------------------------------------------------------------

  defp call(%__MODULE__{port: port, timeout_ms: timeout_ms}, command) do
    if send_line(port, Jason.encode!(command) <> "\n") do
      deadline = System.monotonic_time(:millisecond) + timeout_ms

      case receive_line(port, deadline, []) do
        {:ok, line} -> answer(line)
        :exited -> {:error, :driver_exited}
        :timeout -> timed_out(port, command["cmd"])
      end
    else
      {:error, :driver_closed}
    end
  end

  defp timed_out(port, cmd) do
    _ = close_port(port)
    {:error, {:timeout, cmd}}
  end

  defp send_line(port, data) do
    Port.command(port, data)
  rescue
    ArgumentError -> false
  end

  defp receive_line(port, deadline, acc) do
    wait = max(deadline - System.monotonic_time(:millisecond), 0)

    receive do
      {^port, {:data, {:noeol, chunk}}} ->
        receive_line(port, deadline, [acc, chunk])

      {^port, {:data, {:eol, chunk}}} ->
        protocol_line(port, deadline, IO.iodata_to_binary([acc, chunk]))

      {^port, {:exit_status, _status}} ->
        :exited
    after
      wait -> :timeout
    end
  end

  # A line that is not a JSON object is the driver's noise (a library printing to stdout): skip it.
  defp protocol_line(port, deadline, line) do
    case Jason.decode(line) do
      {:ok, %{} = answer} -> {:ok, answer}
      _noise -> receive_line(port, deadline, [])
    end
  end

  defp answer(%{"error" => "playwright_unavailable"}), do: {:error, :browser_unavailable}
  defp answer(%{"error" => text}), do: {:error, {:driver, text}}
  defp answer(%{"ok" => true} = answer), do: {:ok, answer}
  defp answer(other), do: {:error, {:driver, {:unexpected, other}}}

  defp close_port(port) do
    Port.close(port)
  rescue
    ArgumentError -> false
  end

  defp flush(port) do
    receive do
      {^port, _message} -> flush(port)
    after
      0 -> :ok
    end
  end
end
