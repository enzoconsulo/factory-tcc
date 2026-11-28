defmodule Factory.SimulatedUsers.ReplayTest do
  @moduledoc """
  FAB-705.4 (R-E4d), FAB-705.9: the replay criterion of a usage task. `replay_id/1` reads the id
  back from its command (the page's or the terminal's driver), `required_in_plan?/2` says when a phase plan must carry the usage task, and
  `driver.mjs replay <id>` refuses an incomplete simulated task BEFORE looking for the app.

  `async: false`: the test changes the application env.
  """

  use ExUnit.Case, async: false

  alias Factory.SimulatedUsers

  setup do
    previous = Application.get_env(:factory, :simulated_users)

    on_exit(fn ->
      if previous,
        do: Application.put_env(:factory, :simulated_users, previous),
        else: Application.delete_env(:factory, :simulated_users)
    end)

    :ok
  end

  describe "replay_id/1" do
    test "is the inverse of replay_command/1" do
      assert SimulatedUsers.replay_id(SimulatedUsers.replay_command("P1-U1")) == {:ok, "P1-U1"}
    end

    test "another script or more than one id is not a replay" do
      assert SimulatedUsers.replay_id("node x.mjs replay P1-U1") == :error
      assert SimulatedUsers.replay_id(SimulatedUsers.replay_command("a b")) == :error
      assert SimulatedUsers.replay_id(SimulatedUsers.replay_command("")) == :error
      assert SimulatedUsers.replay_id("mix test test/x_test.exs") == :error
    end

    # FAB-705.9: the terminal driver's command is a replay too, and only the page's needs the app.
    test "reads both drivers back; only the page replay needs the app up" do
      page = SimulatedUsers.replay_command("P1-U1")
      terminal = SimulatedUsers.replay_command("P1-U1", :terminal)

      assert terminal == "uv run --script _management/simulated_users/terminal.py replay P1-U1"
      assert SimulatedUsers.replay_id(terminal) == {:ok, "P1-U1"}
      assert SimulatedUsers.replay_driver(page) == :page
      assert SimulatedUsers.replay_driver(terminal) == :terminal
      assert SimulatedUsers.replay_driver("uv run --script x.py replay P1-U1") == nil
      assert SimulatedUsers.replay_id(SimulatedUsers.replay_command("a b", :terminal)) == :error

      assert SimulatedUsers.replay_needs_app?(page)
      refute SimulatedUsers.replay_needs_app?(terminal)
      refute SimulatedUsers.replay_needs_app?("mix test")
    end

    # FAB-705.10: the real window replays one id or several in one call, never in a task.
    test "the real window: one or more ids, no app, and no single-id replay" do
      one = SimulatedUsers.replay_command("P1-U1", :window)
      three = SimulatedUsers.replay_command(~w(P1-U1 P1-U2 P1-U3), :window)

      assert one == "uv run --script _management/simulated_users/window.py replay P1-U1"

      assert three ==
               "uv run --script _management/simulated_users/window.py replay P1-U1 P1-U2 P1-U3"

      for command <- [one, three] do
        assert SimulatedUsers.replay_driver(command) == :window
        refute SimulatedUsers.replay_needs_app?(command)
        assert SimulatedUsers.replay_id(command) == :error
      end

      assert SimulatedUsers.replay_driver(SimulatedUsers.replay_command("", :window)) == nil
      assert SimulatedUsers.replay_driver(one <> "  P1-U2") == nil
    end
  end

  describe "window_hours_now/1 (FAB-705.10)" do
    @hours ["2026-11-28T09:00/2026-11-28T23:59", "2026-11-29T09:00/2026-11-29T23:59"]

    defp hours_at(hours, at) do
      Application.put_env(:factory, :simulated_users, %{window_hours: hours})
      SimulatedUsers.window_hours_now(NaiveDateTime.from_iso8601!(at))
    end

    test "inside a span with 5 minutes to spare: every span, joined as the driver reads them" do
      assert hours_at(@hours, "2026-11-28T20:00:00") == Enum.join(@hours, ",")
      assert hours_at(@hours, "2026-11-29T23:54:00") == Enum.join(@hours, ",")
    end

    test "outside, with an empty list, or 4 minutes to spare: nil" do
      assert hours_at(@hours, "2026-11-29T08:59:00") == nil
      assert hours_at(@hours, "2026-11-28T23:55:00") == nil
      assert hours_at([], "2026-11-28T20:00:00") == nil
      assert hours_at(["not hours"], "2026-11-28T20:00:00") == nil
    end

    test "the default and the test config never run it" do
      Application.delete_env(:factory, :simulated_users)
      assert SimulatedUsers.config().window_hours == []
      assert SimulatedUsers.window_hours_now() == nil
    end
  end

  describe "required_in_plan?/2" do
    @url %{"quality" => %{"flows" => ["sign up"]}}
    @terminal %{"surface" => "terminal", "quality" => %{"screens" => "stage"}}
    @screen %{"id" => "P1", "interface" => true}

    test "the default: the script on, the personas off (FAB-705.8)" do
      Application.delete_env(:factory, :simulated_users)
      assert %{script: true, enabled: false} = SimulatedUsers.config()
      assert SimulatedUsers.required_in_plan?(@url, @screen)
    end

    test "the script alone: a phase with a page needs the usage task" do
      Application.put_env(:factory, :simulated_users, %{enabled: false, script: true})
      assert SimulatedUsers.required_in_plan?(@url, @screen)
    end

    test "a phase without interface does not need it" do
      Application.put_env(:factory, :simulated_users, %{enabled: true, script: true})
      refute SimulatedUsers.required_in_plan?(@url, %{"id" => "P1"})
      refute SimulatedUsers.required_in_plan?(@url, %{"id" => "P1", "interface" => false})
    end

    test "a terminal needs it with the factory on Windows, where its driver runs (FAB-705.9)" do
      Application.put_env(:factory, :simulated_users, %{enabled: false, script: true})
      assert SimulatedUsers.required_in_plan?(@terminal, @screen, {:win32, :nt})
      assert SimulatedUsers.required_in_plan?(%{"surface" => "terminal"}, @screen, {:win32, :nt})
      refute SimulatedUsers.required_in_plan?(@terminal, @screen, {:unix, :linux})
      refute SimulatedUsers.required_in_plan?(@terminal, %{"id" => "P1"}, {:win32, :nt})
    end

    test "a stage screen of a phone or a desktop window does not need it: no driver" do
      Application.put_env(:factory, :simulated_users, %{enabled: true, script: true})

      for surface <- ["mobile", "desktop"] do
        stage = %{"surface" => surface, "quality" => %{"screens" => "stage"}}
        refute SimulatedUsers.required_in_plan?(stage, @screen, {:win32, :nt})
        assert SimulatedUsers.required_in_plan?(%{"surface" => surface}, @screen, {:win32, :nt})
      end
    end

    test "both keys off: no usage task" do
      Application.put_env(:factory, :simulated_users, %{enabled: false, script: false})
      refute SimulatedUsers.required_in_plan?(@url, @screen)
    end

    test "the personas alone still need it" do
      Application.put_env(:factory, :simulated_users, %{enabled: true, script: false})
      assert SimulatedUsers.required_in_plan?(@url, @screen)
    end
  end

  describe "driver.mjs replay" do
    setup do
      root = Path.join(System.tmp_dir!(), "replay-#{System.unique_integer([:positive])}")
      File.mkdir_p!(Path.join([root, "_management", "simulated_users"]))
      on_exit(fn -> File.rm_rf(root) end)
      %{root: root}
    end

    defp replay(root, entry) do
      File.write!(
        Path.join([root, "_management", "simulated_users", "tasks.json"]),
        Jason.encode!([entry])
      )

      driver = Application.app_dir(:factory, "priv/simulated_users/driver.mjs")

      System.cmd("node", [driver, "replay", "P1-U1"],
        cd: root,
        stderr_to_stdout: true,
        env: [{"FACTORY_APP_URL", nil}]
      )
    end

    defp complete do
      %{
        "id" => "P1-U1",
        "goal" => "add a card",
        "start_path" => "/",
        "success" => %{"role" => "heading", "name" => "Card added"},
        "reference" => [%{"kind" => "click", "role" => "button", "name" => "Add"}]
      }
    end

    test "an entry without goal exits 1 before looking for the app", %{root: root} do
      {output, code} = replay(root, Map.delete(complete(), "goal"))

      assert code == 1
      assert output =~ "incomplete"
      assert output =~ "goal"
    end

    test "every missing field is named", %{root: root} do
      entry = complete() |> Map.delete("start_path") |> Map.put("reference", [])
      {output, 1} = replay(root, Map.put(entry, "success", %{"role" => "heading"}))

      assert output =~ "needs start_path, success.name, reference"
    end

    test "a complete entry and no app exits 2, as before", %{root: root} do
      {output, code} = replay(root, complete())

      assert code == 2
      assert output =~ "app not reachable"
    end
  end
end
