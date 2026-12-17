defmodule Factory.SimulatedUsers.WindowReplayTest do
  @moduledoc """
  FAB-705.10 (R-U36): `window.py replay <id> ...` repeats the reference path of a terminal usage
  task in a real classic console window, every key through the R-U35 guard (`Guard.send`), and
  only while the window it launched is in front.

  Untagged tests show nothing on the screen: the entry is proved, and the hours checked, before
  any warning. `:window_pilot` tests show the warning and type into the window (excluded by
  default; run them by hand, inside the approved hours, with `FACTORY_WINDOW_HOURS` set).
  """

  use ExUnit.Case, async: false

  alias Factory.Tools.Command

  @moduletag :uv
  @moduletag timeout: 600_000

  if is_nil(System.find_executable("uv")) or not match?({:win32, _}, :os.type()) do
    @moduletag skip: "needs uv on Windows: the driver drives a Windows console window"
  end

  @fixtures Path.expand("../../support/fixtures/simulated_users", __DIR__)
  @console_app Path.join(@fixtures, "console_app.py")
  @getwch_app Path.join(@fixtures, "getwch_app.py")

  setup do
    root = Path.join(System.tmp_dir!(), "window-replay-#{System.unique_integer([:positive])}")
    File.mkdir_p!(Path.join([root, "_management", "simulated_users"]))
    on_exit(fn -> File.rm_rf(root) end)
    %{root: root}
  end

  defp script(name), do: Application.app_dir(:factory, "priv/simulated_users/#{name}")

  defp entry(id, changes \\ %{}) do
    Map.merge(
      %{
        "id" => id,
        "goal" => "press the keys",
        "command" => ["python", @getwch_app, "keys.log"],
        "size" => [80, 24],
        "success" => %{"text" => "keys: <up><down><left><right><enter>Ação é"},
        "reference" =>
          Enum.map(~w(up down left right enter), &%{"kind" => "press", "value" => &1}) ++
            [%{"kind" => "type", "value" => "Ação é"}]
      },
      changes
    )
  end

  defp run(root, driver, entries, ids, env) do
    File.write!(
      Path.join([root, "_management", "simulated_users", "tasks.json"]),
      Jason.encode!(entries)
    )

    {:ok, result} =
      Command.run_split_streams(
        root,
        "uv run --script #{script(driver)} replay #{Enum.join(ids, " ")}",
        env: env,
        timeout: 300_000
      )

    result
  end

  defp started?(stderr), do: hd(String.split(stderr, ~r/\r?\n/)) == "window-driver: started"

  @no_hours [{"FACTORY_WINDOW_HOURS", ""}]

  test "a: an incomplete entry exits 1 before the guard, as in the terminal driver", %{root: root} do
    console = entry("P1-U1", %{"command" => ["python", @console_app, "keys"]})

    for broken <- [
          Map.delete(console, "command"),
          Map.put(console, "reference", [%{"kind" => "press", "value" => "hyperspace"}]),
          Map.put(console, "reference", [])
        ] do
      window = run(root, "window.py", [broken], ["P1-U1"], @no_hours)
      terminal = run(root, "terminal.py", [broken], ["P1-U1"], @no_hours)

      assert window.code == 1, inspect(window)
      assert window.stderr =~ "incomplete"
      refute window.stderr =~ "warning shown"
      refute window.stderr =~ "refused"
      assert started?(window.stderr)
      assert {terminal.code, terminal.stderr =~ "incomplete"} == {1, true}, inspect(terminal)
      refute File.exists?(Path.join(root, "born.txt"))
    end

    missing = run(root, "window.py", [console], ["P1-U1", "P9-U9"], @no_hours)
    assert missing.code == 1, inspect(missing)
    assert missing.stderr =~ "P9-U9 is incomplete"
  end

  test "b: without approved hours a good entry exits 2 and nothing is launched", %{root: root} do
    result = run(root, "window.py", [entry("P1-U1")], ["P1-U1"], @no_hours)

    assert result.code == 2, inspect(result)
    assert result.stderr =~ "window-driver: refused: outside the approved hours"
    refute result.stderr =~ "warning shown"
    refute File.exists?(Path.join(root, "pids.jsonl"))
  end

  # --- :window_pilot: the warning shows and the keys go into a real window ----------------------

  defp pilot(root, entries, ids, env \\ [], tries \\ 3)

  defp pilot(_root, _entries, _ids, _env, 0),
    do: flunk("no grant in 3 tries: the computer is in use")

  defp pilot(root, entries, ids, env, tries) do
    hours = [{"FACTORY_WINDOW_HOURS", System.get_env("FACTORY_WINDOW_HOURS", "")}]
    t0 = System.monotonic_time(:millisecond)
    result = run(root, "window.py", entries, ids, hours ++ env)
    took = System.monotonic_time(:millisecond) - t0

    IO.puts(
      "\n--- #{Enum.join(ids, " ")} (#{took} ms, exit #{result.code}) ---\n#{result.stdout}#{result.stderr}"
    )

    if result.stderr =~ "refused: the computer is in use",
      do: pilot(root, entries, ids, env, tries - 1),
      else: result
  end

  defp lines(root, file) do
    path = Path.join(root, file)

    if File.exists?(path),
      do: path |> File.read!() |> String.split(~r/\r?\n/, trim: true),
      else: []
  end

  # h: nothing of the fixture is left, neither a process nor its console window.
  defp assert_gone(root) do
    {:ok, gone} = Command.run(root, "python", [@getwch_app, "gone"])
    assert gone.code == 0, "h: " <> gone.stdout
  end

  @tag :window_pilot
  test "c, d, h: arrows, enter and accented text reach a real window; the PNG is taken",
       %{root: root} do
    shots = Path.join(root, "shots")
    result = pilot(root, [entry("P1-U1")], ["P1-U1"], [{"FACTORY_WINDOW_SHOTS", shots}])

    assert result.code == 0, inspect(result)
    assert result.stdout =~ "P1-U1: reached"
    assert started?(result.stderr)

    <<_::binary-size(16), w::32, h::32, _::binary>> = File.read!(Path.join(shots, "P1-U1.png"))
    assert w > 100 and h > 100, "PNG #{w}x#{h}"

    assert lines(root, "keys.log") ==
             ~w(up down left right enter) ++ ["A", "ç", "ã", "o", " ", "é"]

    assert_gone(root)
  end

  @tag :window_pilot
  test "e, f, h: two ids, one warning; a missing text and a text already on screen both miss",
       %{root: root} do
    never = entry("P1-U1", %{"success" => %{"text" => "keys: never"}})

    deaf =
      entry("P1-U2", %{
        "command" => ["python", @console_app, "deaf"],
        "success" => %{"text" => "fixture ready"}
      })

    result = pilot(root, [never, deaf], ["P1-U1", "P1-U2"])

    assert result.code == 1, inspect(result)
    assert length(Regex.scan(~r/warning shown/, result.stderr)) == 1
    assert result.stdout =~ "P1-U1: not reached"
    assert result.stdout =~ "P1-U2: not reached"
    assert result.stderr =~ "keys: <up><down><left><right><enter>Ação é"
    assert result.stderr =~ "before the first key"
    assert_gone(root)
  end

  @tag :window_pilot
  test "g, h: a window that takes the front stops the keys", %{root: root} do
    keys = for value <- ~w(a ctrl+o x y z), do: %{"kind" => "press", "value" => value}
    result = pilot(root, [entry("P1-U1", %{"reference" => keys})], ["P1-U1"])

    assert result.code == 2, inspect(result)
    assert result.stderr =~ "window-driver: aborted: the window lost the foreground"
    assert lines(root, "keys.log") == ["a", "ctrl+o"]
    assert lines(root, "keys.log.2") == []
    assert_gone(root)
  end
end
