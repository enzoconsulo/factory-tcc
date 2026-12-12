defmodule Factory.ConceptionTest do
  @moduledoc """
  FAB-407.4: the conception flow, with the fake provider (no spend). Each step leaves a file and
  a row; a bad roadmap is refused unwritten; the project stays blocked until approved; a rerun
  resumes after the last concluded step.
  """

  use Factory.DataCase, async: true

  alias Factory.Autopilot.Server
  alias Factory.Conception
  alias Factory.Conception.Capture
  alias Factory.Conception.Roadmap
  alias Factory.Conception.Surface
  alias Factory.DesignLibrary
  alias Factory.Photos
  alias Factory.Planner
  alias Factory.Projects.Project
  alias Factory.Provider.ClaudeCLI
  alias Factory.Provider.Fake
  alias Factory.Tools.Command
  alias Mix.Tasks.Factory.Plan

  setup do
    root = Path.join(System.tmp_dir!(), "conception-#{System.unique_integer([:positive])}")
    on_exit(fn -> File.rm_rf(root) end)
    %{root: root, name: "conceived-#{System.unique_integer([:positive])}"}
  end

  # --- builders ---------------------------------------------------------------------------

  defp phase(id, opts \\ []) do
    %{
      "id" => id,
      "title" => "phase #{id}",
      "objective" => "what is true after #{id}",
      "deliverables" => ["thing #{id}"],
      "milestone" =>
        Keyword.get(opts, :milestone, %{
          "criterion" => "#{id} works",
          "command" => "mix test test/#{String.downcase(id)}_test.exs"
        }),
      "planned_tasks" => Keyword.get(opts, :tasks, Enum.map(1..8, &"task #{id}.#{&1}")),
      "depends_on" => Keyword.get(opts, :depends_on, [])
    }
  end

  # FAB-407.23: a new roadmap declares its surface; the builders' default is a web product.
  defp roadmap(phases \\ nil, surface \\ "web"),
    do: %{
      "surface" => surface,
      "phases" => phases || [phase("P1"), phase("P2", depends_on: ["P1"])]
    }

  defp text(body), do: Fake.response(blocks: [%{type: :text, text: body}])

  defp research_json(front) do
    text("""
    ```json
    #{Jason.encode!(%{"front" => front, "summary" => "s", "findings" => ["f1"], "sources" => ["https://x.dev"], "gaps" => []})}
    ```
    """)
  end

  defp concept_answer(map) do
    text("## Audience\nsomeone\n\n## MVP\nsmall\n\n```json\n#{Jason.encode!(map)}\n```\n")
  end

  defp critic_answer(map) do
    text(
      "## Critique\n- too big\n\n## Revised conception\n## Audience\nrevised someone\n\n" <>
        "```json\n#{Jason.encode!(map)}\n```\n"
    )
  end

  defp raw_critic_answer(body),
    do: text("## Critique\n- x\n\n## Revised conception\nrevised\n\n" <> body)

  defp upstream do
    [
      text("## Objective\nx\n\n## Assumptions\n- Assumption: web"),
      research_json("market"),
      research_json("platform"),
      research_json("visual")
    ]
  end

  # Step G (FAB-407.19, FAB-407.20) runs its six calls together, so the script (consumed in arrival order)
  # cannot answer them: a responder answers each direction request by its tile number, with a
  # valid tile unless `on_tile` says otherwise. Every other request goes to the script.
  defp script(list, on_tile \\ &valid_tile/2) do
    {:ok, needle} =
      Fake.start(
        script: list,
        responder: fn request ->
          if direction?(request), do: on_tile.(tile_of(request), request), else: :script
        end
      )

    needle
  end

  defp direction?(request), do: hd(request.messages).content =~ "Step G - VISUAL DIRECTION"

  defp tile_of(request),
    do:
      Regex.run(~r/style tile (\d+)/, hd(request.messages).content)
      |> List.last()
      |> String.to_integer()

  defp valid_tile(n, _request), do: {:ok, text("```html\n#{tile_html(n)}\n```")}

  # The requests of steps A to F (what the tests before step G counted).
  defp seen(needle), do: needle |> Fake.seen() |> Enum.reject(&direction?/1)

  defp directions(needle), do: needle |> Fake.seen() |> Enum.filter(&direction?/1)

  defp preset?(request), do: hd(request.messages).content =~ "in a chosen design language"

  defp tile_html(n), do: "<html><body><h1>direction #{n}</h1></body></html>"

  defp summary_answer do
    text("## Problem\nhabits slip\n\n## Needs your decision\n- nothing\n")
  end

  defp full_script(map \\ roadmap()),
    do: upstream() ++ [concept_answer(map), critic_answer(map), summary_answer()]

  # The capture is a stub by default: it writes a 1-byte "png" so no browser is needed.
  defp stub_capture(_html, png, _opts), do: File.write(png, "x") |> then(fn :ok -> {:ok, png} end)

  defp conceive(request \\ "a habit tracker", name, root, needle, extra \\ []) do
    opts = Keyword.merge([path: root, needle: needle, capture: &stub_capture/3], extra)
    Conception.run(request, name, opts)
  end

  defp project!(name), do: Repo.get_by!(Project, name: name)

  defp steps(project), do: project |> Conception.list_steps() |> Map.new(&{&1.key, &1})

  # --- criterion 1: each step writes a file and a row --------------------------------------

  describe "the happy path" do
    test "every step leaves a file and a row with status and cost", %{root: root, name: name} do
      needle = script(full_script())

      assert {:ok, %{state: "awaiting_approval", project: project}} =
               conceive(name, root, needle)

      dir = Conception.directory(project)

      for file <- ~w[request.md A-briefing.md B-research.md C-concept.md D-critique.md
                     CONCEPCAO.md roadmap.json] do
        assert File.exists?(Path.join(dir, file)), "missing #{file}"
      end

      rows = steps(project)
      assert Map.keys(rows) == ~w[A B C D E F G]

      for key <- ~w[A B C D E] do
        assert rows[key].status == "done"
        assert rows[key].output_path |> File.exists?()
      end

      assert Decimal.compare(rows["C"].cost_usd, 0) == :gt
      assert Decimal.compare(rows["B"].cost_usd, rows["A"].cost_usd) == :gt
      assert File.read!(Path.join(dir, "CONCEPCAO.md")) =~ "revised someone"
      refute File.read!(Path.join(dir, "CONCEPCAO.md")) =~ "too big"

      text = dir |> Path.join("roadmap.json") |> File.read!()
      assert String.ends_with?(text, "}\n"), "roadmap.json must end in a newline (FAB-404.9)"
      assert {:ok, %{"phases" => [_, _]}} = Jason.decode(text)
    end

    test "step F writes SUMMARY.md, step G the tiles; both rows done", %{root: root, name: name} do
      needle = script(full_script())
      {:ok, %{project: project}} = conceive(name, root, needle)
      dir = Conception.directory(project)

      assert %{status: "done", name: "summary", model: "sonnet-5", error: nil} =
               steps(project)["F"]

      assert %{status: "done", name: "direction", model: "sonnet-5", error: nil} =
               steps(project)["G"]

      assert steps(project)["F"].output_path == Path.join(dir, "SUMMARY.md")

      summary = File.read!(Path.join(dir, "SUMMARY.md"))
      assert summary =~ "habits slip"
      refute summary =~ "<html>"
      assert summary =~ "tile-6.png"

      for n <- 1..6 do
        assert File.read!(Path.join(dir, "style-tiles/tile-#{n}.html")) == tile_html(n) <> "
"
        assert File.exists?(Path.join(dir, "style-tiles/tile-#{n}.png"))
      end

      assert Enum.map(Conception.tiles(project), & &1.number) == [1, 2, 3, 4, 5, 6]
      assert Conception.summary(project) == summary
      assert Enum.all?(directions(needle), &(&1.model == "sonnet-5"))
    end

    test "without a browser the HTML stays, the PNG is absent and the flow does not fail", %{
      root: root,
      name: name
    } do
      {:ok, %{state: "awaiting_approval", project: project}} =
        conceive("x", name, root, script(full_script()),
          capture: fn _html, _png, _opts -> {:error, :browser_unavailable} end
        )

      dir = Conception.directory(project)
      assert %{status: "done", error: error} = steps(project)["G"]
      assert error =~ "png_missing" and error =~ "browser_unavailable"
      assert File.read!(Path.join(dir, "SUMMARY.md")) =~ "PREVIEW NOT CAPTURED"
      assert File.exists?(Path.join(dir, "style-tiles/tile-1.html"))
      assert [nil] = project |> Conception.tiles() |> Enum.map(& &1.png) |> Enum.uniq()
    end

    test "the real capture renders a tile, or reports the browser as unavailable", %{root: root} do
      File.mkdir_p!(root)
      html = Path.join(root, "t.html")
      File.write!(html, tile_html(1))

      case Capture.png(html, Path.join(root, "t.png")) do
        {:ok, png} -> assert File.stat!(png).size > 0
        {:error, :browser_unavailable} -> assert Capture.browser() == nil
      end
    end

    test "the three research fronts run in sequence, one request each", %{root: root, name: name} do
      needle = script(full_script())
      {:ok, _} = conceive(name, root, needle)

      fronts =
        needle
        |> seen()
        |> Enum.map(&hd(&1.messages).content)
        |> Enum.slice(1, 3)
        |> Enum.map(&(Regex.run(~r/front: \*\*(\w+)\*\*/, &1) |> List.last()))

      assert fronts == ~w[market platform visual]
    end
  end

  describe "the research fronts run together (FAB-407.14)" do
    defp front_of(request),
      do: Regex.run(~r/front: \*\*(\w+)\*\*/, hd(request.messages).content) |> List.last()

    # Answers the researcher requests itself; the rest comes from the script.
    defp researching(script, on_front) do
      {:ok, needle} =
        Fake.start(
          script: script,
          responder: fn request ->
            cond do
              request.role == "researcher" -> on_front.(front_of(request))
              direction?(request) -> valid_tile(tile_of(request), request)
              true -> :script
            end
          end
        )

      needle
    end

    defp rendezvous(counters, expected) do
      :counters.add(counters, 1, 1)
      now = :counters.get(counters, 1)
      :counters.put(counters, 2, max(now, :counters.get(counters, 2)))
      wait_for(counters, expected, 40)
    end

    defp wait_for(_counters, _expected, 0), do: :timeout

    defp wait_for(counters, expected, left) do
      if :counters.get(counters, 2) >= expected do
        :ok
      else
        Process.sleep(50)
        wait_for(counters, expected, left - 1)
      end
    end

    test "all three fronts are in flight at the same time", %{root: root, name: name} do
      counters = :counters.new(2, [])

      needle =
        researching([hd(upstream())] ++ Enum.drop(full_script(), 4), fn front ->
          case rendezvous(counters, 3) do
            :ok -> {:ok, research_json(front)}
            :timeout -> {:error, :never_met}
          end
        end)

      assert {:ok, _} = conceive("a habit tracker", name, root, needle, research_concurrency: 3)
      assert :counters.get(counters, 2) == 3
    end

    test "the sections follow @fronts even when the last front finishes first", %{
      root: root,
      name: name
    } do
      delays = %{"market" => 200, "platform" => 100, "visual" => 0}

      needle =
        researching([hd(upstream())] ++ Enum.drop(full_script(), 4), fn front ->
          Process.sleep(delays[front])
          {:ok, research_json(front)}
        end)

      {:ok, %{project: project}} =
        conceive("a habit tracker", name, root, needle, research_concurrency: 3)

      doc = File.read!(Path.join(Conception.directory(project), "B-research.md"))
      fronts = ~r/## Front: (\w+)/ |> Regex.scan(doc) |> Enum.map(&List.last/1)
      assert fronts == ~w[market platform visual]
    end

    test "a failing front fails the step with the first error in order; the others are still paid",
         %{root: root, name: name} do
      needle =
        researching([hd(upstream())], fn
          "platform" ->
            {:ok, text("no json for platform")}

          front ->
            Process.sleep(100)
            {:ok, research_json(front)}
        end)

      assert {:error, {"B", {:invalid_research, "platform"}}} =
               conceive("a habit tracker", name, root, needle, research_concurrency: 3)

      project = project!(name)
      failed = steps(project)["B"]
      assert failed.status == "failed"
      assert failed.output_tokens == 3 * 210
      dir = Conception.directory(project)
      assert File.exists?(Path.join(dir, "B-research-market.md"))
      assert File.exists?(Path.join(dir, "B-research-visual.md"))
    end

    test "a front whose paid call failed keeps its spend in the failed step (FAB-407.4)",
         %{root: root, name: name} do
      usage = %Factory.Provider.Usage{input_tokens: 196_000, output_tokens: 50}

      needle =
        researching([hd(upstream())], fn
          "platform" -> {:error, {:with_usage, :timeout, usage}}
          front -> {:ok, research_json(front)}
        end)

      assert {:error, {"B", {:provider, :timeout}}} =
               conceive("a habit tracker", name, root, needle, research_concurrency: 3)

      failed = steps(project!(name))["B"]
      assert failed.status == "failed"
      assert failed.error == inspect({:provider, :timeout})
      assert failed.input_tokens >= 196_000
      assert Decimal.compare(failed.cost_usd, 0) == :gt
    end

    test "a front that failed without usage does not cut the spend of the ones that finished",
         %{root: root, name: name} do
      needle =
        researching([hd(upstream())], fn
          "platform" -> {:error, :boom}
          front -> {:ok, research_json(front)}
        end)

      assert {:error, {"B", {:provider, :boom}}} =
               conceive("a habit tracker", name, root, needle, research_concurrency: 3)

      failed = steps(project!(name))["B"]
      assert failed.output_tokens == 2 * 210
      assert Decimal.compare(failed.cost_usd, 0) == :gt
    end

    test "research_concurrency: 1 researches one front at a time", %{root: root, name: name} do
      counters = :counters.new(2, [])

      needle =
        researching([hd(upstream())] ++ Enum.drop(full_script(), 4), fn front ->
          :counters.add(counters, 1, 1)
          :counters.put(counters, 2, max(:counters.get(counters, 1), :counters.get(counters, 2)))
          Process.sleep(50)
          :counters.sub(counters, 1, 1)
          {:ok, research_json(front)}
        end)

      assert {:ok, _} = conceive("a habit tracker", name, root, needle, research_concurrency: 1)
      assert :counters.get(counters, 2) == 1
    end
  end

  # --- criterion 5: config -----------------------------------------------------------------

  describe "model per step" do
    test "the configuration resolves Opus for C and D, Sonnet for A and B" do
      assert Conception.step_config(:concept).model == "opus-5"
      assert Conception.step_config(:critic).model == "opus-5"
      assert Conception.step_config(:briefing).model == "sonnet-5"
      assert Conception.step_config(:research).model == "sonnet-5"
      assert Conception.step_config(:concept).effort
    end

    test "the requests actually carry those models, and C and D share one prefix", %{
      root: root,
      name: name
    } do
      needle = script(full_script())
      {:ok, project} = conceive(name, root, needle) |> then(fn {:ok, r} -> {:ok, r.project} end)

      requests = seen(needle)

      assert Enum.map(requests, & &1.model) ==
               ~w[sonnet-5 sonnet-5 sonnet-5 sonnet-5 opus-5 opus-5 sonnet-5]

      [c, d, _f] = Enum.take(requests, -3)
      assert c.prefix == d.prefix
      assert c.role == d.role
      assert c.messages != d.messages
      assert Enum.any?(c.prefix, & &1.cache_breakpoint)

      assert Enum.map(Conception.list_steps(project), & &1.model) ==
               ["sonnet-5", "sonnet-5", "opus-5", "opus-5", "code", "sonnet-5", "sonnet-5"]
    end
  end

  describe "catalog entries (FAB-407.4)" do
    test "C and D carry market-feasibility and user-personas in one shared prefix; A, B, F do not",
         %{root: root, name: name} do
      needle = script(full_script())
      {:ok, _} = conceive(name, root, needle)

      [a, _b1, _b2, _b3, c, d, f] = seen(needle)
      text = fn request -> Enum.map_join(request.prefix, "\n", & &1.text) end

      for id <- ["market-feasibility", "user-personas"] do
        body = Factory.Catalog.get(id).body
        assert text.(c) =~ body
        assert text.(d) =~ body
        refute text.(a) =~ body
        refute text.(f) =~ body
      end

      assert c.prefix == d.prefix
    end
  end

  describe "web access" do
    test "only the research requests carry the web tools, translated by the CLI adapter", %{
      root: root,
      name: name
    } do
      needle = script(full_script())
      {:ok, _} = conceive(name, root, needle)

      {research, others} = needle |> seen() |> Enum.split_with(&(&1.role == "researcher"))

      assert length(research) == 3

      for request <- others do
        refute "WebSearch" in ClaudeCLI.cli_tools_for_vocabulary(request.vocabulary)
      end

      for request <- research do
        tools = ClaudeCLI.cli_tools_for_vocabulary(request.vocabulary)
        assert "WebSearch" in tools and "WebFetch" in tools
        refute "Bash" in tools or "Write" in tools
      end
    end
  end

  # --- criterion 2: invalid roadmap is refused unwritten -----------------------------------

  describe "roadmap validation (step E)" do
    @bad %{
      "no milestone command" => {:milestone_not_executable, "P1", :no_command},
      "chained milestone command" => {:milestone_not_executable, "P1", :chaining_forbidden},
      "unlisted binary" => {:milestone_not_executable, "P1", :binary_not_allowed},
      "7 planned tasks" => {:planned_tasks_out_of_range, "P1", 7},
      "13 planned tasks" => {:planned_tasks_out_of_range, "P1", 13},
      "circular dependency" => :phase_dependency_cycle,
      "unknown dependency" => :unknown_dependency
    }

    defp bad_roadmap("no milestone command"),
      do: roadmap([phase("P1", milestone: %{"criterion" => "it works"})])

    defp bad_roadmap("chained milestone command"),
      do:
        roadmap([phase("P1", milestone: %{"criterion" => "c", "command" => "mix test && rm x"})])

    defp bad_roadmap("unlisted binary"),
      do: roadmap([phase("P1", milestone: %{"criterion" => "c", "command" => "curl http://x"})])

    defp bad_roadmap("7 planned tasks"),
      do: roadmap([phase("P1", tasks: Enum.map(1..7, &"t#{&1}"))])

    defp bad_roadmap("13 planned tasks"),
      do: roadmap([phase("P1", tasks: Enum.map(1..13, &"t#{&1}"))])

    defp bad_roadmap("circular dependency"),
      do: roadmap([phase("P1", depends_on: ["P2"]), phase("P2", depends_on: ["P1"])])

    defp bad_roadmap("unknown dependency"), do: roadmap([phase("P1", depends_on: ["P9"])])

    for {label, expected} <- @bad do
      test "refuses #{label} without writing roadmap.json", %{root: root, name: name} do
        label = unquote(label)

        # The refusal is repaired once in the same run (R-F10): the critic errs twice.
        bad = critic_answer(bad_roadmap(label))
        needle = script(upstream() ++ [concept_answer(roadmap()), bad, bad])

        assert {:error, {"E", reason}} = conceive(name, root, needle)
        assert reason == unquote(Macro.escape(expected))

        project = project!(name)
        dir = Conception.directory(project)
        refute File.exists?(Path.join(dir, "roadmap.json"))
        refute File.exists?(Path.join(dir, "CONCEPCAO.md"))
        assert project.conception_state == "in_progress"
        assert steps(project)["E"].status == "failed"
        assert steps(project)["D"].status == "failed"
      end
    end

    test "refuses malformed JSON without writing roadmap.json", %{root: root, name: name} do
      malformed = raw_critic_answer("```json\n{\"phases\": [\n```\n")
      needle = script(upstream() ++ [concept_answer(roadmap()), malformed, malformed])

      assert {:error, {"E", {:invalid_json, _}}} = conceive(name, root, needle)
      refute File.exists?(Path.join(Conception.directory(project!(name)), "roadmap.json"))
    end

    test "refuses an answer with no JSON block", %{root: root, name: name} do
      none = raw_critic_answer("no block here")
      needle = script(upstream() ++ [concept_answer(roadmap()), none, none])

      assert {:error, {"E", :response_without_json}} = conceive(name, root, needle)
    end

    test "validate/1 accepts 8 and 12 planned tasks (the bounds)" do
      assert {:ok, _} = Roadmap.validate(roadmap([phase("P1", tasks: Enum.map(1..8, &"t#{&1}"))]))

      assert {:ok, _} =
               Roadmap.validate(roadmap([phase("P1", tasks: Enum.map(1..12, &"t#{&1}"))]))
    end

    test "a roadmap refused twice leaves D failed, and the rerun tells it why", %{
      root: root,
      name: name
    } do
      bad = critic_answer(bad_roadmap("circular dependency"))

      {:error, {"E", _}} =
        conceive(name, root, script(upstream() ++ [concept_answer(roadmap()), bad, bad]))

      assert steps(project!(name))["D"].status == "failed"

      needle = script([critic_answer(roadmap()), summary_answer()])
      assert {:ok, %{state: "awaiting_approval"}} = conceive(name, root, needle)

      assert [only, _summary] = seen(needle)
      assert hd(only.messages).content =~ "REFUSED by the roadmap validator"
      assert hd(only.messages).content =~ "dependency cycle"
    end
  end

  # --- R-F10: a refused roadmap is repaired, not stuck --------------------------------------

  describe "a refused roadmap goes back to the critic (R-F10)" do
    @chained "npm test -- tests/pix && npm run test:e2e -- e2e/checkout.spec.ts"

    defp chained_roadmap do
      roadmap([
        phase("P1"),
        phase("P5",
          depends_on: ["P1"],
          milestone: %{"criterion" => "checkout works", "command" => @chained}
        )
      ])
    end

    defp critic_requests(needle),
      do: Enum.filter(seen(needle), &(hd(&1.messages).content =~ "Step D - CRITIC"))

    test "the critic is asked once more with the refusal and the run reaches approval", %{
      root: root,
      name: name
    } do
      needle =
        script(
          upstream() ++
            [
              concept_answer(roadmap()),
              critic_answer(chained_roadmap()),
              critic_answer(roadmap()),
              summary_answer()
            ]
        )

      assert {:ok, %{state: "awaiting_approval"}} = conceive(name, root, needle)

      assert [first, repair] = critic_requests(needle)
      refute hd(first.messages).content =~ "REFUSED"

      repair = hd(repair.messages).content
      assert repair =~ "REFUSED by the roadmap validator"
      assert repair =~ "P5"
      assert repair =~ "&&"
      assert repair =~ "ONE command"
      assert repair =~ "npm run check:p5"

      steps = steps(project!(name))
      assert steps["D"].status == "done"
      assert steps["E"].status == "done"
      assert steps["E"].error == nil
      # both critic attempts are paid and kept on the row
      assert steps["D"].output_tokens == 420
      assert File.exists?(Path.join(Conception.directory(project!(name)), "roadmap.json"))
    end

    test "refused twice: it stops, D is failed, and a rerun asks the critic again", %{
      root: root,
      name: name
    } do
      bad = critic_answer(chained_roadmap())
      needle = script(upstream() ++ [concept_answer(roadmap()), bad, bad])

      assert {:error, {"E", {:milestone_not_executable, "P5", :chaining_forbidden}}} =
               conceive(name, root, needle)

      assert length(critic_requests(needle)) == 2
      steps = steps(project!(name))
      assert steps["D"].status == "failed"
      assert steps["E"].status == "failed"
      refute steps["E"].error =~ "{:"

      rerun = script([bad, critic_answer(roadmap()), summary_answer()])
      assert {:ok, %{state: "awaiting_approval"}} = conceive(name, root, rerun)

      assert [again, repair] = critic_requests(rerun)
      assert hd(again.messages).content =~ "REFUSED by the roadmap validator"
      assert hd(repair.messages).content =~ "REFUSED by the roadmap validator"
    end

    test "refusal_summary/1 is a sentence for every refusal, never an Elixir term" do
      for reason <- [
            {:milestone_not_executable, "P5", :chaining_forbidden},
            {:milestone_not_executable, "P5", :quoted_argument},
            {:milestone_not_executable, "P5", :inline_script},
            {:milestone_not_executable, "P5", :binary_not_allowed},
            {:milestone_not_executable, "P5", :no_command},
            {:milestone_not_executable, "P5", :git_not_read_only},
            {:milestone_not_executable, "P5", :uv_subcommand_not_allowed},
            {:planned_tasks_out_of_range, "P2", 13},
            {:invalid_phase, "P2", "objective"},
            {:invalid_phase, 1, "object"},
            {:duplicate_phase, "P2"},
            {:invalid_quality, "contrast"},
            :phase_dependency_cycle,
            :unknown_dependency,
            :phases_missing,
            :response_without_json,
            {:invalid_json, :not_an_object},
            {:something_new, %{x: 1}}
          ] do
        summary = Conception.refusal_summary(reason)
        assert is_binary(summary) and summary != ""
        refute summary =~ "{:", inspect(reason)
        refute summary =~ "%{", inspect(reason)
      end

      assert Conception.refusal_summary({:milestone_not_executable, "P5", :chaining_forbidden}) ==
               "the roadmap's milestone for P5 chains commands"
    end

    test "the quality refusal names the values each field accepts (FAB-705.7)" do
      generic = Conception.refusal_fix(:qualquer_coisa)

      fields =
        ~w(quality screens contrast axe performance.metric performance.limit widths pages flows)

      for field <- fields,
          do: refute(Conception.refusal_fix({:invalid_quality, field}) == generic, field)

      screens = Conception.refusal_fix({:invalid_quality, "screens"})
      assert screens =~ ~s("url") and screens =~ ~s("stage") and screens =~ "pages"

      values = Roadmap.quality_values()
      contrast = Conception.refusal_fix({:invalid_quality, "contrast"})
      metric = Conception.refusal_fix({:invalid_quality, "performance.metric"})
      for v <- values.contrast, do: assert(contrast =~ v)
      for v <- values.metrics, do: assert(metric =~ v)

      assert Conception.refusal_fix({:invalid_quality, "campo-novo"}) == generic
    end

    test "the critic doctrine says screens is url or stage, and routes go in pages (FAB-705.7)" do
      critic = File.read!(Application.app_dir(:factory, "priv/doctrine/conception/critic.md"))
      assert critic =~ ~r/"screens"[^)]*"url"[^)]*"stage"[^)]*"pages"/s
    end

    test "the critic doctrine spells out the roadmap rules instead of pointing at step C" do
      critic = File.read!(Application.app_dir(:factory, "priv/doctrine/conception/critic.md"))

      assert critic =~ "&&"
      assert critic =~ "single command"
      assert critic =~ "8 to 12"
      assert critic =~ "quote"
      assert critic =~ "inline script"
      refute critic =~ "same rules as step C"
    end
  end

  # --- criterion 3: the gate ---------------------------------------------------------------

  describe "the human gate" do
    test "the project stays awaiting_approval and nothing is planned", %{root: root, name: name} do
      {:ok, %{project: project}} = conceive(name, root, script(full_script()))

      assert project.conception_state == "awaiting_approval"

      assert Conception.ensure_plannable(project) ==
               {:error, {:conception_not_approved, "awaiting_approval"}}

      assert Repo.aggregate(
               from(t in Factory.Tasks.Task, where: t.project_id == ^project.id),
               :count
             ) == 0
    end

    test "Planner.plan and mix factory.plan refuse it before calling the provider", %{
      root: root,
      name: name
    } do
      {:ok, %{project: project}} = conceive(name, root, script(full_script()))
      needle = script([])

      assert {:error, {:conception_not_approved, "awaiting_approval"}} =
               Planner.plan("build it", project, needle: needle)

      assert {:error, {:conception_not_approved, "awaiting_approval"}} =
               Plan.plan("build it", name, needle: needle)

      assert seen(needle) == []
    end

    test "an unfinished conception also blocks planning", %{root: root, name: name} do
      {:error, {"C", _}} = conceive(name, root, script(upstream()))
      project = project!(name)
      assert project.conception_state == "in_progress"

      assert {:error, {:conception_not_approved, "in_progress"}} =
               Conception.ensure_plannable(project)
    end

    test "approve/1 releases it, once, and only from awaiting_approval", %{root: root, name: name} do
      {:error, _} = conceive(name, root, script(upstream()))
      assert {:error, {:not_awaiting_approval, "in_progress"}} = Conception.approve(name)

      {:ok, _} = conceive(name, root, script(Enum.take(full_script(), -3)))
      assert {:ok, %Project{conception_state: "approved"} = project} = Conception.approve(name)
      assert Conception.ensure_plannable(project) == :ok

      assert {:error, {:not_awaiting_approval, "approved"}} = Conception.approve(name)
      assert {:error, :already_approved} = conceive(name, root, script([]))
    end

    test "approve with a tile records the choice in the database and in APPROVAL.md", %{
      root: root,
      name: name
    } do
      {:ok, %{project: project}} = conceive(name, root, script(full_script()))

      assert {:error, {:unknown_tile, 7}} = Conception.approve(name, tile: 7)
      assert project!(name).conception_state == "awaiting_approval"
      refute File.exists?(Path.join(Conception.directory(project), "APPROVAL.md"))

      assert {:ok, %Project{conception_state: "approved", conception_tile: 2} = approved} =
               Conception.approve(name, tile: 2)

      assert Conception.ensure_plannable(approved) == :ok
      assert project!(name).conception_tile == 2

      approval = File.read!(Path.join(Conception.directory(project), "APPROVAL.md"))
      assert approval =~ "tile 2" and approval =~ "style-tiles/tile-2.html"
    end

    test "approve without a tile chooses tile 1", %{root: root, name: name} do
      {:ok, _} = conceive(name, root, script(full_script()))
      assert {:ok, %Project{conception_tile: 1}} = Conception.approve(name)

      approval = File.read!(Path.join(Conception.directory(project!(name)), "APPROVAL.md"))
      assert approval =~ "tile 1"
    end

    test "a project that never went through conception is unaffected", %{root: root} do
      project =
        Repo.insert!(
          Project.changeset(%Project{}, %{
            name: "plain-#{System.unique_integer([:positive])}",
            path: root
          })
        )

      assert Conception.ensure_plannable(project) == :ok
      assert Conception.ensure_plannable(project.id) == :ok
    end

    test "the autopilot builds no round for a blocked project", %{root: root, name: name} do
      {:ok, %{project: project}} = conceive(name, root, script(full_script()))
      assert Server.build_round(project.id) == :no_work
    end
  end

  # --- criterion 4: resume -----------------------------------------------------------------

  describe "resuming" do
    test "a failure in step C does not repeat A and B on the next run", %{root: root, name: name} do
      first = script(upstream() ++ [{:error, {:quota, nil}}])
      assert {:error, {"C", {:provider, {:quota, nil}}}} = conceive(name, root, first)
      assert length(seen(first)) == 5

      rows = steps(project!(name))

      assert %{"A" => %{status: "done"}, "B" => %{status: "done"}, "C" => %{status: "failed"}} =
               rows

      assert rows["C"].error =~ "quota"

      a_file = rows["A"].output_path
      before = File.stat!(a_file).mtime

      second = script([concept_answer(roadmap()), critic_answer(roadmap()), summary_answer()])
      assert {:ok, %{state: "awaiting_approval", project: project}} = conceive(name, root, second)

      assert length(seen(second)) == 3
      assert File.stat!(a_file).mtime == before

      assert Map.new(steps(project), fn {key, step} -> {key, step.status} end) ==
               %{
                 "A" => "done",
                 "B" => "done",
                 "C" => "done",
                 "D" => "done",
                 "E" => "done",
                 "F" => "done",
                 "G" => "done"
               }
    end

    test "the stored request is the one the rerun uses", %{root: root, name: name} do
      {:error, _} =
        conceive("the original request", name, root, script(upstream() ++ [{:error, :boom}]))

      second = script([concept_answer(roadmap()), critic_answer(roadmap()), summary_answer()])
      {:ok, _} = conceive("another request", name, root, second)

      [c | _] = seen(second)
      assert Enum.map_join(c.prefix, & &1.text) =~ "the original request"
    end

    test "an invalid research answer fails step B and is retried alone", %{root: root, name: name} do
      first = script([hd(upstream()), research_json("market"), text("no json")])
      assert {:error, {"B", {:invalid_research, "platform"}}} = conceive(name, root, first)
      assert steps(project!(name))["A"].status == "done"
    end
  end

  describe "a step that fails after the provider answered (FAB-407.4)" do
    test "keeps the raw answer and the spend, then a rerun adds its own", %{
      root: root,
      name: name
    } do
      first = script([hd(upstream()), research_json("market"), text("no json for platform")])
      assert {:error, {"B", {:invalid_research, "platform"}}} = conceive(name, root, first)

      project = project!(name)
      dir = Conception.directory(project)
      assert File.read!(Path.join(dir, "B-raw-platform.txt")) == "no json for platform"

      failed = steps(project)["B"]
      assert failed.status == "failed"
      # two answered calls (market ok + platform refused), both paid
      assert failed.output_tokens == 420
      assert Decimal.compare(failed.cost_usd, 0) == :gt

      # the front that passed is on disk and is not asked again on the rerun
      assert File.read!(Path.join(dir, "B-research-market.md")) =~ "f1"
      refute File.exists?(Path.join(dir, "B-research-platform.md"))

      retry =
        script(
          [research_json("platform"), research_json("visual")] ++
            [concept_answer(roadmap()), critic_answer(roadmap()), summary_answer()]
        )

      assert {:ok, _} = conceive(name, root, retry)
      assert length(seen(retry)) == 5

      done = steps(project!(name))["B"]
      assert done.status == "done"
      assert done.output_tokens == 420 + 2 * 210
      assert Decimal.compare(done.cost_usd, failed.cost_usd) == :gt
      assert File.read!(Path.join(dir, "B-research.md")) =~ "market"
    end

    test "D's spend survives the refused roadmap that leaves it failed", %{
      root: root,
      name: name
    } do
      bad = critic_answer(bad_roadmap("circular dependency"))

      {:error, {"E", _}} =
        conceive(name, root, script(upstream() ++ [concept_answer(roadmap()), bad, bad]))

      first_d = steps(project!(name))["D"]
      assert first_d.status == "failed"
      assert first_d.output_tokens == 420

      needle = script([critic_answer(roadmap()), summary_answer()])
      assert {:ok, _} = conceive(name, root, needle)

      d = steps(project!(name))["D"]
      assert d.status == "done"
      assert d.output_tokens == 630
      assert Decimal.compare(d.cost_usd, first_d.cost_usd) == :gt
    end

    test "the stop message offers a rerun only for errors a rerun can resume" do
      alias Mix.Tasks.Factory.Conceive

      assert Conceive.stop_message({"C", {:provider, :boom}}) =~ "run again to resume"
      refute Conceive.stop_message(:already_approved) =~ "run again"
      refute Conceive.stop_message({:project_already_exists, "x"}) =~ "run again"
    end

    test "an empty answer is kept (as an empty file) and paid", %{root: root, name: name} do
      first = script([text("   ")])
      assert {:error, {"A", {:empty_answer, _}}} = conceive(name, root, first)

      dir = Conception.directory(project!(name))
      assert File.exists?(Path.join(dir, "A-raw.txt"))
      row = steps(project!(name))["A"]
      assert row.status == "failed"
      assert row.output_tokens == 210
      assert Decimal.compare(row.cost_usd, 0) == :gt
    end

    test "the refused summary is kept too", %{root: root, name: name} do
      first = script(Enum.take(full_script(), 6) ++ [text("```html
<html></html>
```")])
      assert {:error, {"F", {:invalid_summary, :no_summary}}} = conceive(name, root, first)
      assert File.exists?(Path.join(Conception.directory(project!(name)), "F-raw.txt"))
      assert Decimal.compare(steps(project!(name))["F"].cost_usd, 0) == :gt
    end
  end

  describe "research JSON is read from any shape of answer (FAB-407.4)" do
    defp research_body(front),
      do:
        Jason.encode!(%{
          "front" => front,
          "summary" => "s",
          "findings" => ["f1"],
          "sources" => [],
          "gaps" => []
        })

    for {label, build} <- [
          {"no fence", :plain},
          {"prose after the fence", :prose_after},
          {"two fences, the last one valid", :two_fences}
        ] do
      test "accepts #{label}", %{root: root, name: name} do
        build = fn json -> apply(__MODULE__, unquote(build), [json]) end

        needle =
          script([
            hd(upstream()),
            text(build.(research_body("market"))),
            research_json("platform"),
            research_json("visual"),
            concept_answer(roadmap()),
            critic_answer(roadmap()),
            summary_answer()
          ])

        assert {:ok, %{state: "awaiting_approval"}} = conceive(name, root, needle)
        dir = Conception.directory(project!(name))
        assert File.read!(Path.join(dir, "B-research.md")) =~ "f1"
      end
    end

    test "a roadmap without fence is accepted by the critic step", %{root: root, name: name} do
      loose = text("## Critique
- x

## Revised conception
revised

" <> Jason.encode!(roadmap()))
      needle = script(upstream() ++ [concept_answer(roadmap()), loose, summary_answer()])
      assert {:ok, %{state: "awaiting_approval"}} = conceive(name, root, needle)

      refute File.read!(Path.join(Conception.directory(project!(name)), "CONCEPCAO.md")) =~
               "phases"
    end

    def plain(json), do: "Here is what I found.
" <> json
    def prose_after(json), do: "```json
" <> json <> "
```
Hope this helps! {not json}"

    def two_fences(json),
      do: "```json
{\"draft\": true}
```
revised:
```json
" <> json <> "
```
"
  end

  # --- FAB-407.19: the visual direction is its own step -------------------------------------

  describe "step G: one call per style tile (FAB-407.19)" do
    defp fenced_inside(n),
      do: {:ok, text("```html
<html><body>#{n}
```js
alert(1)
```
</body></html>
```")}

    test "steps/0 ends in direction and F accepts prose without an html block", %{
      root: root,
      name: name
    } do
      assert List.last(Conception.steps()) == {"G", :direction, "direction"}

      {:ok, %{project: project}} = conceive(name, root, script(full_script()))
      assert steps(project)["F"].status == "done"
      assert File.read!(Path.join(Conception.directory(project), "SUMMARY.md")) =~ "habits slip"
    end

    test "the tiles hear the styles of the last products, and nothing without one (FAB-407.33)",
         %{
           root: root,
           name: name
         } do
      context = fn needle ->
        needle |> directions() |> hd() |> Map.fetch!(:prefix) |> Enum.map_join("\n", & &1.text)
      end

      alone = script(full_script())
      {:ok, _} = conceive(name, root, alone)
      refute context.(alone) =~ "<already_used>"

      other = Path.join(root, "other")
      File.mkdir_p!(Path.join(other, "_management"))
      {:ok, _} = Plan.ensure_project(name <> "-other", other, nil)

      File.write!(Path.join(other, "_management/DESIGN.md"), """
      ---
      colors:
        ground: "#0c3550"
      typography:
        body:
          fontFamily: "Bitter"
        note:
          fontFamily: "Bitter"
      ---
      ## Overview
      A night train board.
      ## Colors
      not this
      """)

      on_exit(fn -> File.rm_rf(root <> "-auto") end)
      again = script(full_script())
      {:ok, _} = conceive(name <> "-again", Path.join(root, "again"), again)
      text = context.(again)

      assert text =~ "<already_used>\n#{name}-other\ncolours: ground #0c3550\nfamilies: Bitter\n"
      assert text =~ "A night train board."
      refute text =~ "not this"
    end

    test "the three authored calls each carry their own variety constraint", %{
      root: root,
      name: name
    } do
      needle = script(full_script())
      {:ok, _} = conceive(name, root, needle)

      constraints = Conception.direction_constraints()
      assert length(Enum.uniq(constraints)) == 3

      requests = needle |> directions() |> Enum.reject(&preset?/1)
      assert requests |> Enum.map(&tile_of/1) |> Enum.sort() == [1, 2, 3]

      for request <- requests do
        content = hd(request.messages).content
        own = Enum.at(constraints, tile_of(request) - 1)
        assert content =~ own

        for other <- constraints -- [own], do: refute(content =~ other)
        assert Enum.any?(request.prefix, &(&1.text =~ "<conception>"))
      end
    end

    test "a fence inside the file is refused once more; two failures leave the tile out", %{
      root: root,
      name: name
    } do
      on_tile = fn
        2, _request ->
          fenced_inside(2)

        3, request ->
          if hd(request.messages).content =~ "REFUSED",
            do: valid_tile(3, request),
            else: fenced_inside(3)

        n, request ->
          valid_tile(n, request)
      end

      needle = script(full_script(), on_tile)

      assert {:ok, %{state: "awaiting_approval", project: project}} =
               conceive(name, root, needle)

      requests = directions(needle)
      assert length(requests) == 8
      retries = Enum.filter(requests, &(hd(&1.messages).content =~ "REFUSED"))
      assert retries |> Enum.map(&tile_of/1) |> Enum.sort() == [2, 3]
      assert Enum.all?(retries, &(hd(&1.messages).content =~ "fence"))

      assert Enum.map(Conception.tiles(project), & &1.number) == [1, 3, 4, 5, 6]
      dir = Conception.directory(project)
      assert File.exists?(Path.join(dir, "G-raw-tile-2.txt"))
      assert steps(project)["G"].status == "done"
      assert steps(project)["G"].error =~ "tile 2"
      assert File.read!(Path.join(dir, "SUMMARY.md")) =~ "Tile 2: not delivered"
    end

    test "G photographs the brief's subjects once and every tile is told to show them", %{
      root: root,
      name: name
    } do
      briefing =
        "## Objective\nx\n\n## Photo subjects\n- sourdough bread\n\n## Keywords\nbakery\n"

      [_ | rest] = full_script()
      needle = script([text(briefing) | rest])
      test = self()

      plug = fn conn ->
        case conn.host do
          "api.openverse.org" ->
            send(test, :searched)

            Req.Test.json(conn, %{
              "results" => [%{"url" => "https://i.x/loaf.jpg", "width" => 1200, "height" => 600}]
            })

          "i.x" ->
            Plug.Conn.send_resp(conn, 200, "JPEG")
        end
      end

      {:ok, %{project: project}} =
        conceive("uma padaria", name, root, needle, photos: true, photos_plug: plug)

      assert_received :searched
      dir = Conception.photos_dir(project)
      assert File.read!(Path.join(dir, "sourdough-bread-1.jpg")) == "JPEG"

      for request <- directions(needle) do
        prefix = Enum.map_join(request.prefix, "\n", & &1.text)
        assert prefix =~ "<photos>"
        assert prefix =~ "`../photos/sourdough-bread-1.jpg` (1200x600): sourdough bread"
      end
    end

    test "No photos reaches step A and leaves no photo to search, whatever A listed", %{
      root: root,
      name: name
    } do
      briefing =
        "## Objective\nx\n\n## Photo subjects\n- sourdough bread\n\n## Keywords\nbakery\n"

      [_ | rest] = full_script()
      needle = script([text(briefing) | rest])
      test = self()
      plug = fn conn -> send(test, :searched) && Req.Test.json(conn, %{"results" => []}) end

      {:ok, %{project: project}} =
        conceive("uma padaria", name, root, needle,
          photos: true,
          photos_plug: plug,
          pictures: "drawings"
        )

      assert hd(hd(seen(needle)).messages).content =~ "The client chose no photographs"
      stored = project |> Conception.directory() |> Path.join("A-briefing.md") |> File.read!()
      assert stored =~ "## Photo subjects\nnone\n\n## Keywords"
      refute_received :searched
      assert Photos.list(Conception.photos_dir(project)) == []
    end

    test "Real photos asks step A for a subject; the planner's choice adds no rule", %{
      root: root,
      name: name
    } do
      needle = script(full_script())
      {:ok, _} = conceive("a habit tracker", name, root, needle, pictures: "photos")
      assert hd(hd(seen(needle)).messages).content =~ "The client chose real photographs"

      again = script(full_script())
      {:ok, _} = conceive("another", name <> "-auto", root <> "-auto", again)
      refute hd(hd(seen(again)).messages).content =~ "The client chose"
    end

    test "G matches the library on the brief's English keywords alone when the brief has them", %{
      root: root,
      name: name
    } do
      words = "bakery, food, restaurant, artisan, local, neighbourhood, warm, handmade"
      briefing = "## Objective\nx\n\n## Platform\nweb\n\n## Keywords\n#{words}\n"
      [_ | rest] = full_script()
      needle = script([text(briefing) | rest])
      request = "uma padaria de bairro, site com interface web para a plataforma"
      {:ok, %{project: project}} = conceive(request, name, root, needle)

      fichas =
        project
        |> Conception.directory()
        |> Path.join("style-tiles/tiles.json")
        |> File.read!()
        |> Jason.decode!()

      expected = Enum.map(DesignLibrary.presets_for(words, 3), & &1.id)
      assert Enum.map(Enum.drop(fichas, 3), & &1["preset"]) == expected

      refute expected ==
               Enum.map(DesignLibrary.presets_for(request <> "\n\n" <> briefing, 3), & &1.id)
    end

    test "G makes six calls: three authored constraints, three presets of distinct categories", %{
      root: root,
      name: name
    } do
      needle = script(full_script())
      {:ok, %{project: project}} = conceive(name, root, needle)
      dir = Conception.directory(project)

      requests = directions(needle)
      assert requests |> Enum.map(&tile_of/1) |> Enum.sort() == [1, 2, 3, 4, 5, 6]
      {presets, authored} = Enum.split_with(requests, &preset?/1)
      assert authored |> Enum.map(&tile_of/1) |> Enum.sort() == [1, 2, 3]

      briefing = File.read!(Path.join(dir, "A-briefing.md"))

      expected = DesignLibrary.presets_for("a habit tracker\n\n" <> briefing, 3)

      assert length(expected) == 3
      assert expected |> Enum.map(& &1.category) |> Enum.uniq() |> length() == 3

      for {preset, number} <- Enum.zip(expected, 4..6) do
        request = Enum.find(presets, &(tile_of(&1) == number))
        content = hd(request.messages).content
        assert content =~ preset.text
        assert content =~ preset.name
        for constraint <- Conception.direction_constraints(), do: refute(content =~ constraint)
        assert Enum.any?(request.prefix, &(&1.text =~ "<conception>"))
      end

      fichas = dir |> Path.join("style-tiles/tiles.json") |> File.read!() |> Jason.decode!()
      assert Enum.map(fichas, & &1["number"]) == [1, 2, 3, 4, 5, 6]

      assert Enum.map(fichas, & &1["kind"]) ==
               List.duplicate("authored", 3) ++ List.duplicate("preset", 3)

      assert Enum.map(Enum.drop(fichas, 3), & &1["preset"]) == Enum.map(expected, & &1.id)
      assert Enum.map(Enum.drop(fichas, 3), & &1["name"]) == Enum.map(expected, & &1.name)
      assert Enum.all?(Enum.take(fichas, 3), &(is_nil(&1["preset"]) and &1["name"] != ""))

      tiles = Conception.tiles(project)

      assert Enum.map(tiles, & &1.kind) ==
               List.duplicate(:authored, 3) ++ List.duplicate(:preset, 3)

      assert tiles |> Enum.drop(3) |> Enum.map(& &1.preset) == Enum.map(expected, & &1.id)
      assert Enum.all?(tiles, &(&1.html =~ "tile-#{&1.number}.html"))
      assert File.read!(Path.join(dir, "SUMMARY.md")) =~ "inspired by #{hd(expected).name}"
    end

    test "two presets that fail leave four tiles and the conception goes on", %{
      root: root,
      name: name
    } do
      on_tile = fn
        n, _request when n in [5, 6] -> fenced_inside(n)
        n, request -> valid_tile(n, request)
      end

      assert {:ok, %{state: "awaiting_approval", project: project}} =
               conceive(name, root, script(full_script(), on_tile))

      assert Enum.map(Conception.tiles(project), & &1.number) == [1, 2, 3, 4]
      assert steps(project)["G"].status == "done"
      assert steps(project)["G"].error =~ "tile 5"
    end

    test "four that fail fail G with a readable error and the rerun redoes only those", %{
      root: root,
      name: name
    } do
      only_two = fn
        n, request when n in [1, 2] -> valid_tile(n, request)
        n, _request -> fenced_inside(n)
      end

      assert {:error, {"G", _reason}} = conceive(name, root, script(full_script(), only_two))

      project = project!(name)
      assert project.conception_state == "in_progress"
      g = steps(project)["G"]
      assert g.status == "failed"
      assert g.error =~ "2 of 6"
      assert g.error =~ "at least 3"
      refute g.error =~ "{"
      assert Decimal.compare(g.cost_usd, 0) == :gt

      needle = script([])
      assert {:ok, %{state: "awaiting_approval"}} = conceive(name, root, needle)
      assert seen(needle) == []
      # tiles 1 and 2 passed and are on disk: only the four that failed are asked again
      assert needle |> directions() |> Enum.map(&tile_of/1) |> Enum.sort() == [3, 4, 5, 6]
      assert length(Conception.tiles(project!(name))) == 6
    end

    test "a conception from before step G (tiles on disk, no G row) is still approvable", %{
      root: root,
      name: name
    } do
      {:ok, %{project: project}} = conceive(name, root, script(full_script()))
      Repo.delete_all(from(s in Factory.Conception.Step, where: s.key == "G"))
      {:ok, _} = project |> Project.changeset(%{conception_state: "in_progress"}) |> Repo.update()

      needle = script([])
      assert {:ok, %{state: "awaiting_approval"}} = conceive(name, root, needle)
      assert Fake.seen(needle) == []
      assert steps(project)["G"].status == "done"

      assert {:ok, %Project{conception_state: "approved", conception_tile: 2}} =
               Conception.approve(name, tile: 2)
    end

    test "an old project awaiting approval with no G row approves as before", %{
      root: root,
      name: name
    } do
      {:ok, %{project: project}} = conceive(name, root, script(full_script()))
      Repo.delete_all(from(s in Factory.Conception.Step, where: s.key == "G"))

      assert {:ok, %Project{conception_state: "approved"}} = Conception.approve(project, tile: 3)
    end

    test "the doctrine: direction.md names Google Fonts and inline SVG; summary.md has no tiles" do
      read = &File.read!(Application.app_dir(:factory, "priv/doctrine/conception/" <> &1))

      direction = read.("direction.md")
      assert direction =~ "Google Fonts"
      assert direction =~ "inline SVG"
      refute direction =~ ~r/AI/
      refute read.("summary.md") =~ ~r/tile/i
    end

    test "the visual research front asks for three references and the category default" do
      {"visual", focus} = List.keyfind(Conception.fronts(), "visual", 0)
      assert focus =~ "three"
      assert focus =~ "ground"
      assert focus =~ "default"
    end

    test "the direction step has its own room: long answers and a long session" do
      config = Conception.step_config(:direction)
      assert config.model == "sonnet-5"
      assert config.effort == "medium"
      assert config.max_turns == 6
      assert config.max_tokens >= 51_000
      assert config.timeout > :timer.seconds(489)
      assert config.font_wait_ms > 0
    end
  end

  # --- FAB-407.20: one more direction in a chosen style --------------------------------------

  describe "add_direction/3 (FAB-407.20)" do
    defp unused_presets(project) do
      used = project |> Conception.tiles() |> Enum.map(& &1.preset)
      for {id, _name, _kind} <- DesignLibrary.catalog(), id not in used, do: id
    end

    test "adds a seventh tile, refuses a repeated preset and an eleventh tile", %{
      root: root,
      name: name
    } do
      {:ok, %{project: project}} = conceive(name, root, script(full_script()))
      before = steps(project)["G"].cost_usd
      [first, second, third, fourth, fifth | _] = unused_presets(project)
      needle = script([])
      opts = [needle: needle, capture: &stub_capture/3]

      assert {:ok, %{number: 7, kind: :preset, preset: ^first} = tile} =
               Conception.add_direction(project, first, opts)

      {:ok, preset} = DesignLibrary.preset(first)
      assert tile.name == preset.name
      assert File.exists?(tile.html) and tile.png
      assert [request] = directions(needle)
      assert preset?(request) and tile_of(request) == 7
      assert hd(request.messages).content =~ preset.text
      assert Decimal.compare(steps(project)["G"].cost_usd, before) == :gt

      fichas =
        project
        |> Conception.directory()
        |> Path.join("style-tiles/tiles.json")
        |> File.read!()
        |> Jason.decode!()

      assert %{"kind" => "preset", "preset" => ^first} = Enum.find(fichas, &(&1["number"] == 7))
      assert Conception.summary(project) =~ "Tile 7"

      assert {:error, repeated} = Conception.add_direction(project, first, opts)
      assert repeated =~ "already"
      assert {:error, unknown} = Conception.add_direction(project, "no-such-preset", opts)
      assert unknown =~ "no-such-preset"

      for id <- [second, third, fourth],
          do: assert({:ok, _tile} = Conception.add_direction(project, id, opts))

      assert length(Conception.tiles(project)) == 10
      assert {:error, full} = Conception.add_direction(project, fifth, opts)
      assert full =~ "10"
      assert length(directions(needle)) == 4
      assert length(Conception.tiles(project)) == 10
    end

    test "is refused once the conception is approved, or before it awaits approval", %{
      root: root,
      name: name
    } do
      {:ok, %{project: project}} = conceive(name, root, script(full_script()))
      [id | _] = unused_presets(project)
      {:ok, _} = Conception.approve(name, tile: 4)

      needle = script([])
      assert {:error, sentence} = Conception.add_direction(project, id, needle: needle)
      assert sentence =~ "awaiting approval"
      assert directions(needle) == []
    end

    test "a tile that never comes is an error in a sentence and adds nothing", %{
      root: root,
      name: name
    } do
      {:ok, %{project: project}} = conceive(name, root, script(full_script()))
      [id | _] = unused_presets(project)
      needle = script([], fn n, _request -> fenced_inside(n) end)

      assert {:error, sentence} =
               Conception.add_direction(project, id, needle: needle, capture: &stub_capture/3)

      assert sentence =~ "tile 7"
      refute sentence =~ "{"
      assert length(Conception.tiles(project)) == 6
    end

    test "the doctrine: direction-preset.md forbids the logo and the proprietary font" do
      text =
        File.read!(Application.app_dir(:factory, "priv/doctrine/conception/direction-preset.md"))

      assert text =~ ~r/never[^.]*logo/i
      assert text =~ ~r/never[^.]*proprietary font/i
      assert text =~ "Google Fonts"
      assert text =~ "Inspirado em"
      assert text =~ "inline SVG"
      assert text =~ "{{preset}}"
    end
  end

  # --- FAB-407.21: the chosen direction is refined once and becomes DESIGN.md -----------------

  describe "choose_direction/2 (FAB-407.21)" do
    defp final_html,
      do:
        "<html><head><style>body{background:#FAFAF7;color:#1a2b3c}" <>
          "a{color:#C2410C}</style></head><body><h1>the final screen</h1></body></html>"

    defp design_md(opts \\ []) do
      colors =
        ["colors:", "  paper: \"#fafaf7\"", "  ink: \"#1A2B3C\"", "  accent: \"#c2410c\""] ++
          Keyword.get(opts, :extra_colors, [])

      typography =
        if Keyword.get(opts, :typography, true),
          do: ["typography:", "  display:", "    fontFamily: Fraunces", "    fontSize: 40px"],
          else: []

      surface =
        case Keyword.get(opts, :surface, "web") do
          nil -> []
          value -> ["surface: #{value}"]
        end

      header =
        ["---", "name: Ledger"] ++
          surface ++
          colors ++ typography ++ ["rounded:", "  md: 6px", "spacing:", "  base: 8px", "---"]

      sections =
        for name <- ~w(Overview Colors Typography Layout Components Motion) ++ ["Do's and Don'ts"] do
          "## #{name}\n\nOne paragraph about #{name}."
        end

      filler = String.duplicate("word ", Keyword.get(opts, :filler, 0))
      Enum.join(header, "\n") <> "\n\n" <> Enum.join(sections, "\n\n") <> "\n\n" <> filler
    end

    defp refine_answer(design \\ design_md(), html \\ final_html()),
      do: text("```html\n#{html}\n```\n\n```design\n#{design}\n```\n")

    defp finding,
      do: %{
        rule: "overlap",
        severity: "error",
        file: "tile-2.html",
        line: 0,
        detail: "the cart badge covers the price",
        blocking: true
      }

    defp gate_with(findings),
      do: fn _html, _root -> {:ok, %{findings: findings, unavailable: [], ran: [:page]}} end

    defp choose(project, tile, needle) do
      Conception.choose_direction(project,
        tile: tile,
        needle: needle,
        capture: &stub_capture/3,
        gate: gate_with([finding()])
      )
    end

    defp prompt_of(request),
      do:
        Enum.map_join(request.prefix, "\n", & &1.text) <>
          "\n" <> Enum.map_join(request.messages, "\n", & &1.content)

    defp design_path(root), do: Path.join(root, "_management/DESIGN.md")

    defp tiles_path(project, file),
      do: Path.join([Conception.directory(project), "style-tiles", file])

    test "one call in opus-5/high with the chosen HTML and the findings; the project still awaits",
         %{root: root, name: name} do
      {:ok, %{project: project}} = conceive(name, root, script(full_script()))
      before = steps(project)["G"].cost_usd
      needle = script([refine_answer()])

      assert {:ok, %{tile: 2, refined: true} = choice} = choose(project, 2, needle)

      assert [request] = Fake.seen(needle)
      assert [options] = Fake.seen_options(needle)
      assert request.model == "opus-5"
      assert options[:effort] == "high"
      assert request.max_turns == 6
      prompt = prompt_of(request)
      assert prompt =~ tile_html(2)
      refute prompt =~ tile_html(3)
      assert prompt =~ "the cart badge covers the price"
      assert prompt =~ "4.5:1"
      assert prompt =~ "a habit tracker"

      assert File.read!(tiles_path(project, "final.html")) =~ "the final screen"
      assert File.exists?(tiles_path(project, "final.png"))
      assert File.read!(design_path(root)) =~ "## Do's and Don'ts"
      assert File.read!(choice.design) == File.read!(design_path(root))

      assert project!(name).conception_state == "awaiting_approval"
      assert %{tile: 2, refined: true} = Conception.chosen(project)
      assert Decimal.compare(steps(project)["G"].cost_usd, before) == :gt

      assert {:ok, %{code: 0, stdout: ""}} =
               Command.run(root, "git", ["status", "--porcelain", "--", "_management"])

      config = Conception.step_config(:direction_refine)
      assert {config.model, config.effort, config.max_turns} == {"opus-5", "high", 6}
    end

    for {label, bad, why} <- [
          {"a DESIGN.md without typography", [typography: false], "typography"},
          {"a DESIGN.md of 2 000 words", [filler: 2_000], "1800"},
          {"a colour of the header absent from the HTML", [extra_colors: ["  rust: \"#ABCDEF\""]],
           "#ABCDEF"}
        ] do
      @bad bad
      @why why
      test "refuses #{label} and asks once more with the refusal", %{root: root, name: name} do
        {:ok, %{project: project}} = conceive(name, root, script(full_script()))
        needle = script([refine_answer(design_md(@bad)), refine_answer()])

        assert {:ok, %{refined: true}} = choose(project, 2, needle)

        assert [first, second] = Fake.seen(needle)
        refute hd(first.messages).content =~ "REFUSED"
        assert hd(second.messages).content =~ "REFUSED"
        assert hd(second.messages).content =~ @why
        assert String.trim(File.read!(design_path(root))) == String.trim(design_md())
      end
    end

    # FAB-407.31: the capture says which HTML it drew, so a stale preview is seen.
    defp polish(project, needle, extra \\ []) do
      capture = fn html, png, _opts ->
        File.write!(png, "png of " <> File.read!(html))
        {:ok, png}
      end

      opts = [tile: 2, needle: needle, capture: capture, gate: gate_with([]), polish: true]
      Conception.choose_direction(project, Keyword.merge(opts, extra))
    end

    test "the polish opens the rendered screen once and replaces HTML, preview and contract", %{
      root: root,
      name: name
    } do
      {:ok, %{project: project}} = conceive(name, root, script(full_script()))
      better = String.replace(final_html(), "the final screen", "the polished screen")
      contract = design_md() <> "\nPolished.\n"

      before = steps(project)["G"].cost_usd
      refine_only = script([refine_answer()])
      {:ok, _choice} = polish(project, refine_only, polish: false)
      spent = steps(project)["G"].cost_usd
      assert [_refine] = Fake.seen(refine_only)

      needle = script([refine_answer(), refine_answer(contract, better)])
      assert {:ok, %{refined: true, error: nil}} = polish(project, needle)

      assert [_refine, request] = Fake.seen(needle)
      assert [_, options] = Fake.seen_options(needle)
      assert {request.model, options[:effort]} == {"opus-5", "high"}
      assert options[:timeout] == Conception.step_config(:direction_refine).timeout
      assert "Read" in ClaudeCLI.cli_tools_for_vocabulary(request.vocabulary)
      assert hd(request.messages).content =~ tiles_path(project, "final.png")
      refute hd(request.messages).content =~ "{{"
      assert prompt_of(request) =~ "<final_html>\n" <> String.trim(final_html())
      assert prompt_of(request) =~ "<design_contract>\n---\nname: Ledger"

      assert File.read!(tiles_path(project, "final.html")) =~ "the polished screen"
      assert File.read!(tiles_path(project, "final.png")) =~ "the polished screen"
      assert File.read!(design_path(root)) =~ "Polished."

      one_call = Decimal.sub(spent, before)
      both = Decimal.add(spent, Decimal.mult(one_call, 2))
      assert Decimal.equal?(steps(project)["G"].cost_usd, both)
      assert project!(name).conception_state == "awaiting_approval"
    end

    for {label, answer, why} <- [
          {"refused", :refused, "no fenced design block"},
          {"the provider down", {:error, :timeout}, "the provider failed"}
        ] do
      @answer answer
      @why why
      test "a polish that came back #{label} keeps the refine, asked once, with the reason", %{
        root: root,
        name: name
      } do
        {:ok, %{project: project}} = conceive(name, root, script(full_script()))
        answer = if @answer == :refused, do: text("```html\n<p>x</p>\n```"), else: @answer
        needle = script([refine_answer(), answer])

        assert {:ok, %{refined: true, error: note}} = polish(project, needle)
        assert note =~ "the polish was not applied"
        assert note =~ @why
        assert length(Fake.seen(needle)) == 2
        assert File.read!(tiles_path(project, "final.html")) =~ "the final screen"
        assert File.read!(tiles_path(project, "final.png")) =~ "the final screen"
        assert String.trim(File.read!(design_path(root))) == String.trim(design_md())
      end
    end

    test "no preview of the final screen, or a refused refine: no polish call", %{
      root: root,
      name: name
    } do
      {:ok, %{project: project}} = conceive(name, root, script(full_script()))
      needle = script([refine_answer()])
      blind = fn _html, _png, _opts -> {:error, :browser_unavailable} end

      assert {:ok, %{refined: true, png: nil}} = polish(project, needle, capture: blind)
      assert length(Fake.seen(needle)) == 1

      bad = refine_answer(design_md(typography: false))
      needle = script([bad, bad])
      assert {:ok, %{refined: false}} = polish(project, needle)
      assert length(Fake.seen(needle)) == 2
    end

    # FAB-705.16: the judge of finish decides whether the polish is paid.
    defp judged(score, better) do
      body = Jason.encode!(%{"score" => score, "better_in_references" => better})
      text("```json\n#{body}\n```")
    end

    defp craft_on do
      previous = Application.get_env(:factory, :craft_judge)
      Application.put_env(:factory, :craft_judge, %{model: "opus-5", enabled: true})
      on_exit(fn -> Application.put_env(:factory, :craft_judge, previous) end)
    end

    test "a final screen the judge scores 4 is not polished", %{root: root, name: name} do
      craft_on()
      {:ok, %{project: project}} = conceive(name, root, script(full_script()))
      needle = script([refine_answer(), judged(4, [])])

      assert {:ok, %{refined: true}} = polish(project, needle)
      assert [_refine, judge] = Fake.seen(needle)
      assert judge.role == "reviewer"
      assert hd(judge.messages).content =~ "- screen-1.png"
      refute hd(judge.messages).content =~ "DESIGN"
      assert File.read!(tiles_path(project, "choice.json")) =~ ~s("craft_score": 4)
    end

    test "under 4 the polish is asked with what the references do better", %{
      root: root,
      name: name
    } do
      craft_on()
      {:ok, %{project: project}} = conceive(name, root, script(full_script()))
      better = String.replace(final_html(), "the final screen", "the polished screen")
      sentence = "the reference draws the total as a huge numeral"

      needle =
        script([refine_answer(), judged(2, [sentence]), refine_answer(design_md(), better)])

      assert {:ok, %{refined: true}} = polish(project, needle)
      assert [_refine, _judge, polish] = Fake.seen(needle)
      assert hd(polish.messages).content =~ sentence
      assert hd(polish.messages).content =~ "scored it 2 of 5"
      assert File.read!(tiles_path(project, "final.html")) =~ "the polished screen"
      assert File.read!(tiles_path(project, "choice.json")) =~ ~s("craft_score": 2)
    end

    test "a judge that failed leaves the polish as it was", %{root: root, name: name} do
      craft_on()
      {:ok, %{project: project}} = conceive(name, root, script(full_script()))
      better = String.replace(final_html(), "the final screen", "the polished screen")
      needle = script([refine_answer(), {:error, :timeout}, refine_answer(design_md(), better)])

      assert {:ok, %{refined: true, error: nil}} = polish(project, needle)
      assert [_refine, _judge, polish] = Fake.seen(needle)
      refute hd(polish.messages).content =~ "scored it"
      refute hd(polish.messages).content =~ "{{"
      assert File.read!(tiles_path(project, "final.html")) =~ "the polished screen"
    end

    test "refused twice: the choice stands on the original tile and approval says so", %{
      root: root,
      name: name
    } do
      {:ok, %{project: project}} = conceive(name, root, script(full_script()))
      bad = refine_answer(design_md(typography: false))
      needle = script([bad, bad])

      assert {:ok, %{tile: 2, refined: false, error: sentence}} = choose(project, 2, needle)
      assert length(Fake.seen(needle)) == 2
      assert sentence =~ "typography"
      refute sentence =~ "{"
      refute File.exists?(tiles_path(project, "final.html"))
      refute File.exists?(design_path(root))
      assert project!(name).conception_state == "awaiting_approval"

      assert {:ok, %Project{conception_state: "approved", conception_tile: 2}} =
               Conception.approve(name)

      approval = File.read!(Path.join(Conception.directory(project), "APPROVAL.md"))
      assert approval =~ "tile 2" and approval =~ "style-tiles/tile-2.html"
      assert approval =~ "no DESIGN.md: refine failed"
      refute approval =~ "_management/DESIGN.md"
    end

    defp approve_opts(needle),
      do: [needle: needle, capture: &stub_capture/3, gate: gate_with([])]

    test "approve with no choice refines the tile first (FAB-407.30)", %{root: root, name: name} do
      {:ok, %{project: project}} = conceive(name, root, script(full_script()))

      assert {:ok, %Project{conception_state: "approved", conception_tile: 2}} =
               Conception.approve(name, [tile: 2] ++ approve_opts(script([refine_answer()])))

      assert File.exists?(design_path(root))
      assert %{tile: 2, refined: true} = Conception.chosen(project)
      approval = File.read!(Path.join(Conception.directory(project), "APPROVAL.md"))
      assert approval =~ "_management/DESIGN.md"
    end

    test "approve with no choice and a refine refused twice still approves", %{
      root: root,
      name: name
    } do
      {:ok, %{project: project}} = conceive(name, root, script(full_script()))
      bad = refine_answer(design_md(typography: false))

      assert {:ok, %Project{conception_state: "approved", conception_tile: 2}} =
               Conception.approve(name, [tile: 2] ++ approve_opts(script([bad, bad])))

      approval = File.read!(Path.join(Conception.directory(project), "APPROVAL.md"))
      assert approval =~ "no DESIGN.md: refine failed"
    end

    test "approve with an unknown tile and no choice refuses before paying", %{
      root: root,
      name: name
    } do
      {:ok, _} = conceive(name, root, script(full_script()))
      needle = script([refine_answer()])

      assert {:error, {:unknown_tile, 7}} =
               Conception.approve(name, [tile: 7] ++ approve_opts(needle))

      assert Fake.seen(needle) == []
    end

    test "approve after the refine points planners and builders to _management/DESIGN.md", %{
      root: root,
      name: name
    } do
      {:ok, %{project: project}} = conceive(name, root, script(full_script()))
      {:ok, _choice} = choose(project, 2, script([refine_answer()]))

      assert {:error, {:not_the_chosen_tile, 2}} = Conception.approve(name, tile: 3)

      assert {:ok, %Project{conception_state: "approved", conception_tile: 2}} =
               Conception.approve(name)

      approval = File.read!(Path.join(Conception.directory(project), "APPROVAL.md"))
      assert approval =~ "_management/DESIGN.md"
      assert approval =~ "style-tiles/final.html"
      assert approval =~ "tile 2" and approval =~ "style-tiles/tile-2.html"
      assert approval =~ ~r/planners and builders/i
    end

    test "choosing another tile replaces the result; a failed refine leaves no stale DESIGN.md",
         %{root: root, name: name} do
      {:ok, %{project: project}} = conceive(name, root, script(full_script()))
      {:ok, %{refined: true}} = choose(project, 2, script([refine_answer()]))
      assert File.exists?(design_path(root))

      failing = script([text("no blocks at all"), text("still none")])
      assert {:ok, %{tile: 3, refined: false}} = choose(project, 3, failing)
      assert length(Fake.seen(failing)) == 2
      refute File.exists?(design_path(root))
      refute File.exists?(tiles_path(project, "final.html"))
      assert %{tile: 3, refined: false} = Conception.chosen(project)

      assert {:ok, %{code: 0, stdout: ""}} =
               Command.run(root, "git", ["status", "--porcelain", "--", "_management"])

      assert {:ok, %Project{conception_tile: 3}} = Conception.approve(name)
    end

    test "is refused in a sentence for an unknown tile or once approved", %{
      root: root,
      name: name
    } do
      {:ok, %{project: project}} = conceive(name, root, script(full_script()))
      needle = script([])

      assert {:error, unknown} = choose(project, 9, needle)
      assert unknown =~ "9"
      {:ok, _} = Conception.approve(name, tile: 1)
      assert {:error, approved} = choose(project, 2, needle)
      assert approved =~ "awaiting approval"
      assert Fake.seen(needle) == []
    end

    test "an old conception (no gallery, no choice) approves a tile exactly as before", %{
      root: root,
      name: name
    } do
      {:ok, %{project: project}} = conceive(name, root, script(full_script()))
      File.rm_rf!(tiles_path(project, ""))
      assert Conception.chosen(project) == nil

      assert {:ok, %Project{conception_tile: 1}} = Conception.approve(name, tile: 1)
      approval = File.read!(Path.join(Conception.directory(project), "APPROVAL.md"))
      assert approval =~ "take palette, typography and component style from that tile"
      refute approval =~ "DESIGN.md"
    end

    test "the doctrine: direction-refine.md keeps the direction and asks for the two blocks" do
      text =
        File.read!(Application.app_dir(:factory, "priv/doctrine/conception/direction-refine.md"))

      assert text =~ ~r/same direction/i
      assert text =~ "```design"
      assert text =~ "1800"

      for section <- ~w(Overview Colors Typography Layout Components Motion),
          do: assert(text =~ section)

      assert text =~ "Do's and Don'ts"
      refute text =~ "Step G - VISUAL DIRECTION"
    end
  end

  # --- FAB-407.22: the conception never asks for report_result -----------------------------

  describe "no conception request offers report_result (FAB-407.22)" do
    # What each role gives the conception, minus `report_result` (nobody reads its report and no
    # tool server is open). Research keeps its own vocabulary, with the web.
    @planner_tools ~w[catalog list read search]
    @research_tools ~w[read list search web_search web_fetch]

    # A paid answer: the fake's default usage rounds to cents that a test cannot see move.
    defp paid(body),
      do: Fake.response(blocks: [%{type: :text, text: body}], output_tokens: 100_000)

    defp paid_tile(n, _request), do: {:ok, paid("```html
#{tile_html(n)}
```")}

    defp paid_refine,
      do: paid("```html
#{final_html()}
```

```design
#{design_md()}
```
")

    defp footer_spent(project) do
      [_all, value] =
        Regex.run(
          ~r/Spent on the conception so far: US\$ (-?[\d.]+)/,
          Conception.summary(project)
        )

      Decimal.new(value)
    end

    defp steps_spent(project) do
      project
      |> Conception.list_steps()
      |> Enum.reduce(Decimal.new(0), &Decimal.add(&2, &1.cost_usd))
      |> Decimal.round(2)
    end

    defp gallery_preset(project), do: project |> unused_presets() |> hd()

    test "A to G, add_direction/3 and choose_direction/2: report_result is in no request", %{
      root: root,
      name: name
    } do
      conceiving = script(full_script())
      {:ok, %{project: project}} = conceive(name, root, conceiving)
      adding = script([])

      {:ok, _tile} =
        Conception.add_direction(project, gallery_preset(project),
          needle: adding,
          capture: &stub_capture/3
        )

      choosing = script([refine_answer()])
      assert {:ok, %{refined: true}} = choose(project, 2, choosing)

      requests = Enum.flat_map([conceiving, adding, choosing], &Fake.seen/1)
      assert length(requests) == 1 + 3 + 3 + 6 + 1 + 1

      for request <- requests do
        refute "report_result" in request.tools
        refute "report_result" in (request.vocabulary || [])
        refute ClaudeCLI.system_prompt(request) =~ "report_result"
      end
    end

    test "each step keeps the reading tools it had; research keeps the web", %{
      root: root,
      name: name
    } do
      needle = script(full_script())
      {:ok, _} = conceive(name, root, needle)

      {research, others} = needle |> Fake.seen() |> Enum.split_with(&(&1.role == "researcher"))
      assert length(research) == 3 and length(others) == 4 + 6

      for request <- others do
        assert request.role == "planner"
        assert request.tools == @planner_tools
        assert Enum.sort(request.vocabulary) == @planner_tools
        assert ClaudeCLI.cli_tools_for_vocabulary(request.vocabulary) == ~w[Glob Grep Read]
      end

      for request <- research do
        assert request.tools == @planner_tools
        assert request.vocabulary == @research_tools

        assert ClaudeCLI.cli_tools_for_vocabulary(request.vocabulary) ==
                 ~w[Glob Grep Read WebFetch WebSearch]
      end
    end

    test "the summary footer is the spend of the steps once each one is recorded", %{
      root: root,
      name: name
    } do
      {:ok, %{project: project}} =
        conceive(name, root, script(full_script(), &paid_tile/2))

      after_g = footer_spent(project)
      assert Decimal.compare(after_g, 0) == :gt
      assert Decimal.equal?(after_g, steps_spent(project))

      {:ok, _tile} =
        Conception.add_direction(project, gallery_preset(project),
          needle: script([], &paid_tile/2),
          capture: &stub_capture/3
        )

      after_add = footer_spent(project)
      assert Decimal.compare(after_add, after_g) == :gt
      assert Decimal.equal?(after_add, steps_spent(project))

      assert {:ok, %{refined: true}} = choose(project, 2, script([paid_refine()]))

      after_choice = footer_spent(project)
      assert Decimal.compare(after_choice, after_add) == :gt
      assert Decimal.equal?(after_choice, steps_spent(project))
      assert Conception.summary(project) =~ "- Tile 7:"
    end

    test "the reader does not loosen: a report_result block after the html is refused" do
      report = "```report_result
{\"summary\": \"drew the tile\"}
```
"
      tile = "```html
#{tile_html(1)}
```

" <> report

      assert {:error, :fence_inside} = Conception.tile_html(tile)

      assert {:error, {:html, :fence_inside}} =
               Conception.refined_answer("```html
#{final_html()}
```

```design
#{design_md()}
```

" <> report)
    end
  end

  # --- FAB-407.23: the surface of the product ----------------------------------------------

  describe "the surface of the product (FAB-407.23)" do
    defp write_roadmap(project, map) do
      dir = Conception.directory(project)
      File.mkdir_p!(dir)
      File.write!(Path.join(dir, "roadmap.json"), Jason.encode!(map))
    end

    test "surface: none skips G without a call, at zero cost, and approves without a tile", %{
      root: root,
      name: name
    } do
      needle = script(full_script(roadmap(nil, "none")))

      assert {:ok, %{state: "awaiting_approval", project: project}} =
               conceive(name, root, needle)

      assert directions(needle) == []

      assert %{
               status: "done",
               model: "code",
               error: "no visual direction: the product has no screen"
             } =
               g = steps(project)["G"]

      assert Decimal.equal?(g.cost_usd || Decimal.new(0), 0)
      assert (g.output_tokens || 0) == 0
      assert Conception.surface(project) == :none
      assert Conception.tiles(project) == []

      summary = File.read!(Path.join(Conception.directory(project), "SUMMARY.md"))
      refute summary =~ "## Style tiles"

      assert {:ok, %Project{conception_state: "approved"} = approved} = Conception.approve(name)
      assert approved.conception_tile == nil
      approval = File.read!(Path.join(Conception.directory(project), "APPROVAL.md"))
      assert approval =~ "the product has no screen"
      refute approval =~ "tile-1.html"
    end

    test "surface: web runs G as before: the six direction requests", %{root: root, name: name} do
      needle = script(full_script(roadmap(nil, "web")))
      {:ok, %{project: project}} = conceive(name, root, needle)

      assert length(directions(needle)) == 6
      assert Conception.surface(project) == :web
      assert Enum.map(Conception.tiles(project), & &1.number) == [1, 2, 3, 4, 5, 6]
    end

    test "a roadmap without surface is refused by E and goes back to the critic", %{
      root: root,
      name: name
    } do
      bare = Map.delete(roadmap(), "surface")
      bad = critic_answer(bare)
      needle = script(upstream() ++ [concept_answer(bare), bad, bad])

      assert {:error, {"E", {:invalid_surface, nil}}} = conceive(name, root, needle)

      [_first, repair] =
        Enum.filter(seen(needle), &(hd(&1.messages).content =~ "Step D - CRITIC"))

      assert hd(repair.messages).content =~ "surface"
    end

    test "concept.md and critic.md spell out the five surfaces and where they come from" do
      for file <- ~w(concept.md critic.md) do
        text = File.read!(Application.app_dir(:factory, "priv/doctrine/conception/" <> file))
        assert text =~ ~s("surface"), file
        for value <- Roadmap.surfaces(), do: assert(text =~ ~s("#{value}"), file <> " " <> value)
        assert text =~ "platform research" or text =~ "platform found in the research", file
      end
    end

    test "surface/1 reads an old roadmap from disk, and is web without a roadmap", %{
      root: root,
      name: name
    } do
      {:ok, project} = Plan.ensure_project(name, root, nil)
      assert Conception.surface(project) == :web

      write_roadmap(project, %{"phases" => [phase("P1")]})
      assert Conception.surface(project) == :none

      write_roadmap(project, %{"phases" => [Map.put(phase("P1"), "interface", true)]})
      assert Conception.surface(project) == :web

      write_roadmap(project, %{"surface" => "terminal", "phases" => [phase("P1")]})
      assert Conception.surface(project) == :terminal
    end
  end

  # --- FAB-407.24: the gallery draws on the product's surface ------------------------------

  describe "the gallery draws the first screen on the product's surface (FAB-407.24)" do
    # The three doctrines as they were before FAB-407.24: the web prompts are these, rendered,
    # plus the gate-width bullet of item 6 and nothing else.
    defp before(name),
      do: File.read!(Path.join("test/support/fixtures/conception_web_before", name <> ".md"))

    defp render(text, values),
      do: Enum.reduce(values, text, fn {k, v}, acc -> String.replace(acc, "{{#{k}}}", v) end)

    @anchor "no region over a third empty.\n"
    @surface_key "`surface` (exactly `web`, the surface this screen is drawn for)"
    @surface_refusal "a `surface` other than `web`"
    defp with_fit(text, surface),
      do: String.replace(text, @anchor, @anchor <> "- " <> Surface.fit(surface) <> "\n")

    defp content(request), do: hd(request.messages).content

    defp recorder do
      test = self()

      capture = fn html, png, opts ->
        send(test, {:captured, Path.basename(png), opts[:viewport]})
        stub_capture(html, png, opts)
      end

      gate = fn _html, opts ->
        send(test, {:gate, opts})
        {:ok, %{findings: [], unavailable: [], ran: [:page]}}
      end

      {capture, gate}
    end

    defp frame(surface), do: surface |> Surface.frame() |> then(fn {w, h} -> "#{w}x#{h}" end)

    test "the fit sentence names the gate widths and forbids a wider fixed width" do
      for surface <- [:web, :mobile, :desktop, :terminal] do
        fit = Surface.fit(surface)
        for width <- Surface.widths(surface), do: assert(fit =~ "#{width}", "#{surface}")
        assert fit =~ "fixed width", "#{surface}"
      end
    end

    test "web: the six requests and the refine are the text of before plus the fit bullet", %{
      root: root,
      name: name
    } do
      needle = script(full_script(roadmap(nil, "web")))
      {:ok, %{project: project}} = conceive(name, root, needle)
      tiles = Map.new(Conception.tiles(project), &{&1.number, &1})
      constraints = Conception.direction_constraints()

      for request <- directions(needle) do
        n = tile_of(request)

        old =
          if n <= 3 do
            render(before("direction"), tile: "#{n}", constraint: Enum.at(constraints, n - 1))
          else
            {:ok, preset} = DesignLibrary.preset(tiles[n].preset)

            render(before("direction-preset"),
              tile: "#{n}",
              name: preset.name,
              preset: preset.text
            )
          end

        assert content(request) == with_fit(old, :web), "tile #{n}"
      end

      refine = script([refine_answer()])
      assert {:ok, %{refined: true}} = choose(project, 2, refine)
      [request] = Fake.seen(refine)

      old = render(before("direction-refine"), tile: "2")
      paragraph = "`DESIGN.md` is the legend now.\n"

      expected =
        old
        |> String.replace(paragraph, paragraph <> "\n" <> Surface.fit(:web) <> "\n")
        |> String.replace("with four keys: `colors`", "with five keys: #{@surface_key}, `colors`")
        |> String.replace("of the\nfour keys,", "of the\nfive keys, #{@surface_refusal},")

      assert content(request) == expected
    end

    defp refine_with(surface),
      do: "```html\n#{final_html()}\n```\n\n```design\n#{design_md(surface: surface)}\n```\n"

    test "refined_answer/2: a DESIGN.md without surface or with another one is refused" do
      assert {:ok, _html, _design} = Conception.refined_answer(refine_with("web"))
      assert {:ok, _html, _design} = Conception.refined_answer(refine_with("mobile"), :mobile)
      assert {:error, {:design, [missing]}} = Conception.refined_answer(refine_with(nil))
      assert missing =~ "`surface`"

      assert {:error, {:design, [wrong]}} =
               Conception.refined_answer(refine_with("web"), :terminal)

      assert wrong =~ "`web`" and wrong =~ "`terminal`"
    end

    for surface <- [:web, :mobile, :desktop, :terminal] do
      @surface surface
      @terminal surface == :terminal
      @narrow surface in [:mobile, :terminal]
      test "#{surface}: the requests carry the frame and the screen of the table", %{
        root: root,
        name: name
      } do
        needle = script(full_script(roadmap(nil, "#{@surface}")))
        {:ok, _} = conceive(name, root, needle)
        {presets, authored} = needle |> directions() |> Enum.split_with(&preset?/1)

        assert authored != []
        assert presets == [] == @terminal

        for request <- Enum.take(authored, 1) ++ Enum.take(presets, 1) do
          text = content(request)
          assert text =~ Surface.screen(@surface)
          assert text =~ frame(@surface)
          assert text =~ Surface.fit(@surface)
          refute @narrow and text =~ "1280x800"
        end
      end
    end

    test "terminal: six authored requests, distinct constraints; add_direction/3 refuses", %{
      root: root,
      name: name
    } do
      needle = script(full_script(roadmap(nil, "terminal")))
      {:ok, %{project: project}} = conceive(name, root, needle)
      constraints = Conception.direction_constraints(:terminal)

      assert length(Enum.uniq(constraints)) == 6
      requests = directions(needle)
      assert requests |> Enum.map(&tile_of/1) |> Enum.sort() == [1, 2, 3, 4, 5, 6]
      refute Enum.any?(requests, &preset?/1)

      for request <- requests do
        own = Enum.at(constraints, tile_of(request) - 1)
        assert content(request) =~ own
        for other <- constraints -- [own], do: refute(content(request) =~ other)
      end

      [preset | _] = unused_presets(project)

      assert {:error, why} = Conception.add_direction(project, preset, needle: script([]))
      assert why =~ "styles of the library do not apply to a terminal product"
    end

    for {surface, size, widths} <- [
          {:web, {1280, 800}, [1280, 390]},
          {:mobile, {390, 844}, [390]},
          {:desktop, {1280, 800}, [1280, 1024]},
          {:terminal, {1000, 600}, [1000]}
        ] do
      @surface surface
      @size size
      @widths widths
      @terminal surface == :terminal
      test "#{surface}: the capture gets the frame and the gate the widths of the table", %{
        root: root,
        name: name
      } do
        {capture, gate} = recorder()
        needle = script(full_script(roadmap(nil, "#{@surface}")))

        {:ok, %{project: project}} =
          conceive("a habit tracker", name, root, needle, capture: capture)

        for _n <- 1..6, do: assert_received({:captured, "tile-" <> _, @size})

        refine = script([refine_answer(design_md(surface: "#{@surface}"))])

        assert {:ok, %{refined: true}} =
                 Conception.choose_direction(project,
                   tile: 2,
                   needle: refine,
                   capture: capture,
                   gate: gate
                 )

        assert_received {:captured, "final.png", @size}
        assert_received {:gate, opts}
        assert opts[:widths] == @widths
        assert opts[:root] == project.path
        assert opts[:detector] == false == @terminal
      end
    end
  end
end
