defmodule Factory.Tools.CommandOwnerDeathTest do
  @moduledoc """
  A command dies with its owner (FAB-703.1): when the process that called `Command` is killed
  (the Stop button), the OS tree below the command and the temporary files go with it.
  Real processes, no mocks.
  """

  use ExUnit.Case, async: true

  alias Factory.Tools.Command
  alias Factory.Tools.ProcessTree

  @moduletag :capture_log

  setup do
    root =
      Path.join([
        File.cwd!(),
        "_build",
        "test",
        "tmp",
        "own-#{System.unique_integer([:positive])}"
      ])

    File.mkdir_p!(root)
    on_exit(fn -> File.rm_rf(root) end)
    {:ok, root: root}
  end

  # How long a killed owner's tree and files may take to go. The time is in the OS calls, not
  # in the guardian: measured under the `mix test test/factory/tools test/factory/publishing
  # --repeat-until-failure 10` loop on Windows (22 kills), the guardian sees the owner's death
  # in 2-77 ms, but one `taskkill /T /F` takes 0.36-4.2 s (median 0.5 s) and one `tasklist`
  # probe of `ProcessTree.alive?/1` 0.3-4.4 s, so the grandchild reads dead 0.7-6.0 s after
  # the kill (median 1.0 s). The tree always died; the old 4 s window was shorter than the
  # slow tail. 3x the worst observed.
  @death_window_ms 18_000

  defp windows?, do: ProcessTree.platform() == :windows

  defp eventually(fun, deadline_ms) do
    stop = System.monotonic_time(:millisecond) + deadline_ms
    do_eventually(fun, stop)
  end

  defp do_eventually(fun, stop) do
    cond do
      fun.() -> true
      System.monotonic_time(:millisecond) > stop -> false
      true -> Process.sleep(50) |> then(fn _ -> do_eventually(fun, stop) end)
    end
  end

  defp read_pid(path) do
    with {:ok, text} <- File.read(path),
         {pid, _} <- text |> String.trim() |> Integer.parse() do
      pid
    else
      _ -> nil
    end
  end

  defp guardians_of(owner) do
    Enum.filter(Process.list(), fn p ->
      case Process.info(p, [:dictionary, :initial_call]) do
        nil ->
          false

        info ->
          info[:initial_call] == {Command, :guard, 3} and
            info[:dictionary][:guarded_owner] == owner
      end
    end)
  end

  # Temporary scripts of THIS test, found by a unique token in the line.
  defp scripts_with(token) do
    System.tmp_dir!()
    |> Path.absname()
    |> String.replace("\\", "/")
    |> Path.join("factory-cmd-*")
    |> Path.wildcard()
    |> Enum.filter(fn f -> File.read(f) |> elem(1) |> to_string() |> String.contains?(token) end)
  end

  defp long_command(root, token) do
    pidfile = Path.join(root, "grandchild.pid")
    child = Path.join(root, if(windows?(), do: "child.ps1", else: "child.sh"))

    line =
      if windows?() do
        File.write!(
          child,
          "$PID | Out-File -Encoding ascii '#{pidfile}'\nStart-Sleep -Seconds 60\n"
        )

        ~s(set MARK=#{token}& start /b powershell -NoProfile -ExecutionPolicy Bypass -File "#{String.replace(child, "/", "\\")}" & ping -n 60 127.0.0.1)
      else
        File.write!(child, "#!/bin/sh\necho $$ > \"#{pidfile}\"\nsleep 60\n")
        File.chmod!(child, 0o755)
        ~s(: #{token}; sh "#{child}" & sleep 60)
      end

    {line, pidfile}
  end

  test "a killed owner takes the grandchild and the temporary files with it", %{root: root} do
    token = "OWNERDEATH#{System.unique_integer([:positive])}"
    {line, pidfile} = long_command(root, token)

    owner = spawn(fn -> Command.run_split_streams(root, line, timeout: 120_000) end)
    on_exit(fn -> Process.exit(owner, :kill) end)

    assert eventually(fn -> read_pid(pidfile) != nil and scripts_with(token) != [] end, 30_000),
           "the command never started"

    grandchild = read_pid(pidfile)
    [script] = scripts_with(token)
    mark = script |> Path.basename() |> String.replace(~r/\D/, "")
    out = Path.join(System.tmp_dir!(), "cmd-out-#{mark}")
    err = Path.join(System.tmp_dir!(), "cmd-err-#{mark}")
    assert ProcessTree.alive?(grandchild)

    Process.exit(owner, :kill)

    assert eventually(fn -> not ProcessTree.alive?(grandchild) end, @death_window_ms),
           "the grandchild (pid #{grandchild}) outlived its owner"

    assert eventually(fn -> not File.exists?(script) end, @death_window_ms)

    assert eventually(
             fn -> not File.exists?(out) and not File.exists?(err) end,
             @death_window_ms
           )
  end

  test "files named in cleanup: are removed when the owner dies", %{root: root} do
    token = "CLEANUP#{System.unique_integer([:positive])}"
    {line, pidfile} = long_command(root, token)
    extra = Path.join(root, "extra-prompt.txt")
    File.write!(extra, "x")

    owner =
      spawn(fn -> Command.run_split_streams(root, line, timeout: 120_000, cleanup: [extra]) end)

    assert eventually(fn -> read_pid(pidfile) != nil end, 30_000)
    Process.exit(owner, :kill)
    assert eventually(fn -> not File.exists?(extra) end, @death_window_ms)
    assert eventually(fn -> not ProcessTree.alive?(read_pid(pidfile)) end, @death_window_ms)
  end

  test "a normal end leaves no guardian behind", %{root: root} do
    me = self()
    assert {:ok, %{code: 0}} = Command.run_split_streams(root, "echo hi")

    assert {:ok, %{code: 0}} =
             Command.run(
               root,
               if(windows?(), do: "cmd", else: "sh"),
               ["/c", "echo hi"] |> then(&if(windows?(), do: &1, else: ["-c", "echo hi"]))
             )

    assert eventually(fn -> guardians_of(me) == [] end, 2_000)
  end

  test "a timeout also leaves no guardian behind", %{root: root} do
    me = self()
    line = if windows?(), do: "ping -n 30 127.0.0.1", else: "sleep 30"
    assert {:ok, %{reason: :timeout}} = Command.run_split_streams(root, line, timeout: 500)
    assert eventually(fn -> guardians_of(me) == [] end, 2_000)
  end
end
