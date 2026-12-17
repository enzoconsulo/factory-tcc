defmodule Factory.SimulatedUsers.TerminalReplayTest do
  @moduledoc """
  FAB-705.9 (R-U23): `terminal.py replay <id>` repeats the reference path of a terminal usage
  task in the real program, through a pseudoconsole, with the real `uv` and the real driver.
  The program is `console_app.py`, a standard-library fixture that redraws the keys it reads.

  Every run goes through `Factory.Tools.Command` (a port, no console), the route a criterion
  takes; `run_split_streams/3` keeps `stderr` apart for its first line.
  """

  use ExUnit.Case, async: false

  alias Factory.Tools.Command

  @moduletag :uv
  @moduletag timeout: 300_000

  if is_nil(System.find_executable("uv")) or not match?({:win32, _}, :os.type()) do
    @moduletag skip: "needs uv on Windows: the driver drives a Windows pseudoconsole"
  end

  @fixture Path.expand("../../support/fixtures/simulated_users/console_app.py", __DIR__)
  @success "keys: <up><escape>x<enter>Ação é"

  setup do
    root = Path.join(System.tmp_dir!(), "terminal-replay-#{System.unique_integer([:positive])}")
    File.mkdir_p!(Path.join([root, "_management", "simulated_users"]))
    on_exit(fn -> File.rm_rf(root) end)
    %{root: root}
  end

  defp driver, do: Application.app_dir(:factory, "priv/simulated_users/terminal.py")

  defp entry(changes \\ %{}) do
    Map.merge(
      %{
        "id" => "P1-U1",
        "goal" => "press the keys",
        "command" => ["python", @fixture, "keys", "{tmp}"],
        "size" => [80, 24],
        "success" => %{"text" => @success},
        "reference" => [
          %{"kind" => "press", "value" => "up"},
          %{"kind" => "press", "value" => "escape"},
          %{"kind" => "press", "value" => "x"},
          %{"kind" => "press", "value" => "enter"},
          %{"kind" => "type", "value" => "Ação é"}
        ]
      },
      changes
    )
  end

  defp write_task(root, entry) do
    File.write!(
      Path.join([root, "_management", "simulated_users", "tasks.json"]),
      Jason.encode!([entry])
    )
  end

  defp replay(root, entry, env \\ []) do
    write_task(root, entry)

    {:ok, result} =
      Command.run_split_streams(root, "uv run --script #{driver()} replay P1-U1",
        env: env,
        timeout: 120_000
      )

    result
  end

  defp started?(%{stderr: stderr}),
    do: hd(String.split(stderr, ~r/\r?\n/)) == "terminal-driver: started"

  defp seen(root), do: root |> Path.join("seen.json") |> File.read!() |> Jason.decode!()

  defp same_file?(a, b),
    do: String.downcase(Path.expand(a)) == String.downcase(Path.expand(b))

  test "a: arrow, escape then a key, enter and accented text reach the screen", %{root: root} do
    result = replay(root, entry())

    assert result.code == 0, inspect(result)
    assert result.duration_ms < 15_000
    assert started?(result)
  end

  test "b: a success text that never appears exits 1 with the screen", %{root: root} do
    result = replay(root, entry(%{"success" => %{"text" => "keys: never"}}))

    assert result.code == 1, inspect(result)
    assert result.stderr =~ @success
    assert started?(result)
  end

  test "c: an incomplete entry exits 1 before the program is launched", %{root: root} do
    for broken <- [
          Map.delete(entry(), "command"),
          entry(%{"reference" => [%{"kind" => "press", "value" => "hyperspace"}]}),
          entry(%{"reference" => []})
        ] do
      result = replay(root, broken)

      assert result.code == 1, inspect(result)
      assert result.stderr =~ "incomplete"
      assert started?(result)
      refute File.exists?(Path.join(root, "born.txt"))
    end
  end

  test "d: a program that hangs without drawing exits 1 within the limit, its tree gone",
       %{root: root} do
    result =
      replay(root, entry(%{"command" => ["python", @fixture, "hang"]}), [
        {"FACTORY_TERMINAL_LIMIT_MS", "3000"}
      ])

    assert result.code == 1, inspect(result)
    assert result.duration_ms < 10_000
    pids = root |> Path.join("hang.json") |> File.read!() |> Jason.decode!()
    assert length(pids) == 2
    for pid <- pids, do: refute(alive?(pid), "fixture process #{pid} is still running")
  end

  test "d2: a program that exits mid-script exits 1 naming the step it did not reach",
       %{root: root} do
    keys = for value <- ~w(x y z), do: %{"kind" => "press", "value" => value}

    result =
      replay(root, entry(%{"command" => ["python", @fixture, "once"], "reference" => keys}))

    assert result.code == 1, inspect(result)
    assert result.stderr =~ "exited before step 2"
    assert started?(result)
  end

  test "h: a success text already on the first screen that never leaves it exits 1",
       %{root: root} do
    result =
      replay(
        root,
        entry(%{
          "command" => ["python", @fixture, "deaf"],
          "success" => %{"text" => "fixture ready"}
        })
      )

    assert result.code == 1, inspect(result)
    assert result.stderr =~ "before the first key"
    assert started?(result)
  end

  test "i: a success text on the first screen that leaves and comes back exits 0",
       %{root: root} do
    keys = for value <- ~w(x a b c d e escape), do: %{"kind" => "press", "value" => value}

    result =
      replay(
        root,
        entry(%{
          "command" => ["python", @fixture, "roundtrip"],
          "success" => %{"text" => "home: no books yet"},
          "reference" => keys
        })
      )

    assert result.code == 0, inspect(result)
  end

  defp fullscreen(success, keys) do
    entry(%{
      "command" => ["python", @fixture, "fullscreen"],
      "success" => %{"text" => success},
      "reference" => for(value <- keys, do: %{"kind" => "press", "value" => value})
    })
  end

  test "j: a success text only on the alternate screen of a program that quit exits 1",
       %{root: root} do
    result = replay(root, fullscreen("fullscreen: done", ~w(a q)))

    assert result.code == 1, inspect(result)
    assert result.stderr =~ "the program had exited"
  end

  test "k: the alternate screen counts while it is on", %{root: root} do
    result = replay(root, fullscreen("fullscreen: done", ~w(a)))

    assert result.code == 0, inspect(result)
  end

  test "l: leaving the alternate screen gives the main screen back as it was", %{root: root} do
    result = replay(root, fullscreen("main: before the full screen", ~w(a q)))

    assert result.code == 0, inspect(result)
  end

  test "e: {tmp} arrives as a new empty directory and is gone at the end", %{root: root} do
    assert replay(root, entry()).code == 0
    %{"tmp" => tmp, "tmp_entries" => entries} = seen(root)

    assert entries == []
    refute String.contains?(tmp, "{tmp}")
    refute File.exists?(tmp)
  end

  test "f: the program's python is the caller's, not the driver's environment", %{root: root} do
    assert replay(root, entry()).code == 0

    assert same_file?(seen(root)["executable"], System.find_executable("python")),
           inspect(seen(root))
  end

  test "g: case a launched by Command.run/4, the criterion's route, passes", %{root: root} do
    write_task(root, entry())

    {:ok, result} =
      Command.run(root, "uv", ["run", "--script", driver(), "replay", "P1-U1"], timeout: 120_000)

    assert result.code == 0, inspect(result)
  end

  defp alive?(pid) do
    {out, _} = System.cmd("tasklist", ["/FI", "PID eq #{pid}", "/NH", "/FO", "CSV"])
    out =~ ~s("#{pid}")
  end
end
