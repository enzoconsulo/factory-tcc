defmodule Factory.Milestone.ScreensStageTest do
  @moduledoc """
  FAB-705.7: where the screen does not open in a browser (terminal, native window), the project
  writes its own screens in the `gate:screens` stage of `_management/ci.json`, one file per name
  (`<name>.png`, or `<name>.txt` that the factory renders), and the milestone review judges them
  as it judges the captures of a running app. No `serve` stage here.

  `async: false`: the Oban instance is global (the same as `Factory.Milestone.ReviewTest`).
  """

  use Factory.DataCase, async: false

  import Ecto.Query, only: [from: 2]

  alias Factory.Conception
  alias Factory.Conception.Phases
  alias Factory.Conception.Surface
  alias Factory.Milestone.Gates
  alias Factory.Projects.Phase
  alias Factory.Projects.Project
  alias Factory.Provider.Fake
  alias Factory.Tasks.Task

  @stage_quality %{
    "contrast" => "AA",
    "axe" => "no serious or critical",
    "performance" => nil,
    "widths" => [],
    "pages" => ["main", "detail"],
    "flows" => ["add a habit and see it listed"],
    "screens" => "stage"
  }

  @url_quality %{
    "contrast" => "AA",
    "axe" => "no serious or critical",
    "performance" => %{"metric" => "lcp_ms", "limit" => 2500},
    "widths" => [375, 768, 1280],
    "pages" => ["/"],
    "flows" => ["sign up"]
  }

  describe "Gates.criteria/3 by the screens mode" do
    setup do
      root = Path.join(System.tmp_dir!(), "gates-stage-#{System.unique_integer([:positive])}")
      File.mkdir_p!(Path.join(root, "_management"))
      on_exit(fn -> File.rm_rf(root) end)
      %{root: root}
    end

    test "stage: e2e then screens, the screens text names the screens and the folder", %{
      root: root
    } do
      stages = [%{"name" => "gate:screens", "command" => "node gates/screens.js"}]
      File.write!(Path.join(root, "_management/ci.json"), Jason.encode!(%{"stages" => stages}))

      roadmap = %{"quality" => @stage_quality}
      criteria = Gates.criteria(roadmap, %{"id" => "P1", "interface" => true}, root)

      assert Enum.map(criteria, & &1.gate) == ["e2e", "screens"]

      assert [%{missing: true}, %{missing: false, command: "node gates/screens.js", text: text}] =
               criteria

      assert text =~ "main, detail"
      assert text =~ "_management/conception/milestones/P1/screens"

      path = Gates.write_contract(roadmap, nil, root, %{"id" => "P1"})
      contract = path |> File.read!() |> Jason.decode!()

      # Relative to the project root (R-U11): the file is committed, and a worktree inherits it.
      assert contract["screens"] == %{
               "dir" => "_management/conception/milestones/P1/screens",
               "names" => ["main", "detail"]
             }
    end

    test "missing_screens/3 looks in the folder of the tree it is given (a worktree)", %{
      root: root
    } do
      roadmap = %{"quality" => @stage_quality}
      entry = %{"id" => "P1"}
      _path = Gates.write_contract(roadmap, nil, root, entry)

      worktree = Path.join(System.tmp_dir!(), "wt-#{System.unique_integer([:positive])}")
      on_exit(fn -> File.rm_rf(worktree) end)
      File.mkdir_p!(Gates.screens_dir(worktree, "P1"))

      for name <- ~w(main detail),
          do: File.write!(Gates.screens_dir(worktree, "P1") <> "/#{name}.txt", "x")

      assert Gates.missing_screens(roadmap, entry, worktree) == []
      assert Gates.missing_screens(roadmap, entry, root) == ["main", "detail"]
    end

    test "url: the six gates of today, and the contract has no screens", %{root: root} do
      roadmap = %{"quality" => @url_quality}
      criteria = Gates.criteria(roadmap, %{"id" => "P1", "interface" => true}, root)
      assert Enum.map(criteria, & &1.gate) == ~w(contrast axe perf overflow e2e visual)

      contract = roadmap |> Gates.write_contract(nil, root) |> File.read!() |> Jason.decode!()
      refute Map.has_key?(contract, "screens")
    end
  end

  describe "the milestone of a phase whose screens come from the project" do
    @describetag timeout: 120_000

    setup do
      root = Path.join(System.tmp_dir!(), "stage-#{System.unique_integer([:positive])}")
      File.mkdir_p!(root)
      on_exit(fn -> File.rm_rf(root) end)

      git!(root, ["init"])
      File.write!(Path.join(root, ".gitignore"), "_build/\n")
      git!(root, ["add", ".gitignore"])
      git!(root, ["commit", "-m", "init"])

      project =
        %Project{}
        |> Project.changeset(%{
          name: "stage-#{System.unique_integer([:positive])}",
          path: root,
          conception_state: "awaiting_approval"
        })
        |> Repo.insert!()

      dir = Conception.directory(project)
      tiles = Path.join(dir, "style-tiles")
      File.mkdir_p!(tiles)
      File.write!(Path.join(tiles, "tile-1.html"), "<html><body>tile</body></html>")
      File.write!(Path.join(tiles, "tile-1.png"), "PNG")

      write_roadmap(dir, "terminal", @stage_quality)

      File.mkdir_p!(Path.join(root, "_management"))
      File.write!(Path.join(root, "_management/MAP.md"), "# Map\n\nlib/app/cli.ex\n")
      File.write!(Path.join(root, "_management/DECISIONS.md"), "# Decisions\n\n1. Owl\n")

      write_scripts(root)
      write_stages(root, ~w(e2e screens))

      {:ok, approved} = Conception.approve(project)
      {:ok, _} = Phases.plan_phase(approved, "P1", needle: script([plan_answer("P1")]))
      %{project: approved, phase: finish!(approved, "P1"), dir: dir}
    end

    test "two texts: two local captures in the terminal frame, the reviewer sees names, no px",
         ctx do
      fixture(ctx.project, "main.txt", "\e[1mHabits\e[0m\n\e[32m[x]\e[0m read")
      fixture(ctx.project, "detail.txt", "detail <view>")
      needle = script([answer("approved"), plan_answer("P2")])

      outcome = Phases.close_phase(ctx.project, ctx.phase, close_opts(needle))
      assert match?({:ok, :planned, %{phase: "P2"}}, outcome), failure_of(ctx.project)

      shots = captured()
      assert length(shots) == 2

      for shot <- shots do
        assert String.ends_with?(shot.target, ".html")
        refute String.starts_with?(shot.target, "http")
        assert {1000, height} = shot.viewport
        assert height >= 600
      end

      assert File.read!(hd(shots).target) =~ "font-weight:bold"

      assert [review, _planner] = Fake.seen(needle)
      [%{content: message}] = review.messages
      assert message =~ "screen `main`"
      assert message =~ "screen `detail`"
      assert message =~ "xterm"
      refute message =~ "px"

      assert Phases.state(ctx.project)["phases"]["P1"]["status"] == "done"
    end

    test "a ready image (desktop, stage) is not captured: the reviewer gets the file", ctx do
      write_roadmap(ctx.dir, "desktop", %{@stage_quality | "pages" => ["main"]})
      fixture(ctx.project, "main.png", "PNG")
      needle = script([answer("approved"), plan_answer("P2")])

      outcome = Phases.close_phase(ctx.project, ctx.phase, close_opts(needle))
      assert match?({:ok, :planned, _}, outcome), failure_of(ctx.project)

      assert captured() == []
      [%{messages: [%{content: message}]}, _planner] = Fake.seen(needle)
      assert message =~ Path.join(Gates.screens_dir(ctx.project.path, "P1"), "main.png")
      refute message =~ "xterm"
    end

    test "an svg (the toolkit's export) is captured in the surface's frame and reviewed", ctx do
      write_roadmap(ctx.dir, "desktop", %{@stage_quality | "pages" => ["main"]})
      fixture(ctx.project, "main.svg", "<svg xmlns='http://www.w3.org/2000/svg'/>")
      needle = script([answer("approved"), plan_answer("P2")])

      outcome = Phases.close_phase(ctx.project, ctx.phase, close_opts(needle))
      assert match?({:ok, :planned, _}, outcome), failure_of(ctx.project)

      screens = Gates.screens_dir(ctx.project.path, "P1")
      png = Path.join(screens, "main.png")
      assert [shot] = captured()
      assert shot.target == Path.join(screens, "main.svg")
      assert shot.png == png
      assert shot.viewport == Surface.frame(:desktop)

      [%{messages: [%{content: message}]}, _planner] = Fake.seen(needle)
      assert message =~ png
    end

    test "a png and an svg of the same name: the png goes, nothing is captured", ctx do
      write_roadmap(ctx.dir, "desktop", %{@stage_quality | "pages" => ["main"]})
      fixture(ctx.project, "main.png", "PNG")
      fixture(ctx.project, "main.svg", "<svg/>")
      needle = script([answer("approved"), plan_answer("P2")])

      outcome = Phases.close_phase(ctx.project, ctx.phase, close_opts(needle))
      assert match?({:ok, :planned, _}, outcome), failure_of(ctx.project)
      assert captured() == []
    end

    test "an svg of 2 MB and one byte is not a screen: the milestone fails with the limit", ctx do
      write_roadmap(ctx.dir, "desktop", %{@stage_quality | "pages" => ["main"]})
      fixture(ctx.project, "main.svg", :binary.copy("x", 2 * 1024 * 1024 + 1))
      needle = script([])

      assert {:ok, :milestone_failed} =
               Phases.close_phase(ctx.project, ctx.phase, close_opts(needle))

      assert [fix] = fixes(ctx.project)
      assert fix.title =~ "gate screens"
      assert fix.context =~ "2 MB"
      assert captured() == []
    end

    test "an undeclared gate:screens fails the milestone with the corrective that declares it",
         ctx do
      write_stages(ctx.project.path, ~w(e2e))
      needle = script([])

      assert {:ok, :milestone_failed} =
               Phases.close_phase(ctx.project, ctx.phase, close_opts(needle))

      assert [fix] = fixes(ctx.project)
      assert fix.title =~ "declare gate:screens"
      assert [%{command: nil, level: :inspected}] = fix.criteria
      assert Fake.seen(needle) == []
    end

    test "a gate that passes without writing `detail` fails, even with an old detail.png", ctx do
      fixture(ctx.project, "main.txt", "main")
      screens = Gates.screens_dir(ctx.project.path, "P1")
      File.mkdir_p!(screens)
      File.write!(Path.join(screens, "detail.png"), "OLD")
      needle = script([])

      assert {:ok, :milestone_failed} =
               Phases.close_phase(ctx.project, ctx.phase, close_opts(needle))

      assert [fix] = fixes(ctx.project)
      assert fix.title =~ "gate screens"
      assert [%{command: "node gates/screens.js", level: :executed}] = fix.criteria
      assert fix.context =~ "detail"
      assert captured() == []
    end

    test "url mode without a server is still inconclusive (no_server)", ctx do
      write_roadmap(ctx.dir, "web", @url_quality)
      write_stages(ctx.project.path, ~w(contrast axe perf overflow e2e visual))
      needle = script([])

      assert {:ok, :milestone_inconclusive} =
               Phases.close_phase(ctx.project, ctx.phase, close_opts(needle))

      inconclusive = Phases.state(ctx.project)["phases"]["P1"]["last_milestone_inconclusive"]
      assert inconclusive["output_tail"] =~ "no_server"
      assert Fake.seen(needle) == []
    end
  end

  # --- helpers ------------------------------------------------------------------------------

  defp write_roadmap(dir, surface, quality) do
    p1 = Map.put(entry("P1", []), "interface", true)
    roadmap = %{"surface" => surface, "quality" => quality, "phases" => [p1, entry("P2", ["P1"])]}
    File.write!(Path.join(dir, "roadmap.json"), Jason.encode!(roadmap))
  end

  defp write_stages(root, gates) do
    stages = Enum.map(gates, &%{"name" => "gate:#{&1}", "command" => command(&1)})
    File.write!(Path.join(root, "_management/ci.json"), Jason.encode!(%{"stages" => stages}))
  end

  defp command("screens"), do: "node gates/screens.js"
  defp command(gate), do: "node gates/check.js #{gate}"

  # What the project's `gate:screens` writes: the files of `gates/screens/`, by name.
  defp fixture(project, name, content) do
    dir = Path.join([project.path, "gates", "screens"])
    File.mkdir_p!(dir)
    File.write!(Path.join(dir, name), content)
  end

  defp write_scripts(root) do
    gates = Path.join(root, "gates")
    File.mkdir_p!(gates)
    File.write!(Path.join(gates, "check.js"), "process.exit(0);\n")

    File.write!(Path.join(gates, "screens.js"), """
    const fs = require("fs");
    const path = require("path");
    const contract = path.join(__dirname, "..", "_management", "conception", "quality-gates.json");
    const { screens } = JSON.parse(fs.readFileSync(contract, "utf8"));
    for (const name of screens.names) {
      for (const ext of [".png", ".txt", ".svg"]) {
        const from = path.join(__dirname, "screens", name + ext);
        if (fs.existsSync(from)) fs.copyFileSync(from, path.join(screens.dir, name + ext));
      }
    }
    """)
  end

  defp failure_of(project) do
    p1 = Phases.state(project)["phases"]["P1"]

    "last_milestone_failure: " <>
      inspect(p1["last_milestone_failure"], pretty: true) <>
      "\nlast_milestone_inconclusive: " <>
      inspect(p1["last_milestone_inconclusive"], pretty: true)
  end

  defp close_opts(needle) do
    test = self()

    capture = fn target, png, opts ->
      send(test, {:captured, %{target: target, png: png, viewport: opts[:viewport]}})
      File.write!(png, "PNG")
      {:ok, png}
    end

    [milestone: fn _project, _entry -> :passed end, needle: needle, capture: capture]
  end

  defp captured(acc \\ []) do
    receive do
      {:captured, shot} -> captured([shot | acc])
    after
      0 -> Enum.reverse(acc)
    end
  end

  defp answer(verdict) do
    body =
      Jason.encode!(%{
        "verdict" => verdict,
        "findings" => [],
        "scores" => Map.new([1, 2, 3, 4, 5, 6, 7, 10, 11], &{"#{&1}", 4})
      })

    Fake.response(blocks: [%{type: :text, text: "Reviewed.\n```json\n#{body}\n```"}])
  end

  defp entry(id, depends_on) do
    %{
      "id" => id,
      "title" => "phase #{id}",
      "objective" => "what is true after #{id}",
      "deliverables" => ["thing #{id}"],
      "milestone" => %{"criterion" => "#{id} works", "command" => "mix test test/x_test.exs"},
      "planned_tasks" => Enum.map(1..8, &"task #{id}.#{&1}"),
      "depends_on" => depends_on
    }
  end

  defp plan_answer(version) do
    tasks =
      for id <- 1..8 do
        %{
          "id" => id,
          "title" => "#{version} task #{id}",
          "goal" => "part #{id}",
          "context" => "c",
          "areas" => ["lib/#{String.downcase(version)}_#{id}.ex", "test/x_#{id}_test.exs"],
          "criteria" => [%{"text" => "ok", "command" => "mix test test/x_#{id}_test.exs"}],
          "dependencies" => [],
          "reads" => []
        }
      end

    phases = [
      %{
        "version" => version,
        "title" => "phase #{version}",
        "milestones" => [%{"title" => "m", "task" => 1}]
      }
    ]

    body = Jason.encode!(%{"tasks" => tasks, "phases" => phases})
    Fake.response(blocks: [%{type: :text, text: "```json\n#{body}\n```"}])
  end

  defp script(list) do
    {:ok, needle} = Fake.start(script: list)
    needle
  end

  defp finish!(project, version) do
    from(t in Task, where: t.project_id == ^project.id and like(t.title, ^"#{version} %"))
    |> Repo.update_all(set: [status: :done])

    Repo.get_by!(Phase, project_id: project.id, version: version)
  end

  defp fixes(project) do
    Repo.all(
      from(t in Task,
        where: t.project_id == ^project.id and like(t.title, "P1 fix%"),
        preload: [:areas, :criteria]
      )
    )
  end

  defp git!(root, args) do
    {out, 0} =
      System.cmd("git", ["-c", "user.name=t", "-c", "user.email=t@t" | args],
        cd: root,
        stderr_to_stdout: true
      )

    out
  end
end
