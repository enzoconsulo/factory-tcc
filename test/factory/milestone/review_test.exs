defmodule Factory.Milestone.ReviewTest do
  @moduledoc """
  FAB-705.3 (R-E3c): after the mechanical pass of an interface phase's milestone, the screens are
  captured at every width of the roadmap's `quality` with the app up, and ONE paid reviewer
  (`Factory.Milestone.Review`, fake provider here) judges them against the rubric and the chosen
  tile. Anchored findings fail the milestone with judged correctives; the rest never does.

  The mechanical pass is cheap on purpose: `node` scripts (one VM boot of ~0.1 s each), not
  `elixir` ones, and the roadmap command is replaced by `:milestone`.

  `async: false`: the Oban instance is global and one test changes the application env.
  """

  use Factory.DataCase, async: false

  import Ecto.Query, only: [from: 2]

  alias Factory.Conception
  alias Factory.Conception.Capture
  alias Factory.Conception.Phases
  alias Factory.Milestone.Review
  alias Factory.Projects.Phase
  alias Factory.Projects.PlanningRun
  alias Factory.Projects.Project
  alias Factory.Provider.Fake
  alias Factory.Tasks.Task
  alias Factory.Tools.ProcessTree

  @gates ~w(contrast axe perf overflow e2e visual)

  @quality %{
    "contrast" => "AA",
    "axe" => "no serious or critical",
    "performance" => %{"metric" => "lcp_ms", "limit" => 2500},
    "widths" => [375, 768, 1280],
    "pages" => ["/"],
    "flows" => ["sign up and see the dashboard"]
  }

  describe "Capture.args/3" do
    test "a URL goes as it is, with the viewport asked for" do
      url = "http://127.0.0.1:4173/settings?tab=1"
      args = Capture.args(url, "shot.png", viewport: {375, 900}, profile: "prof")

      assert "--window-size=375,900" in args
      assert List.last(args) == url
      assert "--user-data-dir=prof" in args
    end

    test "a file keeps the arguments png/2 always used (1280x800, file:///)" do
      html = Path.join(System.tmp_dir!(), "tile-1.html")
      png = Path.join(System.tmp_dir!(), "tile-1.png")

      assert Capture.args(html, png, profile: "prof") == [
               "--headless",
               "--disable-gpu",
               "--hide-scrollbars",
               "--no-first-run",
               "--window-size=1280,800",
               "--user-data-dir=prof",
               "--screenshot=#{Path.expand(png)}",
               "file:///" <>
                 (html |> Path.expand() |> String.replace("\\", "/") |> String.trim_leading("/"))
             ]
    end
  end

  test "the default config reviews in Opus, and the doctrine carries both rubrics" do
    assert %{model: "opus-5", enabled: true} = Application.get_env(:factory, :milestone_review)

    doctrine = File.read!(Application.app_dir(:factory, "priv/doctrine/milestone-review.md"))

    for word <- ~w(hierarchy spacing palette typography empty loading error widths MAP.md anchor) do
      assert doctrine =~ ~r/#{word}/i, "the doctrine does not mention #{word}"
    end

    refute doctrine =~ "MAPA", "the generator writes MAP.md (FAB-407.16)"
    assert doctrine =~ ~s("verdict")
  end

  describe "the milestone of an interface phase" do
    @describetag timeout: 120_000

    setup do
      root = Path.join(System.tmp_dir!(), "review-#{System.unique_integer([:positive])}")
      File.mkdir_p!(root)
      on_exit(fn -> File.rm_rf(root) end)

      git!(root, ["init"])
      File.write!(Path.join(root, ".gitignore"), "_build/\n")
      git!(root, ["add", ".gitignore"])
      git!(root, ["commit", "-m", "init"])

      project =
        %Project{}
        |> Project.changeset(%{
          name: "review-#{System.unique_integer([:positive])}",
          path: root,
          conception_state: "awaiting_approval"
        })
        |> Repo.insert!()

      dir = Conception.directory(project)
      tiles = Path.join(dir, "style-tiles")
      File.mkdir_p!(tiles)
      File.write!(Path.join(tiles, "tile-1.html"), "<html><body>tile</body></html>")
      File.write!(Path.join(tiles, "tile-1.png"), "PNG")

      p1 = Map.put(entry("P1", []), "interface", true)
      roadmap = %{"quality" => @quality, "phases" => [p1, entry("P2", ["P1"])]}
      File.write!(Path.join(dir, "roadmap.json"), Jason.encode!(roadmap))

      File.mkdir_p!(Path.join(root, "_management"))
      File.write!(Path.join(root, "_management/MAP.md"), "# Map\n\nlib/app/router.ex\n")
      File.write!(Path.join(root, "_management/DECISIONS.md"), "# Decisions\n\n1. Phoenix\n")

      port = free_port()
      write_scripts(root)

      stages =
        [%{"name" => "serve", "command" => "node gates/serve.js", "port" => port}] ++
          Enum.map(@gates, &%{"name" => "gate:#{&1}", "command" => "node gates/check.js #{&1}"})

      File.write!(Path.join(root, "_management/ci.json"), Jason.encode!(%{"stages" => stages}))

      on_exit(fn ->
        case server_pid(root) do
          nil -> :ok
          pid -> ProcessTree.kill(pid)
        end
      end)

      {:ok, approved} = Conception.approve(project)
      {:ok, _} = Phases.plan_phase(approved, "P1", needle: script([plan_answer("P1")]))
      %{project: approved, phase: finish!(approved, "P1")}
    end

    test "three captures reach the Opus reviewer with the chosen tile; the spend is recorded",
         ctx do
      needle = script([answer("approved", []), plan_answer("P2")])

      assert {:ok, :planned, %{phase: "P2"}} =
               Phases.close_phase(ctx.project, ctx.phase, close_opts(needle))

      shots = captured()
      assert Enum.map(shots, & &1.viewport) == [{375, 900}, {768, 900}, {1280, 900}]
      assert Enum.all?(shots, &String.starts_with?(&1.url, "http://127.0.0.1:"))

      assert [review, _planner] = Fake.seen(needle)
      assert review.model == "opus-5"
      assert review.role == "reviewer"
      assert [%{cache_breakpoint: true, text: doctrine}] = review.prefix
      assert doctrine =~ "verdict"

      [%{content: message}] = review.messages

      for shot <- shots do
        assert File.exists?(shot.png)
        assert message =~ shot.png
      end

      screens = Path.join([Conception.directory(ctx.project), "milestones", "P1", "screens"])
      assert Path.join(screens, "index-375.png") in Enum.map(shots, & &1.png)

      [tile] = Conception.tiles(ctx.project)
      assert message =~ tile.png
      assert message =~ tile.html
      assert message =~ "lib/app/router.ex"
      assert message =~ "1. Phoenix"
      assert message =~ "tile 1"

      assert [%PlanningRun{model: "opus-5", reason: "milestone review, phase P1"}] =
               Repo.all(from(r in PlanningRun, where: r.project_id == ^ctx.project.id))

      assert Phases.state(ctx.project)["phases"]["P1"]["status"] == "done"
    end

    test "an anchored visual finding fails the milestone with ONE judged corrective", ctx do
      finding = %{
        "kind" => "visual",
        "page" => "/",
        "width" => 375,
        "what" => "the hero title overflows its card",
        "anchor" => "rubric: coherence between widths",
        "fix" => "let the title wrap below 400 px"
      }

      needle = script([answer("rejected", [finding])])

      assert {:ok, :milestone_failed} =
               Phases.close_phase(ctx.project, ctx.phase, close_opts(needle))

      assert [fix] = fixes(ctx.project)
      assert [%{level: :judged, command: nil, text: text}] = fix.criteria
      assert text =~ "the hero title overflows its card"
      assert text =~ "let the title wrap below 400 px"
      assert fix.context =~ "rubric: coherence between widths"
      assert fix.context =~ "index-375.png"
      assert fix.context =~ "## Rubric"

      state = Phases.state(ctx.project)["phases"]["P1"]
      assert state["milestone_failures"] == 1
      assert state["status"] == "planned"

      review_md = File.read!(review_path(ctx.project))
      assert review_md =~ "[julgado]"
      assert review_md =~ "rubric: coherence between widths"

      assert git!(ctx.project.path, ["status", "--porcelain", "--", "_management/conception"]) ==
               ""
    end

    test "a finding with no anchor is discarded and the phase is done", ctx do
      finding = %{
        "kind" => "architecture",
        "page" => "/",
        "width" => 1280,
        "what" => "feels reimplemented",
        "fix" => "reuse it"
      }

      needle = script([answer("rejected", [finding]), plan_answer("P2")])

      assert {:ok, :planned, %{phase: "P2"}} =
               Phases.close_phase(ctx.project, ctx.phase, close_opts(needle))

      assert fixes(ctx.project) == []
      assert Phases.state(ctx.project)["phases"]["P1"]["status"] == "done"

      review_md = File.read!(review_path(ctx.project))
      assert review_md =~ "Discarded"
      assert review_md =~ "feels reimplemented"
      refute review_md =~ "[julgado]"
    end

    test "a failed mechanical gate captures nothing and calls no reviewer", ctx do
      File.write!(Path.join([ctx.project.path, "gates", "contrast.fail"]), "contrast 3.1:1")
      needle = script([answer("approved", [])])

      assert {:ok, :milestone_failed} =
               Phases.close_phase(ctx.project, ctx.phase, close_opts(needle))

      assert Fake.seen(needle) == []
      assert captured() == []
      refute File.exists?(Path.join([Conception.directory(ctx.project), "milestones"]))
      assert [fix] = fixes(ctx.project)
      assert [%{command: "node gates/check.js contrast", needs_app: true}] = fix.criteria
    end

    test "a provider error leaves the milestone inconclusive and counts no failure", ctx do
      needle = script([{:error, :boom}])

      assert {:ok, :milestone_inconclusive} =
               Phases.close_phase(ctx.project, ctx.phase, close_opts(needle))

      state = Phases.state(ctx.project)["phases"]["P1"]
      assert state["milestone_failures"] in [nil, 0]
      assert state["status"] == "planned"
      assert state["last_milestone_inconclusive"]["gate"] == "review"
      assert fixes(ctx.project) == []
    end

    test "a capture that fails leaves the milestone inconclusive and calls no reviewer", ctx do
      needle = script([answer("approved", [])])
      capture = fn _url, _png, _opts -> {:error, :browser_unavailable} end

      assert {:ok, :milestone_inconclusive} =
               Phases.close_phase(ctx.project, ctx.phase,
                 milestone: &passed/2,
                 needle: needle,
                 capture: capture,
                 probe_ms: 50,
                 stop_wait_ms: 500
               )

      assert Fake.seen(needle) == []
      assert Phases.state(ctx.project)["phases"]["P1"]["milestone_failures"] in [nil, 0]
    end

    test "with the review disabled nothing is captured or called and the phase is done", ctx do
      previous = Application.get_env(:factory, :milestone_review)
      on_exit(fn -> Application.put_env(:factory, :milestone_review, previous) end)
      Application.put_env(:factory, :milestone_review, %{model: "opus-5", enabled: false})

      needle = script([plan_answer("P2")])

      assert {:ok, :planned, %{phase: "P2"}} =
               Phases.close_phase(ctx.project, ctx.phase, close_opts(needle))

      assert [%{role: "planner"}] = Fake.seen(needle)
      assert captured() == []
      assert Phases.state(ctx.project)["phases"]["P1"]["status"] == "done"
    end
  end

  test "Review.run with the review disabled approves without calling" do
    previous = Application.get_env(:factory, :milestone_review)
    on_exit(fn -> Application.put_env(:factory, :milestone_review, previous) end)
    Application.put_env(:factory, :milestone_review, %{model: "opus-5", enabled: false})

    needle = script([])
    project = %Project{id: 0, path: System.tmp_dir!()}
    assert Review.run(project, entry("P1", []), [], needle: needle) == :approved
    assert Fake.seen(needle) == []
  end

  # --- helpers ------------------------------------------------------------------------------

  defp close_opts(needle) do
    test = self()

    capture = fn url, png, opts ->
      send(test, {:captured, %{url: url, png: png, viewport: opts[:viewport]}})
      File.write!(png, "PNG")
      {:ok, png}
    end

    [milestone: &passed/2, needle: needle, capture: capture, probe_ms: 50, stop_wait_ms: 500]
  end

  defp passed(_project, _entry), do: :passed

  defp captured(acc \\ []) do
    receive do
      {:captured, shot} -> captured([shot | acc])
    after
      0 -> Enum.reverse(acc)
    end
  end

  defp review_path(project),
    do: Path.join([Conception.directory(project), "milestones", "P1", "review.md"])

  defp answer(verdict, findings) do
    body = Jason.encode!(%{"verdict" => verdict, "findings" => findings})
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

  defp free_port do
    {:ok, socket} = :gen_tcp.listen(0, ip: {127, 0, 0, 1})
    {:ok, port} = :inet.port(socket)
    :gen_tcp.close(socket)
    port
  end

  # A gate that fails when `gates/<name>.fail` exists, and a server that only opens the port.
  defp write_scripts(root) do
    gates = Path.join(root, "gates")
    File.mkdir_p!(gates)

    File.write!(Path.join(gates, "check.js"), """
    const fs = require("fs");
    const path = require("path");
    const fail = path.join(__dirname, process.argv[2] + ".fail");
    if (fs.existsSync(fail)) {
      console.log(fs.readFileSync(fail, "utf8"));
      process.exit(1);
    }
    """)

    File.write!(Path.join(gates, "serve.js"), """
    const fs = require("fs");
    const path = require("path");
    fs.writeFileSync(path.join(__dirname, "server.pid"), String(process.pid));
    require("net")
      .createServer((socket) => socket.end())
      .listen(Number(process.env.PORT), "127.0.0.1", () => console.log("listening"));
    """)
  end

  defp server_pid(root) do
    with {:ok, text} <- File.read(Path.join([root, "gates", "server.pid"])),
         {pid, _} <- Integer.parse(String.trim(text)) do
      pid
    else
      _ -> nil
    end
  end
end
