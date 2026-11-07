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
      "areas" => ["lib/part_#{id}.ex"],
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
        script: [
          Fake.response(blocks: [%{type: :text, text: "no json"}]),
          Fake.response(blocks: [%{type: :text, text: "no json"}])
        ]
      )

    {report, _} =
      {Canary.run("node-core", 1,
         dir: @dir,
         needle: needle,
         catalog: "priv/specialists",
         invalid_dir: dir
       ), needle}

    assert report.arms.with.mean_score == 0.0
  end

  test "an invalid plan dumps the raw answer and the reason, and prints the path" do
    dir = Path.expand("canary-dump-#{System.unique_integer([:positive])}", System.tmp_dir!())
    on_exit(fn -> File.rm_rf(dir) end)
    bad = Fake.response(blocks: [%{type: :text, text: "```json
{not json
```"}])

    {:ok, needle} = Fake.start(script: [bad, bad])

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

  test "a provider error (no answer at all) is dumped too, with the full reason" do
    dir = Path.expand("canary-dump-#{System.unique_integer([:positive])}", System.tmp_dir!())
    on_exit(fn -> File.rm_rf(dir) end)
    {:ok, needle} = Fake.start(script: [])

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
