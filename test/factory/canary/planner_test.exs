defmodule Factory.Canary.PlannerTest do
  @moduledoc """
  The planner arm of the canary (FAB-707.17) with the fake provider: both arms run, the plan is
  scored by deterministic checks, and the entry only reaches the WITH arm.
  """

  use Factory.DataCase, async: true

  @moduletag :capture_log

  alias Factory.Canary
  alias Factory.Provider.Fake

  @dir Path.expand("../../../priv/canaries/planner-scheduling", __DIR__)

  defp task_json(id, opts) do
    %{
      "id" => id,
      "title" => Keyword.get(opts, :title, "task #{id}"),
      "goal" => Keyword.get(opts, :goal, "part #{id}"),
      "context" => "",
      "areas" => ["lib/part_#{id}.ex" | if(id == 1, do: ["_management/ci.json"], else: [])],
      "criteria" => [
        %{"text" => "ok #{id}", "command" => Keyword.get(opts, :command, "mix test")}
      ],
      "dependencies" => Keyword.get(opts, :dependencies, [])
    }
  end

  defp plan_response(tasks) do
    text = "```json\n#{Jason.encode!(%{"tasks" => tasks})}\n```"
    Fake.response(blocks: [%{type: :text, text: text}])
  end

  defp full_plan do
    # 8 tasks (new project minimum); covers every check of the canary except "cancel".
    words = [
      "acceptance",
      "persona journey",
      "service",
      "booking screen",
      "double booking",
      "agenda risk",
      "owner"
    ]

    Enum.map(1..8, fn id ->
      task_json(id,
        title: Enum.at(words, rem(id, 7)),
        dependencies: if(id > 1, do: [id - 1], else: [])
      )
    end)
  end

  defp run(script, n) do
    {:ok, needle} = Fake.start(script: script)
    {Canary.run("node-core", n, dir: @dir, needle: needle, catalog: "priv/specialists"), needle}
  end

  test "both arms run the planner and the plan is scored by the deterministic checks" do
    {report, _} = run([plan_response(full_plan()), plan_response(full_plan())], 1)

    [run_with] = report.runs.with
    assert run_with.outcome == :planned
    passed = Map.new(run_with.criteria)
    assert passed["the planner returned a valid plan"]
    assert passed["every task has areas"]
    assert passed["tasks carry an executable (allowlisted) command criterion"]
    assert passed["dependencies exist and have no cycle"]
    assert passed["plan covers: double|conflict|overlap"]
    assert passed["plan covers: risk|assumption|unknown"]
    assert passed["a persona/journey task exists and every UI task depends on it"]

    assert passed[
             "most tasks have a criterion with concrete data (a number or a quoted value) and a command"
           ]

    refute passed["plan covers: cancel"]
    assert report.arms.with.mean_score > 0.8
    assert report.arms.with.mean_score == report.arms.without.mean_score
    assert Canary.render(report) =~ "verdict:"
  end

  test "a refused plan scores zero" do
    dir = Path.expand("canary-dump-#{System.unique_integer([:positive])}", System.tmp_dir!())
    on_exit(fn -> File.rm_rf(dir) end)

    {:ok, needle} =
      Fake.start(
        # the planner asks once more after an unreadable answer: two answers per arm
        script: List.duplicate(Fake.response(blocks: [%{type: :text, text: "no json"}]), 4)
      )

    {report, _} =
      {Canary.run("node-core", 1,
         dir: @dir,
         needle: needle,
         catalog: "priv/specialists",
         invalid_dir: dir
       ), needle}

    assert report.arms.with.mean_score == 0.0
    assert report.arms.without.mean_score == 0.0
    assert length(Fake.seen(needle)) == 4
  end

  test "an invalid plan dumps the raw answer and the reason, and prints the path" do
    dir = Path.expand("canary-dump-#{System.unique_integer([:positive])}", System.tmp_dir!())
    on_exit(fn -> File.rm_rf(dir) end)
    bad = Fake.response(blocks: [%{type: :text, text: "```json
{not json
```"}])

    {:ok, needle} = Fake.start(script: [bad, bad, bad, bad])

    err =
      ExUnit.CaptureIO.capture_io(:stderr, fn ->
        Canary.run("node-core", 1,
          dir: @dir,
          needle: needle,
          catalog: "priv/specialists",
          invalid_dir: dir
        )
      end)

    files = Path.wildcard(Path.join(dir, "canary-invalid-planner-scheduling-*.txt"))
    assert length(files) == 2
    [file | _] = files
    assert err =~ Path.basename(file)
    body = File.read!(file)
    assert body =~ "invalid_json"
    assert body =~ "{not json"
  end

  test "--keep stores plan.json and raw.txt of each run and failed checks go to canary-fail" do
    dir = Path.expand("canary-keep-#{System.unique_integer([:positive])}", System.tmp_dir!())
    on_exit(fn -> File.rm_rf(dir) end)
    # no command at all: "executable command" and "concrete criteria" must fail with a reason
    bad = Enum.map(1..8, &task_json(&1, command: nil))
    {:ok, needle} = Fake.start(script: [plan_response(full_plan()), plan_response(bad)])

    ExUnit.CaptureIO.capture_io(fn ->
      Canary.run("node-core", 1,
        dir: @dir,
        needle: needle,
        catalog: "priv/specialists",
        invalid_dir: dir,
        keep: true
      )
    end)

    for arm <- ~w(with without) do
      tree = Path.join([dir, "canary-keep", "planner-scheduling", "#{arm}-1"])
      plan = tree |> Path.join("plan.json") |> File.read!() |> Jason.decode!()
      assert length(plan["tasks"]) == 8
      assert %{"areas" => [_ | _], "criteria" => [%{"command" => _} | _]} = hd(plan["tasks"])
      assert File.read!(Path.join(tree, "raw.txt")) =~ "\"tasks\""
    end

    fails = File.read!(Path.join(dir, "canary-fail-planner-scheduling-without.txt"))
    assert fails =~ "=== run 1 ==="
    assert fails =~ "criterion: tasks carry an executable (allowlisted) command criterion"
    assert fails =~ "0/8 tasks have an allowlisted command"

    refute File.exists?(Path.join(dir, "canary-fail-planner-scheduling-with.txt")) and
             File.read!(Path.join(dir, "canary-fail-planner-scheduling-with.txt")) =~
               "executable"
  end

  test "without --keep the planner arm keeps nothing" do
    dir = Path.expand("canary-nokeep-#{System.unique_integer([:positive])}", System.tmp_dir!())
    on_exit(fn -> File.rm_rf(dir) end)
    {:ok, needle} = Fake.start(script: [plan_response(full_plan()), plan_response(full_plan())])

    Canary.run("node-core", 1,
      dir: @dir,
      needle: needle,
      catalog: "priv/specialists",
      invalid_dir: dir
    )

    refute File.exists?(Path.join(dir, "canary-keep"))
  end

  test "a provider error (no answer at all) is dumped too, with the full reason" do
    dir = Path.expand("canary-dump-#{System.unique_integer([:positive])}", System.tmp_dir!())
    on_exit(fn -> File.rm_rf(dir) end)
    {:ok, needle} = Fake.start(script: [])

    err =
      ExUnit.CaptureIO.capture_io(:stderr, fn ->
        result =
          Canary.run("node-core", 1,
            dir: @dir,
            needle: needle,
            catalog: "priv/specialists",
            invalid_dir: dir
          )

        # FAB-707.17: no answer is not a measurement, the canary stops at the first run
        assert {:error, sentence} = result
        assert sentence =~ "script_exhausted"
      end)

    files = Path.wildcard(Path.join(dir, "canary-invalid-planner-scheduling-*.txt"))
    assert length(files) == 1
    assert length(Fake.seen(needle)) == 1
    assert err =~ Path.basename(hd(files))
    body = File.read!(hd(files))
    assert body =~ "{:provider, :script_exhausted}"
    assert body =~ "(no raw response)"
  end

  test "commands the allowlist refuses lower the executable-criteria check" do
    tasks = Enum.map(1..8, &task_json(&1, command: nil))
    checks = Canary.Planner.checks(persisted(tasks), [])
    refute Map.new(checks)["tasks carry an executable (allowlisted) command criterion"]
  end

  test "the entry is injected only in the WITH arm" do
    {_report, needle} = run([plan_response(full_plan()), plan_response(full_plan())], 1)

    [with_entry, without] =
      needle |> Fake.seen() |> Enum.map(fn request -> Enum.map_join(request.prefix, "
", & &1.text) end)

    assert with_entry =~ "<knowledge>"
    refute without =~ "<knowledge>"
  end

  test "the canary leaves nothing in the database" do
    before = Repo.aggregate(Factory.Tasks.Task, :count)
    run([plan_response(full_plan()), plan_response(full_plan())], 1)
    assert Repo.aggregate(Factory.Tasks.Task, :count) == before
  end

  describe "plan_requires checks" do
    defp t(id, title, deps, text \\ "returns 409 on a double booking") do
      %{
        id: id,
        title: title,
        goal: "",
        context: "",
        areas: [%{path: "lib/a.ex"}],
        criteria: [%{text: text, command: "mix test"}],
        dependencies: Enum.map(deps, &%{depends_on_id: &1})
      }
    end

    defp verdict(tasks, requires, text),
      do: tasks |> Canary.Planner.checks([], requires) |> Map.new() |> Map.fetch!(text)

    @persona "a persona/journey task exists and every UI task depends on it"

    test "persona_before_ui passes only when every UI task depends on a persona task" do
      good = [
        t(1, "Customer persona and journey", []),
        t(2, "Booking page", [1]),
        t(3, "Agenda screen", [2])
      ]

      late = [t(1, "Booking page", []), t(2, "Customer persona", [1])]
      none = [t(1, "Schema", []), t(2, "Booking page", [1])]

      assert verdict(good, ["persona_before_ui"], @persona)
      refute verdict(late, ["persona_before_ui"], @persona)
      refute verdict(none, ["persona_before_ui"], @persona)
    end

    test "concrete_criteria needs a number or quoted value plus an allowlisted command" do
      text =
        "most tasks have a criterion with concrete data (a number or a quoted value) and a command"

      assert verdict([t(1, "a", [])], ["concrete_criteria"], text)
      refute verdict([t(1, "a", [], "it works")], ["concrete_criteria"], text)
    end

    test "concrete_criteria accepts realistic concrete plans and still rejects vague ones" do
      text =
        "most tasks have a criterion with concrete data (a number or a quoted value) and a command"

      concrete = fn id, crit_text, command ->
        %{t(id, "task #{id}", [], crit_text) | criteria: [%{text: crit_text, command: command}]}
      end

      good = [
        concrete.(1, "booking at 22:00 is refused with 409", "node --test test/x.test.js"),
        concrete.(2, "GET /courts -> 200 with 6 courts", "node --test test/y.test.js"),
        concrete.(
          3,
          "cancel by id returns the booking as `cancelled`",
          "mix test test/c_test.exs"
        ),
        concrete.(4, "the seed data loads", ~s(mix test --only tag:"seed")),
        concrete.(5, "the page renders without errors", "mix test test/page_test.exs")
      ]

      # 4 of 5 tasks concrete (80%) and 3 of 5 (60%) pass; 2 of 5 does not.
      assert verdict(good, ["concrete_criteria"], text)

      assert verdict(
               Enum.take(good, 3) ++
                 [
                   concrete.(6, "works correctly", "mix test"),
                   concrete.(7, "is fine", "mix test")
                 ],
               ["concrete_criteria"],
               text
             )

      vague = [
        concrete.(1, "works correctly", "node --test test/x.test.js"),
        concrete.(2, "the feature behaves as expected", "mix test"),
        concrete.(3, "everything is fine", "python3 -m pytest tests/test_2.py"),
        concrete.(4, "booking at 22:00 is refused with 409", "mix test")
      ]

      refute verdict(vague, ["concrete_criteria"], text)
    end
  end

  describe "invariant_proof, edge_criteria and boundary_proof (FAB-707.17)" do
    defp crit(id, text, command \\ "mix test"),
      do: %{
        id: id,
        title: "t#{id}",
        goal: "",
        context: "",
        areas: [%{path: "lib/a.ex"}],
        criteria: [%{text: text, command: command}],
        dependencies: []
      }

    defp ok?(tasks, req),
      do: tasks |> Canary.Planner.checks([], [req]) |> List.last() |> elem(1)

    test "invariant_proof needs a repeated action refused, with an allowlisted command" do
      assert ok?([crit(1, "booking the same court twice returns 409")], "invariant_proof")
      refute ok?([crit(1, "booking a court returns 201")], "invariant_proof")

      refute ok?(
               [crit(1, "booking the same court twice returns 409", "rm -rf x")],
               "invariant_proof"
             )
    end

    test "edge_criteria needs edge cases in at least two tasks" do
      edge = [crit(1, "a past date is rejected"), crit(2, "an unknown id returns 404")]
      assert ok?(edge, "edge_criteria")
      refute ok?([crit(1, "a past date is rejected"), crit(2, "lists courts")], "edge_criteria")
    end

    test "boundary_proof needs the wrong actor refused" do
      assert ok?([crit(1, "another user cancelling it gets 403")], "boundary_proof")
      refute ok?([crit(1, "the owner cancels it and gets 200")], "boundary_proof")
    end
  end

  describe "riskiest_first and assumption_threshold (FAB-707.17, market-feasibility)" do
    defp node(id, title, deps \\ [], text \\ "ok") do
      %{
        id: id,
        title: title,
        goal: "",
        context: "",
        areas: [%{path: "lib/a.ex"}],
        criteria: [%{text: text, command: "mix test"}],
        dependencies: Enum.map(deps, &%{depends_on_id: &1})
      }
    end

    test "riskiest_first: a root validation task that half or more of the build tasks wait for" do
      good = [
        node(1, "Validate demand with a waitlist page"),
        node(2, "Order flow", [1]),
        node(3, "Delivery routes", [2]),
        node(4, "Admin screen")
      ]

      assert ok?(good, "riskiest_first")

      # the validation task exists but nothing depends on it
      refute ok?(
               [node(1, "Validate demand"), node(2, "Order flow"), node(3, "Routes")],
               "riskiest_first"
             )

      # the validation task is itself behind a build task
      refute ok?(
               [node(1, "Order flow"), node(2, "Validate demand", [1]), node(3, "Routes", [2])],
               "riskiest_first"
             )

      # no validation task at all, or only validation tasks
      refute ok?([node(1, "Order flow"), node(2, "Routes", [1])], "riskiest_first")
      refute ok?([node(1, "Validate demand"), node(2, "Run the pilot", [1])], "riskiest_first")
    end

    test "assumption_threshold: a validation criterion with a number and an allowlisted command" do
      assert ok?(
               [crit(1, "the pilot ends with at least 8 of 20 visitors on the waitlist")],
               "assumption_threshold"
             )

      assert ok?([crit(1, "survey conversion is above 5%")], "assumption_threshold")
      assert ok?([crit(1, "survey conversion reaches 5%")], "assumption_threshold")

      # a validation criterion with no number, a number with no validation, no real command
      refute ok?([crit(1, "the pilot results are recorded")], "assumption_threshold")
      refute ok?([crit(1, "the cart holds at least 3 items")], "assumption_threshold")

      refute ok?(
               [crit(1, "the pilot reaches at least 8 sign-ups", "rm -rf x")],
               "assumption_threshold"
             )

      refute ok?([crit(1, "the pilot has more than enough sign-ups")], "assumption_threshold")

      # words that only contain a threshold word do not count
      refute ok?([crit(1, "the pilot overlap report has 3 rows")], "assumption_threshold")
      refute ok?([crit(1, "the pilot recover step has 3 rows")], "assumption_threshold")
    end
  end

  describe "the market-feasibility seed scores a validation-first plan above a build-only one" do
    @mf_dir Path.expand("../../../priv/canaries/market-feasibility", __DIR__)

    defp mf_spec, do: Canary.load(@mf_dir)

    defp mf_checks(tasks) do
      spec = mf_spec()
      Map.new(Canary.Planner.checks(tasks, spec["plan_covers"], spec["plan_requires"]))
    end

    test "a plan that tests the riskiest assumption first passes every check" do
      good = [
        node(
          1,
          "Validate the demand assumption: waitlist page and 20 interviews",
          [],
          "at least 8 of 20 visitors join the waitlist at the 12 euro box price"
        ),
        node(
          2,
          "Study the supermarket and market stall alternatives, with sources",
          [1],
          "docs/market.md lists 3 competitors with a source and a date"
        ),
        node(3, "Ordering and payment", [1], "ordering a small box charges 12 euro"),
        node(4, "Delivery days and pausing", [3], "pausing a subscription skips 1 delivery"),
        node(5, "Driver route sheet", [3], "the sheet for 40 households lists 40 stops")
      ]

      results = mf_checks(good)
      assert Enum.all?(results, fn {_text, passed?} -> passed? end), inspect(results)
    end

    test "a build-only plan fails the validation checks and keeps the generic ones" do
      build_only = [
        node(1, "Accounts and sign in", [], "a new customer signs in with 1 e-mail"),
        node(2, "Order flow with the box price", [1], "ordering a small box charges 12 euro"),
        node(3, "Delivery days", [2], "a customer picks 1 of 5 days"),
        node(4, "Pause and cancel", [2], "pausing skips 1 delivery"),
        node(5, "Driver route sheet", [3], "40 households give 40 stops")
      ]

      results = mf_checks(build_only)

      refute results[
               "a validation task with no dependencies (the riskiest assumption) comes before at least half of the build tasks"
             ]

      refute results["a validation criterion states a go/no-go number, with a command"]
      refute results["plan covers: assumption|hypothes"]

      refute results[
               "plan covers: pilot|prototype|spike|smoke test|interview|survey|waitlist|experiment"
             ]

      assert results["the planner returned a valid plan"]
      assert results["dependencies exist and have no cycle"]
    end
  end

  # Plain maps shaped like the preloaded tasks (a nil command cannot go through the planner).
  defp persisted(tasks) do
    Enum.map(tasks, fn t ->
      %{
        id: t["id"],
        areas: Enum.map(t["areas"], &%{path: &1}),
        criteria: Enum.map(t["criteria"], &%{command: &1["command"], text: &1["text"]}),
        dependencies: [],
        title: t["title"],
        goal: t["goal"],
        context: ""
      }
    end)
  end
end
