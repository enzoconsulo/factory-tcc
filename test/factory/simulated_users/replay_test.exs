defmodule Factory.SimulatedUsers.ReplayTest do
  @moduledoc """
  FAB-705.4 (R-E4d): the replay criterion of a usage task. `replay_id/1` reads the id back from
  its command, `required_in_plan?/2` says when a phase plan must carry the usage task, and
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

    test "a terminal (stage screens) does not need it" do
      Application.put_env(:factory, :simulated_users, %{enabled: true, script: true})
      refute SimulatedUsers.required_in_plan?(@terminal, @screen)
      refute SimulatedUsers.required_in_plan?(%{"surface" => "terminal"}, @screen)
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
