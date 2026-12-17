defmodule Factory.Conception.UsageTasksPlanTest do
  @moduledoc """
  FAB-705.4 (R-E4d): with the simulated users on, planning an interface phase asks for the task
  that writes the usage tasks (`<usage-tasks>`, with the roadmap's `quality.flows`), requires it
  in the plan and installs `driver.mjs` in the project. Off, or a phase without interface: the
  request, the options and the disk are those of before.

  `async: false`: the test changes the application env.
  """

  use Factory.DataCase, async: false

  alias Factory.Conception
  alias Factory.Conception.Phases
  alias Factory.Projects.Project
  alias Factory.Provider.Fake
  alias Factory.Queue.Workspace
  alias Factory.SimulatedUsers
  alias Factory.Tools.Command

  @tasks_file "_management/simulated_users/tasks.json"

  # The terminal's usage script is planned only where its driver runs (FAB-705.9).
  @windows_only if(match?({:win32, _}, :os.type()),
                  do: [],
                  else: [skip: "the terminal driver runs on Windows only"]
                )

  setup do
    previous = Application.get_env(:factory, :simulated_users)

    on_exit(fn ->
      if previous,
        do: Application.put_env(:factory, :simulated_users, previous),
        else: Application.delete_env(:factory, :simulated_users)
    end)

    root = Path.join(System.tmp_dir!(), "usageplan-#{System.unique_integer([:positive])}")
    File.mkdir_p!(root)
    on_exit(fn -> File.rm_rf(root) end)
    %{root: root}
  end

  defp project!(root, interface?, extra \\ %{}) do
    project =
      %Project{}
      |> Project.changeset(%{
        name: "usageplan-#{System.unique_integer([:positive])}",
        path: root,
        conception_state: "awaiting_approval"
      })
      |> Repo.insert!()

    dir = Conception.directory(project)
    File.mkdir_p!(dir)

    phase = %{
      "id" => "P1",
      "title" => "phase P1",
      "objective" => "the board works",
      "deliverables" => ["board"],
      "milestone" => %{"criterion" => "P1 works", "command" => "mix test test/x_test.exs"},
      "planned_tasks" => Enum.map(1..8, &"task #{&1}"),
      "depends_on" => []
    }

    phase = if interface?, do: Map.put(phase, "interface", true), else: phase

    roadmap =
      Map.merge(
        %{
          "phases" => [phase],
          "quality" => %{
            "performance" => %{"metric" => "lcp_ms", "limit" => 2500},
            "flows" => ["FLOW-ONE: create a board", "FLOW-TWO: move a card"]
          }
        },
        extra
      )

    File.write!(Path.join(dir, "roadmap.json"), Jason.encode!(roadmap))
    {:ok, approved} = Conception.approve(project)
    approved
  end

  defp task_json(id) do
    %{
      "id" => id,
      "title" => "task #{id}",
      "goal" => "part #{id}",
      "context" => "c",
      "areas" =>
        ["lib/p1_#{id}.ex", "test/x_#{id}_test.exs"] ++
          if(id == 1, do: ["_management/ci.json"], else: []),
      "criteria" => [%{"text" => "ok", "command" => "mix test test/x_#{id}_test.exs"}],
      "dependencies" => [],
      "reads" => []
    }
  end

  defp usage_task(driver \\ :page) do
    %{
      "id" => 9,
      "title" => "usage tasks",
      "goal" => "the reference paths exist",
      "context" => "c",
      "areas" => [@tasks_file],
      "criteria" =>
        for(
          n <- 1..3,
          do: %{
            "text" => "U#{n}",
            "command" => SimulatedUsers.replay_command("P1-U#{n}", driver)
          }
        ),
      "dependencies" => [1],
      "reads" => ["lib/p1_1.ex"]
    }
  end

  defp answer(extra, milestones) do
    plan = %{
      "tasks" => Enum.map(1..8, &task_json/1) ++ extra,
      "phases" => [
        %{
          "version" => "P1",
          "title" => "phase P1",
          "milestones" => Enum.map(milestones, &%{"title" => "m", "task" => &1})
        }
      ]
    }

    Fake.response(blocks: [%{type: :text, text: "```json\n#{Jason.encode!(plan)}\n```"}])
  end

  defp script(list) do
    {:ok, needle} = Fake.start(script: list)
    needle
  end

  defp first_message(needle) do
    [first | _] = Fake.seen(needle)
    first.messages |> List.first() |> Map.fetch!(:content)
  end

  defp driver(root), do: Path.join([root, "_management", "simulated_users", "driver.mjs"])

  defp terminal_driver(root),
    do: Path.join([root, "_management", "simulated_users", "terminal.py"])

  test "on, an interface phase asks for the usage task and installs the driver", %{root: root} do
    Application.put_env(:factory, :simulated_users, %{enabled: true})
    project = project!(root, true)
    needle = script([answer([usage_task()], [1, 9])])

    assert {:ok, %{phase: "P1"}} = Phases.plan_phase(project, "P1", needle: needle)

    message = first_message(needle)
    assert message =~ "<usage-tasks>"
    assert message =~ "FLOW-ONE: create a board"
    assert message =~ "FLOW-TWO: move a card"
    assert message =~ "node _management/simulated_users/driver.mjs replay P1-U"
    assert File.regular?(driver(root))
  end

  test "on, an interface plan without the usage task is refused", %{root: root} do
    Application.put_env(:factory, :simulated_users, %{enabled: true})
    project = project!(root, true)
    needle = script([answer([], [1]), answer([], [1])])

    assert {:error, {:usage_tasks_invalid, "P1", :missing}} =
             Phases.plan_phase(project, "P1", needle: needle)

    refute File.exists?(driver(root))
  end

  test "off, the request has no usage tasks and the plan without one is written",
       %{root: root} do
    Application.put_env(:factory, :simulated_users, %{enabled: false, script: false})
    project = project!(root, true)
    needle = script([answer([], [1])])

    assert {:ok, %{phase: "P1"}} = Phases.plan_phase(project, "P1", needle: needle)
    refute first_message(needle) =~ "<usage-tasks>"
    refute File.exists?(driver(root))
  end

  test "on, a phase without interface is planned as before", %{root: root} do
    Application.put_env(:factory, :simulated_users, %{enabled: true})
    project = project!(root, false)
    needle = script([answer([], [1])])

    assert {:ok, %{phase: "P1"}} = Phases.plan_phase(project, "P1", needle: needle)
    refute first_message(needle) =~ "<usage-tasks>"
    refute File.exists?(driver(root))
  end

  describe "the default config: the usage script on, the personas off (FAB-705.8)" do
    setup do
      Application.delete_env(:factory, :simulated_users)
      :ok
    end

    test "a phase with a page asks for the usage task and refuses a plan without it",
         %{root: root} do
      project = project!(root, true)
      needle = script([answer([], [1]), answer([], [1])])

      assert {:error, {:usage_tasks_invalid, "P1", :missing}} =
               Phases.plan_phase(project, "P1", needle: needle)

      assert first_message(needle) =~ "<usage-tasks>"
    end

    @terminal %{
      "surface" => "terminal",
      "quality" => %{"screens" => "stage", "pages" => ["main"], "flows" => ["FLOW-ONE"]}
    }

    @tag @windows_only
    test "c. a terminal phase asks for the terminal usage task and installs its driver",
         %{root: root} do
      project = project!(root, true, @terminal)
      needle = script([answer([usage_task(:terminal)], [1, 9])])

      assert {:ok, %{phase: "P1"}} = Phases.plan_phase(project, "P1", needle: needle)

      message = first_message(needle)
      assert message =~ "<usage-tasks>"
      assert message =~ ~s("command": [)
      assert message =~ "uv run --script _management/simulated_users/terminal.py replay P1-U"
      assert message =~ "pseudoconsole"
      refute message =~ "start_path"
      assert File.regular?(terminal_driver(root))
      refute File.exists?(driver(root))
    end

    @tag @windows_only
    test "c. a terminal plan whose replays are the page's is refused", %{root: root} do
      project = project!(root, true, @terminal)
      needle = script([answer([usage_task()], [1, 9]), answer([usage_task()], [1, 9])])

      assert {:error, {:usage_tasks_invalid, "P1", {:driver, "P1-U1", :terminal}}} =
               Phases.plan_phase(project, "P1", needle: needle)
    end
  end

  describe "the driver is where the replay runs (FAB-705.8)" do
    defp git!(dir, args) do
      {:ok, %{code: 0, stdout: out}} = Command.run(dir, "git", args)
      String.trim(out)
    end

    test "g. a task tree born after the plan has the driver; the main tree lists nothing",
         %{root: root} do
      tree_has_driver(root, %{}, &driver/1, "driver.mjs")
    end

    @tag @windows_only
    test "g. a terminal phase's task tree has terminal.py (FAB-705.9)", %{root: root} do
      tree_has_driver(root, @terminal, &terminal_driver/1, "terminal.py")
    end

    defp tree_has_driver(root, roadmap, path_of, name) do
      Application.delete_env(:factory, :simulated_users)
      git!(root, ["init", "-b", "main"])
      git!(root, ["config", "user.email", "factory@test.local"])
      git!(root, ["config", "user.name", "Factory Test"])
      File.write!(Path.join(root, "README.md"), "hello
")
      git!(root, ["add", "-A"])
      git!(root, ["commit", "-m", "initial"])

      project = project!(root, true, roadmap)
      driver = if roadmap == %{}, do: :page, else: :terminal
      needle = script([answer([usage_task(driver)], [1, 9])])
      assert {:ok, %{phase: "P1"}} = Phases.plan_phase(project, "P1", needle: needle)

      wt = Path.join(root <> "-wt", "trees")
      File.mkdir_p!(wt)
      on_exit(fn -> File.rm_rf(root <> "-wt") end)
      task = %{code: "T-001", project: %{id: project.id, path: root}}

      opts = [
        isolation: :worktree,
        worktree_base: wt,
        free_mb: fn _ -> {:ok, 100_000} end,
        gate_attempts: 2,
        gate_sleep_ms: 5
      ]

      assert {:ok, %{root: tree, mode: :worktree}} = Workspace.for_task(task, :builder, opts)

      installed = Application.app_dir(:factory, "priv/simulated_users/" <> name)
      # git may check files out with CRLF on Windows.
      same = &(&1 |> File.read!() |> String.replace("\r\n", "\n"))
      assert same.(path_of.(tree)) == same.(installed)

      assert git!(root, ["status", "--porcelain", "--", "_management/simulated_users"]) == ""
    end
  end
end
