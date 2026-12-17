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
  alias Factory.Queue.Worker.MechanicalPass
  alias Factory.Tasks.Task
  alias Factory.Tools.Command
  alias Factory.Tools.ProcessTree

  @scores Map.new([1, 2, 3, 4, 5, 6, 7, 10, 11], &{"#{&1}", 4})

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
      args = Capture.args(url, "shot.png", viewport: {375, 900}, browser: "edge")

      assert ["--viewport", "375x900"] in Enum.chunk_every(args, 2, 1)
      assert List.last(args) == url
      assert ["--browser", "edge"] in Enum.chunk_every(args, 2, 1)
    end

    test "a file is laid out at 1280x800 by the DevTools script, as a file:/// URL" do
      html = Path.join(System.tmp_dir!(), "tile-1.html")
      png = Path.join(System.tmp_dir!(), "tile-1.png")

      assert Capture.args(html, png, browser: "edge") == [
               Application.app_dir(:factory, "priv/interface_gate/check.mjs"),
               "--browser",
               "edge",
               "--screenshot",
               Path.expand(png),
               "--viewport",
               "1280x800",
               "--timeout",
               "60000",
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

  # FAB-503.8 (R-Z3c): the port probe can cut a connection the app just accepted. A real HTTP
  # server ignores the cut; the stand-in `serve.js` must too, or it dies of what the factory did.
  test "the stand-in server survives a reset connection and keeps answering" do
    root = Path.join(System.tmp_dir!(), "serve-reset-#{System.unique_integer([:positive])}")
    File.mkdir_p!(root)
    write_scripts(root)

    on_exit(fn ->
      if pid = server_pid(root), do: ProcessTree.kill(pid)
      File.rm_rf(root)
    end)

    port = free_port()

    app =
      Port.open({:spawn_executable, System.find_executable("node")}, [
        :binary,
        :exit_status,
        :stderr_to_stdout,
        args: [Path.join([root, "gates", "serve.js"])],
        env: [{~c"PORT", ~c"#{port}"}]
      ])

    assert_receive {^app, {:data, "listening" <> _}}, 10_000

    for _cut <- 1..5 do
      {:ok, socket} = :gen_tcp.connect({127, 0, 0, 1}, port, [linger: {true, 0}], 1_000)
      :gen_tcp.close(socket)
    end

    refute_receive {^app, {:exit_status, _}}, 1_000
    assert {:ok, socket} = :gen_tcp.connect({127, 0, 0, 1}, port, [active: false], 1_000)
    assert {:error, :closed} = :gen_tcp.recv(socket, 0, 1_000)
    :gen_tcp.close(socket)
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

    test "a refined choice makes the final screen the reference, not the raw tile", ctx do
      tiles = Path.join(Conception.directory(ctx.project), "style-tiles")
      File.write!(Path.join(tiles, "tile-2.png"), "PNG")
      File.write!(Path.join(tiles, "final.html"), "<html></html>")
      File.write!(Path.join(tiles, "final.png"), "PNG")
      File.write!(Path.join(tiles, "choice.json"), ~s({"tile": 2, "refined": true}))
      File.write!(Path.join(Conception.directory(ctx.project), "APPROVAL.md"), "tile 2")

      needle = script([answer("approved", []), plan_answer("P2")])
      Phases.close_phase(ctx.project, ctx.phase, close_opts(needle))

      [review | _] = Fake.seen(needle)
      message = hd(review.messages).content
      assert message =~ "final screen (refined from tile 2)"
      assert message =~ "final.png"
      refute message =~ "tile-2.png"
    end

    test "three captures reach the Opus reviewer with the chosen tile; the spend is recorded",
         ctx do
      needle = script([answer("approved", []), plan_answer("P2")])

      outcome = Phases.close_phase(ctx.project, ctx.phase, close_opts(needle))
      assert match?({:ok, :planned, %{phase: "P2"}}, outcome), failure_of(ctx.project)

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

      assert Enum.map(fix.criteria, & &1.level) == [:judged], failure_of(ctx.project)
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

    # R-Z32: the screens are captured for the page gate, but the paid reviewer never runs.
    test "a failed mechanical gate calls no reviewer and judges no screen", ctx do
      File.write!(Path.join([ctx.project.path, "gates", "contrast.fail"]), "contrast 3.1:1")
      needle = script([answer("approved", [])])

      assert {:ok, :milestone_failed} =
               Phases.close_phase(ctx.project, ctx.phase, close_opts(needle))

      assert Fake.seen(needle) == []

      refute File.exists?(
               Path.join([Conception.directory(ctx.project), "milestones", "P1", "review.md"])
             )

      assert [fix] = fixes(ctx.project)

      assert Enum.map(fix.criteria, & &1.command) == ["node gates/check.js contrast"],
             failure_of(ctx.project)

      assert [%{command: "node gates/check.js contrast", needs_app: true}] = fix.criteria
    end

    test "a provider error leaves the milestone inconclusive and counts no failure", ctx do
      needle = script([{:error, :boom}])
      outcome = Phases.close_phase(ctx.project, ctx.phase, close_opts(needle))
      assert outcome == {:ok, :milestone_inconclusive}, failure_of(ctx.project)

      state = Phases.state(ctx.project)["phases"]["P1"]
      assert state["milestone_failures"] in [nil, 0]
      assert state["status"] == "planned"
      assert state["last_milestone_inconclusive"]["gate"] == "review"
      assert fixes(ctx.project) == []
    end

    # FAB-503.8: the port was free at the check and someone took it before the app's `listen`.
    test "an app that loses its port is inconclusive: no {:server, _} corrective", ctx do
      File.write!(Path.join([ctx.project.path, "gates", "serve.js"]), """
      console.error("Error: listen EADDRINUSE: address already in use 127.0.0.1:" + process.env.PORT);
      process.exit(1);
      """)

      needle = script([answer("approved", [])])
      outcome = Phases.close_phase(ctx.project, ctx.phase, close_opts(needle))
      assert outcome == {:ok, :milestone_inconclusive}, failure_of(ctx.project)

      state = Phases.state(ctx.project)["phases"]["P1"]
      assert state["milestone_failures"] in [nil, 0]
      assert state["status"] == "planned"
      assert fixes(ctx.project) == []
      assert Fake.seen(needle) == []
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

    test "without DESIGN.md the request asks for no conformity verdict", ctx do
      needle = script([answer("approved", []), plan_answer("P2")])

      assert {:ok, :planned, _} = Phases.close_phase(ctx.project, ctx.phase, close_opts(needle))

      assert [%{messages: [%{content: message}]}, _planner] = Fake.seen(needle)
      refute message =~ "conformity"

      # the approval itself now says "no DESIGN.md: refine failed" (FAB-407.30); the file is not sent
      refute message =~ "_management/DESIGN.md"
      refute File.read!(review_path(ctx.project)) =~ "Design conformity"
    end

    # FAB-705.5 (R-V7): the approved visual contract reaches the milestone reviewer.
    test "with DESIGN.md the request carries the file and asks for a conformity verdict", ctx do
      design = "# Design\n\n- primary: #0F766E\n- radius: 12px\n- type: Inter / Fraunces\n"
      File.write!(Path.join(ctx.project.path, "_management/DESIGN.md"), design)

      conformity = %{"verdict" => "deviates", "notes" => ["buttons use 4px, not 12px"]}
      needle = script([answer("approved", [], conformity), plan_answer("P2")])

      assert {:ok, :planned, _} = Phases.close_phase(ctx.project, ctx.phase, close_opts(needle))

      assert [%{messages: [%{content: message}]}, _planner] = Fake.seen(needle)
      assert message =~ "primary: #0F766E"
      assert message =~ "radius: 12px"
      assert message =~ "conformity"

      review_md = File.read!(review_path(ctx.project))
      assert review_md =~ "## Design conformity"
      assert review_md =~ "deviates"
      assert review_md =~ "buttons use 4px, not 12px"
    end

    # FAB-705.5 (R-V7): the rendered page is the CODE's verdict, at every page and width.
    test "a blocking finding of the interface gate fails the milestone without the model", ctx do
      interface_gate_on()
      test = self()

      page = fn pages, _root, opts ->
        send(test, {:gate, pages, opts[:widths]})

        case opts[:widths] do
          [375] -> {:ok, [page_finding("overlap", "error", "the button covers the total")], []}
          _other -> {:ok, [], []}
        end
      end

      needle = script([answer("approved", [])])
      opts = Keyword.put(close_opts(needle), :interface_page, page)

      assert {:ok, :milestone_failed} = Phases.close_phase(ctx.project, ctx.phase, opts)
      assert Fake.seen(needle) == []

      widths = for {:gate, [url], [width]} <- gate_calls(), do: {url, width}
      assert Enum.map(widths, &elem(&1, 1)) == [375, 768, 1280]
      assert Enum.all?(widths, fn {url, _} -> url =~ ~r{\Ahttp://127\.0\.0\.1:\d+/\z} end)

      failure = Phases.state(ctx.project)["phases"]["P1"]["last_milestone_failure"]
      assert failure["gate"] == "review:interface"
      assert failure["output_tail"] =~ "overlap"
      assert failure["output_tail"] =~ "`/`"
      assert failure["output_tail"] =~ "375 px"

      assert [fix] = fixes(ctx.project)
      assert [%{text: text}] = fix.criteria
      assert text =~ "overlap"
      review_md = File.read!(review_path(ctx.project))
      assert review_md =~ "interface gate"
      # FAB-404.10 (R-U10): the section counts the blocking finding listed under Findings.
      assert review_md =~ "1 blocking finding(s), listed under Findings"
      refute review_md =~ "no finding"
    end

    # FAB-404.14 (R-Z63): the page gate hands the DESIGN.md families to the page check.
    test "the page gate passes the DESIGN.md fonts to the rendered page", ctx do
      interface_gate_on()
      test = self()
      design = Path.join(ctx.project.path, "_management/DESIGN.md")
      File.mkdir_p!(Path.dirname(design))

      File.write!(
        design,
        "---
name: X
typography:
  body:
    fontFamily: \"'Alegreya Sans', serif\"
---
# X
"
      )

      page = fn _pages, _root, opts ->
        send(test, {:fonts, opts[:fonts]})
        {:ok, [], []}
      end

      Review.page_gate(ctx.project, "http://127.0.0.1:1", %{"widths" => [375]}, page: page)
      assert_received {:fonts, ["Alegreya Sans"]}
    end

    # FAB-705.5 (R-Z32): a milestone that fails its mechanical pass also reports what the page
    # gate (no model) finds, so the one failure that decides it is not hidden behind the other.
    test "a red gate and a blocking page: both correctives, ONE failure counted", ctx do
      interface_gate_on()
      File.write!(Path.join([ctx.project.path, "gates", "contrast.fail"]), "contrast 3.1:1")
      needle = script([answer("approved", [])])
      opts = Keyword.put(close_opts(needle), :interface_page, &overlap_at_375/3)

      assert {:ok, :milestone_failed} = Phases.close_phase(ctx.project, ctx.phase, opts)

      assert Fake.seen(needle) == []
      assert fix_titles(ctx.project) == ["P1 fix: gate contrast", "P1 fix: interface gate"]
      assert length(captured()) == 3
      assert Phases.state(ctx.project)["phases"]["P1"]["milestone_failures"] == 1
    end

    test "a red gate and a clean page: only the gate's corrective, no review call", ctx do
      interface_gate_on()
      File.write!(Path.join([ctx.project.path, "gates", "contrast.fail"]), "contrast 3.1:1")
      needle = script([answer("approved", [])])
      clean = fn _pages, _root, _opts -> {:ok, [], []} end
      opts = Keyword.put(close_opts(needle), :interface_page, clean)

      assert {:ok, :milestone_failed} = Phases.close_phase(ctx.project, ctx.phase, opts)
      assert Fake.seen(needle) == []
      assert [fix] = fixes(ctx.project)
      assert [%{command: "node gates/check.js contrast"}] = fix.criteria
    end

    test "a red gate and a page that cannot be measured: still failed, never inconclusive",
         ctx do
      interface_gate_on()
      File.write!(Path.join([ctx.project.path, "gates", "contrast.fail"]), "contrast 3.1:1")
      needle = script([answer("approved", [])])
      page = fn _pages, _root, _opts -> {:unavailable, "no Edge or Chrome browser"} end
      opts = Keyword.put(close_opts(needle), :interface_page, page)

      assert {:ok, :milestone_failed} = Phases.close_phase(ctx.project, ctx.phase, opts)
      assert [_only_the_gate] = fixes(ctx.project)

      # the browser is down altogether: the capture fails, the gate's failure stands
      broken = Keyword.put(opts, :capture, fn _u, _p, _o -> {:error, :browser_unavailable} end)
      assert {:ok, :milestone_failed} = Phases.close_phase(ctx.project, ctx.phase, broken)
    end

    test "a failed delivery package and a blocking page: both correctives", ctx do
      interface_gate_on()
      dir = Conception.directory(ctx.project)
      path = Path.join(dir, "roadmap.json")
      roadmap = path |> File.read!() |> Jason.decode!()
      File.write!(path, Jason.encode!(%{roadmap | "phases" => [hd(roadmap["phases"])]}))

      needle = script([answer("approved", [])])

      opts =
        close_opts(needle)
        |> Keyword.put(:interface_page, &overlap_at_375/3)
        |> Keyword.put(:delivery, fn _root ->
          {:failed, [%{item: :deploy, detail: "DEPLOY.md is missing"}]}
        end)

      assert {:ok, :milestone_failed} = Phases.close_phase(ctx.project, ctx.phase, opts)
      assert Fake.seen(needle) == []
      assert fix_titles(ctx.project) == ["P1 fix: delivery package", "P1 fix: interface gate"]
    end

    # FAB-705.6 (R-Z8): the corrective the interface gate gave birth to owns the rendered page's
    # findings, so its verifier runs the milestone's same check with the app up, in code.
    test "the interface corrective fails mechanically while the page still has the finding",
         ctx do
      interface_gate_on()
      fix = interface_corrective!(ctx, &overlap_at_375/3)
      ups = starts(ctx.project.path)

      results = MechanicalPass.mechanical_pass(fix, :verifier, corrective_opts(&overlap_at_375/3))

      now = starts(ctx.project.path)

      assert now == ups + 1,
             "the app went up more than once: starts #{now}, ups #{ups}, " <>
               "the pass returned #{inspect(results, pretty: true, limit: :infinity)}"

      assert [%{state: :failed, class: :delivery, implicit: true, output: output}] =
               page_results(results)

      assert output =~ "overlap"
      assert output =~ "`/`"
      assert output =~ "375 px"
      assert output =~ "the button covers the total"
      refute output =~ "768 px"
    end

    test "the same corrective with the page fixed passes the implicit criterion", ctx do
      interface_gate_on()
      fix = interface_corrective!(ctx, &overlap_at_375/3)
      clean = fn _pages, _root, _opts -> {:ok, [], []} end

      results = MechanicalPass.mechanical_pass(fix, :verifier, corrective_opts(clean))

      assert [%{state: :passed, implicit: true}] = page_results(results)
      assert Enum.all?(listed(results), &(&1.state != :failed))
    end

    test "an ignored rule with a reason and the overflow (already a gate) do not fail it", ctx do
      interface_gate_on()

      File.write!(
        Path.join(ctx.project.path, "_management/interface-gate.json"),
        Jason.encode!(%{"ignore" => [%{"rule" => "overlap", "reason" => "a sticky bar"}]})
      )

      page = fn _pages, _root, _opts ->
        {:ok,
         [
           page_finding("overlap", "error", "the bar covers the footer"),
           page_finding("overflow-x", "error", "the page scrolls sideways")
         ], []}
      end

      needle = script([answer("approved", []), plan_answer("P2")])
      opts = Keyword.put(close_opts(needle), :interface_page, page)

      assert {:ok, :planned, _} = Phases.close_phase(ctx.project, ctx.phase, opts)
      assert [%{role: "reviewer"}, _planner] = Fake.seen(needle)
      assert Phases.state(ctx.project)["phases"]["P1"]["status"] == "done"
    end

    test "an unavailable rendered page is a note and does not fail the milestone", ctx do
      interface_gate_on()
      page = fn _pages, _root, _opts -> {:unavailable, "no Edge or Chrome browser"} end

      needle = script([answer("approved", []), plan_answer("P2")])
      opts = Keyword.put(close_opts(needle), :interface_page, page)

      assert {:ok, :planned, _} = Phases.close_phase(ctx.project, ctx.phase, opts)
      assert Phases.state(ctx.project)["phases"]["P1"]["status"] == "done"
      assert File.read!(review_path(ctx.project)) =~ "no Edge or Chrome browser"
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

    test "the corrective carries only the findings that block (FAB-404.10)", ctx do
      blocking = Map.put(finding("/", 375, "the title overflows"), "blocks", true)
      note = Map.put(finding("/", 768, "the rail could be softer"), "blocks", false)

      needle = script([answer("approved", [blocking, note])])

      assert {:ok, :milestone_failed} =
               Phases.close_phase(ctx.project, ctx.phase, close_opts(needle))

      assert [fix] = fixes(ctx.project)
      assert [%{text: text}] = fix.criteria
      assert text =~ "the title overflows"
      refute inspect(fix) =~ "the rail could be softer"

      review_md = File.read!(review_path(ctx.project))
      assert review_md =~ "## Notes"
      assert review_md =~ "the rail could be softer"
    end
  end

  describe "the verdict of the review comes from its blocking findings (FAB-404.10)" do
    setup do
      root = Path.join(System.tmp_dir!(), "verdict-#{System.unique_integer([:positive])}")
      File.mkdir_p!(root)
      on_exit(fn -> File.rm_rf(root) end)
      git!(root, ["init"])

      project =
        %Project{}
        |> Project.changeset(%{name: "verdict-#{System.unique_integer([:positive])}", path: root})
        |> Repo.insert!()

      %{project: project}
    end

    # The two answers of the R-X6 run: the same three findings, one `rejected`, one `approved`.
    test "the same findings give the same verdict whatever the model said", ctx do
      findings = [
        flag(finding("/resumo", 375, "no title of its own", "rubric 1: hierarchy"), true),
        flag(finding("/", 375, "the rail is papel2 on papel2", "tile 1: bar"), true),
        flag(finding("/", 375, "fonts are not the tile's", "rubric 4: typography"), false)
      ]

      for verdict <- ["rejected", "approved"] do
        needle = script([answer(verdict, findings)])
        assert {:rejected, blocking} = run(ctx.project, needle)
        assert length(blocking) == 2
        assert File.read!(review(ctx.project)) =~ "Model verdict: #{verdict}"
      end
    end

    test "rejected with no blocking finding passes, the findings are notes", ctx do
      needle = script([answer("rejected", [flag(finding("/", 375, "softer rail"), false)])])
      assert run(ctx.project, needle) == :approved

      [_head, notes] = ctx.project |> review() |> File.read!() |> String.split("## Notes")
      assert notes =~ "softer rail"
    end

    test "approved with an anchored blocking finding is rejected", ctx do
      needle = script([answer("approved", [flag(finding("/", 375, "unreadable"), true)])])
      assert {:rejected, [%{what: "unreadable"}]} = run(ctx.project, needle)
    end

    test "no `blocks` anywhere: the verdict decides, as before", ctx do
      assert {:rejected, [_]} =
               run(ctx.project, script([answer("rejected", [finding("/", 1, "a")])]))

      assert run(ctx.project, script([answer("approved", [finding("/", 1, "a")])])) == :approved
    end

    test "the second review reads the first; the first has no such section", ctx do
      first = script([answer("approved", [flag(finding("/", 375, "softer rail"), false)])])
      assert run(ctx.project, first) == :approved
      assert [%{messages: [%{content: message}]}] = Fake.seen(first)
      refute message =~ "<previous-review>"

      second = script([answer("approved", [])])
      assert run(ctx.project, second) == :approved
      assert [%{messages: [%{content: message}]}] = Fake.seen(second)
      assert message =~ "<previous-review>"
      assert message =~ "softer rail"
      assert message =~ "(note)"
    end

    test "a finding that blocks where the first review did not block is demoted", ctx do
      same = finding("/", 375, "softer rail", "rubric 3: palette")
      assert run(ctx.project, script([answer("approved", [flag(same, false)])])) == :approved

      assert run(ctx.project, script([answer("rejected", [flag(same, true)])])) == :approved

      text = File.read!(review(ctx.project))
      assert text =~ "the previous review did not block it"
      assert text =~ "(note)"
    end
  end

  describe "the scores of the rubric lines decide, the code rejects (FAB-705.13)" do
    setup do
      root = Path.join(System.tmp_dir!(), "scores-#{System.unique_integer([:positive])}")
      File.mkdir_p!(root)
      on_exit(fn -> File.rm_rf(root) end)
      git!(root, ["init"])

      project =
        %Project{}
        |> Project.changeset(%{name: "scores-#{System.unique_integer([:positive])}", path: root})
        |> Repo.insert!()

      %{project: project}
    end

    defp scored(project, answer) do
      shot = %{page: "/", width: 375, path: Path.join(project.path, "shot.png")}
      Review.run(project, entry("P1", []), [shot], needle: script([answer]))
    end

    defp with_scores(overrides),
      do: Map.merge(@scores, Map.new(overrides, fn {k, v} -> {"#{k}", v} end))

    test "all 4 and nothing blocking: approved, review.md has ## Scores", ctx do
      assert scored(ctx.project, answer("approved", [])) == :approved
      text = File.read!(review(ctx.project))
      assert text =~ "## Scores"
      assert text =~ "- rubric 10 finish: 4"
      assert text =~ "Result: passed"
    end

    test "a line under 3 blocks its anchored finding even with blocks false", ctx do
      f = flag(finding("/", 375, "tile font", "rubric 4: typography of the tile"), false)
      answer = answer("approved", [f], nil, with_scores(%{4 => 2}))

      assert {:rejected, [%{anchor: "rubric 4: typography of the tile"}]} =
               scored(ctx.project, answer)

      assert File.read!(review(ctx.project)) =~ "Result: failed by scores"
    end

    test "a line under 3 with no anchored finding gets a synthetic one", ctx do
      answer = answer("approved", [], nil, with_scores(%{10 => 2}))

      assert {:rejected, [%{kind: "visual", anchor: "rubric 10: finish", what: what}]} =
               scored(ctx.project, answer)

      assert what == "rubric 10 (finish) scored 2, below the minimum 3"
    end

    # FAB-705.16: line 11 is the craft judge's, which sees only screens and real references.
    test "the craft judge scores line 11: a tidy flat screen is rejected, its sentences become findings",
         ctx do
      with_craft()

      craft =
        craft_answer(2, ["the reference draws the balance as a big numeral; here it is a row"])

      needle = script([answer("approved", [], nil, @scores), craft])
      shot = shot(ctx)

      assert {:rejected, [%{anchor: "rubric 11: craft", what: what}]} =
               Review.run(ctx.project, entry("P1", []), [shot], needle: needle)

      assert what =~ "big numeral"
      text = File.read!(review(ctx.project))
      assert text =~ "- rubric 11 craft: 2"
      assert text =~ "## Craft judge"

      [reviewer, judge] = Fake.seen(needle)
      refute reviewer.prefix |> hd() |> Map.fetch!(:text) =~ "rubric 11"
      [%{content: asked}] = judge.messages
      # Copies beside the CLI: a read outside its root is refused, and the path tells no name.
      assert asked =~ "- screen-1.png"
      refute asked =~ ctx.project.path
      assert asked =~ "Surface: web"
      refute asked =~ "DESIGN" or asked =~ "sketch" or asked =~ "tile"

      assert length(
               String.split(asked, "\n- ")
               |> Enum.filter(&(&1 =~ "image:" or &1 =~ "no image"))
             ) == 3

      assert Enum.sort(
               Repo.all(
                 from(r in PlanningRun, where: r.project_id == ^ctx.project.id, select: r.reason)
               )
             ) == [
               "milestone review (craft judge), phase P1",
               "milestone review, phase P1"
             ]
    end

    defp shot(ctx) do
      path = Path.join(ctx.project.path, "shot.png")
      File.write!(path, "x")
      %{page: "/", width: 375, path: path}
    end

    test "a craft score of 4 passes and an answer without line 11 is fine", ctx do
      with_craft()

      needle =
        script([answer("approved", [], nil, Map.delete(@scores, "11")), craft_answer(4, [])])

      shot = shot(ctx)
      assert Review.run(ctx.project, entry("P1", []), [shot], needle: needle) == :approved
      assert File.read!(review(ctx.project)) =~ "- rubric 11 craft: 4"
    end

    test "a failed craft judge leaves line 11 out, never a false rejection", ctx do
      with_craft()

      needle =
        script([answer("approved", []), Fake.response(blocks: [%{type: :text, text: "no json"}])])

      shot = shot(ctx)
      assert Review.run(ctx.project, entry("P1", []), [shot], needle: needle) == :approved
      text = File.read!(review(ctx.project))
      assert text =~ "line 11 is out of the account"
      refute text =~ "rubric 11 craft"
    end

    test "the sketches of the phase's screens are in the reference, by path", ctx do
      dir = Path.join(Conception.directory(ctx.project), "screens")
      File.mkdir_p!(dir)
      screens = for {id, p} <- [{"month", "P1"}, {"later", "P2"}], do: %{"id" => id, "phase" => p}
      File.write!(Path.join(dir, "screens.json"), Jason.encode!(%{"screens" => screens}))
      for id <- ~w(month later), do: File.write!(Path.join(dir, id <> ".html"), "<html></html>")
      File.write!(Path.join(dir, "month.png"), "png")

      needle = script([answer("approved", [])])
      shot = %{page: "/", width: 375, path: Path.join(ctx.project.path, "shot.png")}
      assert Review.run(ctx.project, entry("P1", []), [shot], needle: needle) == :approved

      [%{messages: [%{content: asked}]}] = Fake.seen(needle)
      [_, sketches] = Regex.run(~r/<sketches>(.*)<\/sketches>/s, asked)
      assert sketches =~ "screens/month.html" and sketches =~ "screens/month.png"
      refute sketches =~ "later"
      assert asked =~ "every sketch's PNG"
      refute asked =~ ~s("11": n)
    end

    test "all 3 or more but the mean under 3.5 blocks the lowest lines", ctx do
      scores = with_scores(%{1 => 3, 2 => 3, 3 => 3, 5 => 3, 6 => 3})
      assert {:rejected, found} = scored(ctx.project, answer("approved", [], nil, scores))
      assert Enum.all?(found, &(&1.what =~ ~r/the mean 3\.\d+ is below 3\.5/))
      refute Enum.any?(found, &(&1.what =~ "below the minimum 3"))

      assert Enum.sort(Enum.map(found, & &1.anchor)) ==
               Enum.sort(
                 for {n, name} <- [
                       {1, "hierarchy"},
                       {2, "spacing rhythm"},
                       {3, "palette fidelity"},
                       {5, "components of the tile"},
                       {6, "states"}
                     ],
                     do: "rubric #{n}: #{name}"
               )
    end

    test "no scores: inconclusive, never approved", ctx do
      assert {:inconclusive, :no_scores} = scored(ctx.project, answer("approved", [], nil, nil))

      assert {:inconclusive, :no_scores} =
               scored(ctx.project, answer("approved", [], nil, with_scores(%{4 => 9})))
    end

    test "a note of the previous review does not demote a finding of a line under 3", ctx do
      note = flag(finding("/", 375, "tile font", "rubric 4: typography of the tile"), false)
      assert scored(ctx.project, answer("approved", [note])) == :approved

      again = flag(note, true)

      assert {:rejected, [_]} =
               scored(ctx.project, answer("approved", [again], nil, with_scores(%{4 => 2})))
    end
  end

  describe "the second judge only rejects (FAB-705.14)" do
    setup do
      previous = Application.get_env(:factory, :milestone_review)
      on_exit(fn -> Application.put_env(:factory, :milestone_review, previous) end)
      second_model("sonnet-5")

      root = Path.join(System.tmp_dir!(), "second-#{System.unique_integer([:positive])}")
      File.mkdir_p!(root)
      on_exit(fn -> File.rm_rf(root) end)
      git!(root, ["init"])

      project =
        %Project{}
        |> Project.changeset(%{name: "second-#{System.unique_integer([:positive])}", path: root})
        |> Repo.insert!()

      %{project: project}
    end

    defp second_model(model),
      do:
        Application.put_env(:factory, :milestone_review, %{
          model: "opus-5",
          enabled: true,
          second_model: model
        })

    defp two_judges(project, answers) do
      {:ok, needle} = Fake.start(script: answers)
      shot = %{page: "/", width: 375, path: Path.join(project.path, "shot.png")}
      {Review.run(project, entry("P1", []), [shot], needle: needle), needle}
    end

    test "a: the first approves, the second scores 4 as 2: rejected, lowest score stands", ctx do
      second = answer("approved", [], nil, Map.put(@scores, "4", 2))
      {result, needle} = two_judges(ctx.project, [answer("approved", []), second])

      assert {:rejected, [%{anchor: "rubric 4: typography of the tile"}]} = result
      assert [%{model: "opus-5"}, %{model: "sonnet-5"}] = Fake.seen(needle)

      text = File.read!(review(ctx.project))
      assert text =~ "- rubric 4 typography of the tile: 2 (first 4, second 2)"
      assert text =~ "Second judge: sonnet-5"
    end

    test "a: the finding of the second judge is the one that rejects", ctx do
      f = flag(finding("/", 375, "tile font", "rubric 4: typography of the tile"), true)
      second = answer("approved", [f], nil, Map.put(@scores, "4", 2))
      {result, _needle} = two_judges(ctx.project, [answer("approved", []), second])

      assert {:rejected, [%{what: "tile font"}]} = result
    end

    test "b: the first rejects, the second is never called", ctx do
      f = flag(finding("/", 375, "overlap"), true)
      {result, needle} = two_judges(ctx.project, [answer("rejected", [f])])

      assert {:rejected, [_]} = result
      assert [_one] = Fake.seen(needle)
    end

    test "c: second_model nil, one call and the first verdict", ctx do
      second_model(nil)
      {result, needle} = two_judges(ctx.project, [answer("approved", [])])

      assert result == :approved
      assert [_one] = Fake.seen(needle)
      refute File.read!(review(ctx.project)) =~ "Second judge"
    end

    test "d: both approve, two PlanningRuns with their reasons", ctx do
      {result, _needle} =
        two_judges(ctx.project, [answer("approved", []), answer("approved", [])])

      assert result == :approved

      reasons =
        Repo.all(from(r in PlanningRun, where: r.project_id == ^ctx.project.id, select: r.reason))

      assert Enum.sort(reasons) == [
               "milestone review (second judge), phase P1",
               "milestone review, phase P1"
             ]
    end

    test "e: the second answers without json: inconclusive, never approved", ctx do
      prose = Fake.response(blocks: [%{type: :text, text: "Looks fine to me."}])
      {result, _needle} = two_judges(ctx.project, [answer("approved", []), prose])

      assert {:inconclusive, {:second_judge, _reason}} = result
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

  # What the milestone recorded, for the message of an assertion that a failure broke: the
  # failure, and the inconclusive verdict (a port taken under the app reads as one, FAB-503.8).
  defp failure_of(project) do
    p1 = Phases.state(project)["phases"]["P1"]

    "last_milestone_failure: " <>
      inspect(p1["last_milestone_failure"], pretty: true) <>
      "\nlast_milestone_inconclusive: " <>
      inspect(p1["last_milestone_inconclusive"], pretty: true)
  end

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

  defp fix_titles(project), do: project |> fixes() |> Enum.map(& &1.title) |> Enum.sort()

  defp overlap_at_375(_pages, _root, opts) do
    case opts[:widths] do
      [375] -> {:ok, [page_finding("overlap", "error", "the button covers the total")], []}
      _other -> {:ok, [], []}
    end
  end

  # The milestone fails on `page` and gives birth to the interface corrective, loaded as the
  # worker loads a task.
  defp interface_corrective!(ctx, page) do
    needle = script([answer("approved", [])])
    opts = Keyword.put(close_opts(needle), :interface_page, page)

    assert {:ok, :milestone_failed} = Phases.close_phase(ctx.project, ctx.phase, opts)
    assert [fix] = fixes(ctx.project)
    Repo.preload(fix, :project)
  end

  defp corrective_opts(page), do: [interface_page: page, probe_ms: 50, stop_wait_ms: 500]

  defp listed({:retried, _note, results, _opts}), do: results
  defp listed(results) when is_list(results), do: results

  defp page_results(results),
    do: results |> listed() |> Enum.filter(&(&1.command == "interface gate: rendered page"))

  defp starts(root) do
    case File.read(Path.join([root, "gates", "starts.txt"])) do
      {:ok, text} -> text |> String.split("\n", trim: true) |> length()
      {:error, _} -> 0
    end
  end

  # The gate is off in the test environment (its detector downloads a package); the milestone
  # only uses the rendered-page half, which the tests replace with `:interface_page`.
  defp interface_gate_on do
    previous = Application.get_env(:factory, :interface_gate)
    on_exit(fn -> Application.put_env(:factory, :interface_gate, previous) end)
    Application.put_env(:factory, :interface_gate, Keyword.put(previous, :enabled, true))
  end

  defp page_finding(rule, severity, detail),
    do: %{rule: rule, severity: severity, file: "page", line: 0, detail: detail}

  defp gate_calls(acc \\ []) do
    receive do
      {:gate, _pages, _widths} = call -> gate_calls([call | acc])
    after
      0 -> Enum.reverse(acc)
    end
  end

  defp captured(acc \\ []) do
    receive do
      {:captured, shot} -> captured([shot | acc])
    after
      0 -> Enum.reverse(acc)
    end
  end

  defp review_path(project),
    do: Path.join([Conception.directory(project), "milestones", "P1", "review.md"])

  defp finding(page, width, what, anchor \\ "rubric 7: coherence between widths") do
    %{
      "kind" => "visual",
      "page" => page,
      "width" => width,
      "what" => what,
      "anchor" => anchor,
      "fix" => "fix #{what}"
    }
  end

  defp with_craft do
    previous = Application.get_env(:factory, :craft_judge)
    Application.put_env(:factory, :craft_judge, %{model: "opus-5", enabled: true})
    on_exit(fn -> Application.put_env(:factory, :craft_judge, previous) end)
  end

  defp craft_answer(score, better) do
    body =
      Jason.encode!(%{
        "score" => score,
        "better_in_references" => better,
        "strengths" => ["type"]
      })

    Fake.response(blocks: [%{type: :text, text: "```json\n#{body}\n```"}])
  end

  defp flag(finding, blocks), do: Map.put(finding, "blocks", blocks)

  defp run(project, needle), do: Review.run(project, entry("P1", []), [], needle: needle)

  defp review(project), do: Path.join(Review.directory(project, "P1"), "review.md")

  defp answer(verdict, findings, conformity \\ nil, scores \\ @scores) do
    body =
      %{"verdict" => verdict, "findings" => findings, "scores" => scores}
      |> then(&if conformity, do: Map.put(&1, "design_conformity", conformity), else: &1)
      |> then(&if scores, do: &1, else: Map.delete(&1, "scores"))
      |> Jason.encode!()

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
    # Through `Command`, which waits for the end of the stream: `System.cmd/3` now and then hands
    # back git's output empty on Windows (FAB-503.5).
    {:ok, %{code: 0, stdout: out}} =
      Command.run(root, "git", ["-c", "user.name=t", "-c", "user.email=t@t" | args])

    out
  end

  defp free_port do
    {:ok, socket} = :gen_tcp.listen(0, ip: {127, 0, 0, 1})
    {:ok, port} = :inet.port(socket)
    :gen_tcp.close(socket)
    port
  end

  # A gate that fails when `gates/<name>.fail` exists, and a server that only opens the port and
  # ignores a connection cut in its face, as a real HTTP server does (R-Z3c).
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
    fs.appendFileSync(path.join(__dirname, "starts.txt"), "up\\n");
    require("net")
      .createServer((socket) => socket.on("error", () => {}).end())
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
