defmodule Factory.SimulatedUsers.WindowGuardTest do
  @moduledoc """
  FAB-705.10 (R-U35): `window.py`, the real-window pilot, asks before any key. Its guard refuses
  outside the approved hours (`FACTORY_WINDOW_HOURS`), off the interactive session, on a locked
  screen and behind a full-screen app, all WITHOUT showing anything; otherwise it shows a warning
  that does not take the focus, counts at least 30 s down, can be cancelled, refuses if the user
  touched the computer in the last 5 s, and once granted aborts as soon as the user moves.

  Untagged tests show nothing on the screen. `:window_pilot` tests show the warning (excluded by
  default; run them by hand, inside the approved hours, with `FACTORY_WINDOW_HOURS` set).
  """

  use ExUnit.Case, async: false

  alias Factory.Tools.Command

  @moduletag :uv
  @moduletag timeout: 300_000

  if is_nil(System.find_executable("uv")) or not match?({:win32, _}, :os.type()) do
    @moduletag skip: "needs uv on Windows: the driver shows a Windows window"
  end

  @helper Path.expand("../../support/fixtures/simulated_users/window_helper.py", __DIR__)

  setup do
    root = Path.join(System.tmp_dir!(), "window-guard-#{System.unique_integer([:positive])}")
    File.mkdir_p!(root)
    on_exit(fn -> File.rm_rf(root) end)
    %{root: root}
  end

  defp driver, do: Application.app_dir(:factory, "priv/simulated_users/window.py")

  defp window(root, sub, env) do
    {:ok, result} =
      Command.run_split_streams(root, "uv run --script #{driver()} #{sub}",
        env: env,
        timeout: 120_000
      )

    result
  end

  defp started?(stderr), do: hd(String.split(stderr, ~r/\r?\n/)) == "window-driver: started"

  defp hours(from_s, to_s) do
    now = NaiveDateTime.local_now()
    at = &Calendar.strftime(NaiveDateTime.add(now, &1), "%Y-%m-%dT%H:%M")
    "#{at.(from_s)}/#{at.(to_s)}"
  end

  defp refused_on_hours(result) do
    assert result.code == 2, inspect(result)
    assert result.stderr =~ "window-driver: refused: outside the approved hours"
    refute result.stderr =~ "warning shown"
    assert result.duration_ms < 10_000
    assert started?(result.stderr)
  end

  test "a: selftest passes", %{root: root} do
    result = window(root, "selftest", [])

    assert result.code == 0, inspect(result)
    assert started?(result.stderr)
  end

  test "b: without approved hours it refuses and shows nothing", %{root: root} do
    refused_on_hours(window(root, "warn", [{"FACTORY_WINDOW_HOURS", ""}]))
  end

  test "c: hours only in the past, or ending before the countdown fits, are refused",
       %{root: root} do
    refused_on_hours(window(root, "warn", [{"FACTORY_WINDOW_HOURS", hours(-7200, -3600)}]))
    refused_on_hours(window(root, "warn", [{"FACTORY_WINDOW_HOURS", hours(-3600, 10)}]))
  end

  test "an unknown call prints the usage and exits 2", %{root: root} do
    result = window(root, "replay x", [])

    assert result.code == 2, inspect(result)
    assert result.stderr =~ "usage"
    assert started?(result.stderr)
  end

  # --- :window_pilot: the warning shows on the screen ------------------------------------------

  defp approved_env, do: [{"FACTORY_WINDOW_HOURS", System.get_env("FACTORY_WINDOW_HOURS", "")}]

  defp start_warn(root, env) do
    {:ok, handle} =
      Command.start(root, "uv", ["run", "--script", driver(), "warn"], env: approved_env() ++ env)

    handle
  end

  defp log(handle), do: File.read!(handle.log)

  defp wait_for(handle, deadline_ms, until) do
    cond do
      until.(log(handle)) -> :ok
      Command.status(handle) != :running -> :exited
      deadline_ms <= 0 -> :timeout
      true -> Process.sleep(100) && wait_for(handle, deadline_ms - 100, until)
    end
  end

  defp finish(handle, deadline_ms) do
    case Command.status(handle) do
      {:exited, code} ->
        out = log(handle)
        Command.stop(handle)
        {code, out}

      :running when deadline_ms > 0 ->
        Process.sleep(100)
        finish(handle, deadline_ms - 100)

      :running ->
        out = log(handle)
        Command.stop(handle)
        flunk("the driver did not end in time:\n#{out}")
    end
  end

  @tag :window_pilot
  test "e: warn shows the warning, keeps the foreground, counts 30 s, then decides", %{root: root} do
    t0 = System.monotonic_time(:millisecond)
    {code, out} = finish(start_warn(root, []), 90_000)
    took = System.monotonic_time(:millisecond) - t0
    IO.puts("\n--- e (#{took} ms, exit #{code}) ---\n#{out}")

    assert started?(out)
    assert out =~ "window-driver: warning shown"
    assert out =~ "window-driver: foreground kept: true"
    assert took >= 30_000

    assert (code == 0 and out =~ "window-driver: granted") or
             (code == 2 and out =~ "window-driver: refused: the computer is in use"),
           out
  end

  @tag :window_pilot
  test "f: Cancel ends the call with exit 2", %{root: root} do
    t0 = System.monotonic_time(:millisecond)
    handle = start_warn(root, [])
    assert wait_for(handle, 30_000, &(&1 =~ "warning shown")) == :ok, log(handle)
    t1 = System.monotonic_time(:millisecond)
    Process.sleep(5_000)
    {:ok, click} = Command.run(root, "uv", ["run", "--script", @helper, "click"])
    t2 = System.monotonic_time(:millisecond)
    assert click.code == 0, inspect(click)
    {code, out} = finish(handle, 15_000)
    took = System.monotonic_time(:millisecond) - t0
    IO.puts("shown at #{t1 - t0} ms, clicked at #{t2 - t0} ms")
    IO.puts("\n--- f (#{took} ms, exit #{code}) ---\n#{out}")

    assert code == 2, out
    assert out =~ "window-driver: cancelled by the user"
    assert took < 15_000
  end

  @tag :window_pilot
  test "g: a user move after the grant aborts the call", %{root: root} do
    assert abort_after_grant(root, 3) == :ok
  end

  defp abort_after_grant(_root, 0), do: flunk("no grant in 3 tries: the computer is in use")

  defp abort_after_grant(root, tries) do
    handle = start_warn(root, [{"FACTORY_WINDOW_HOLD_S", "10"}])

    case wait_for(handle, 60_000, &(&1 =~ "window-driver: granted")) do
      :ok ->
        {:ok, move} = Command.run(root, "uv", ["run", "--script", @helper, "move"])
        assert move.code == 0, inspect(move)
        {code, out} = finish(handle, 15_000)
        IO.puts("\n--- g (exit #{code}) ---\n#{out}")
        assert code == 2, out
        assert out =~ "window-driver: aborted: the user moved"
        :ok

      _ ->
        {_code, out} = finish(handle, 15_000)
        IO.puts("\n--- g, no grant ---\n#{out}")
        abort_after_grant(root, tries - 1)
    end
  end
end
