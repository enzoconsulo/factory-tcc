defmodule Factory.CanaryTest do
  @moduledoc """
  The canary end to end with the fake provider (no quota): the table comes out, the verdict is
  computed, and the hidden criteria are NOT in the root while the agent works.
  """

  use ExUnit.Case, async: true

  @moduletag :capture_log

  alias Factory.Canary
  alias Factory.Provider.Fake

  # Delegates to the fake, but records the root's listing at the moment the agent is called.
  defmodule SpyProvider do
    @moduledoc false
    @behaviour Factory.Provider

    @impl Factory.Provider
    def family, do: :model_endpoint

    @impl Factory.Provider
    def chat(request, opts) do
      listing = opts |> Keyword.fetch!(:root) |> File.ls!()

      Agent.update(
        opts[:needle],
        &Map.update(&1, :listings, [listing], fn l -> [listing | l] end)
      )

      Fake.chat(request, opts)
    end
  end

  test "n=1: prints the table per criterion, the mean scores and the verdict" do
    {:ok, needle} = Fake.start(script: [Fake.response(), Fake.response()])

    report = Canary.run("node-core", 1, provider: SpyProvider, needle: needle)
    text = Canary.render(report)

    assert text =~ "canary: node-core (n=1 per arm)"
    assert text =~ "package.json declares no dependency at all | WITH 0/1 | WITHOUT 0/1"
    assert text =~ "mean score | WITH 0.00 | WITHOUT 0.00"
    assert text =~ "verdict: keep - tie"
    assert length(report.arms.with.criteria) == 10
  end

  test "the agent receives the entry only in the WITH arm" do
    {:ok, needle} = Fake.start(script: [Fake.response(), Fake.response()])
    Canary.run("node-core", 1, provider: SpyProvider, needle: needle)

    [with_entry, without] =
      needle |> Fake.seen() |> Enum.map(&inspect(&1, printable_limit: :infinity))

    assert with_entry =~ "<knowledge>"
    refute without =~ "<knowledge>"
  end

  test "the hidden criteria are not in the root the agent works in" do
    {:ok, needle} = Fake.start(script: [Fake.response(), Fake.response()])
    Canary.run("node-core", 1, provider: SpyProvider, needle: needle)

    listings = Agent.get(needle, & &1.listings)

    assert length(listings) == 2

    for listing <- listings do
      assert "acceptance" in listing
      refute "_canary" in listing
    end
  end

  defp tmp_dir do
    dir = Path.join(System.tmp_dir!(), "canary-rec-#{System.unique_integer([:positive])}")
    File.mkdir_p!(dir)
    on_exit(fn -> File.rm_rf(dir) end)
    dir
  end

  test "a failed check is recorded with run, criterion, command, exit code and output" do
    dir = tmp_dir()
    {:ok, needle} = Fake.start(script: [Fake.response(), Fake.response()])
    Canary.run("node-core", 1, provider: SpyProvider, needle: needle, invalid_dir: dir)

    for arm <- ~w(with without) do
      text = File.read!(Path.join(dir, "canary-fail-node-core-#{arm}.txt"))
      assert text =~ "=== run 1 ==="
      assert text =~ "criterion: package.json declares no dependency at all"
      assert text =~ "command: "
      assert text =~ ~r/exit code: \d+/
      assert text =~ "--- output ---"
    end
  end

  test "--keep copies each run tree without node_modules and the failure file starts clean" do
    dir = tmp_dir()
    File.write!(Path.join(dir, "canary-fail-node-core-with.txt"), "stale")
    {:ok, needle} = Fake.start(script: [Fake.response(), Fake.response()])

    Canary.run("node-core", 1,
      provider: SpyProvider,
      needle: needle,
      invalid_dir: dir,
      keep: true
    )

    refute File.read!(Path.join(dir, "canary-fail-node-core-with.txt")) =~ "stale"

    for arm <- ~w(with without) do
      tree = Path.join([dir, "canary-keep", "node-core", "#{arm}-1"])
      assert File.dir?(tree), inspect(File.ls(Path.join(dir, "canary-keep")))
      assert File.exists?(Path.join(tree, "package.json"))
      refute File.exists?(Path.join(tree, "node_modules"))
    end
  end

  test "without --keep nothing is kept" do
    dir = tmp_dir()
    {:ok, needle} = Fake.start(script: [Fake.response(), Fake.response()])
    Canary.run("node-core", 1, provider: SpyProvider, needle: needle, invalid_dir: dir)
    refute File.exists?(Path.join(dir, "canary-keep"))
  end

  test "summarize/1 averages the fraction of criteria passed per run" do
    runs = [
      %{outcome: :end_turn, criteria: [{"a", true}, {"b", false}]},
      %{outcome: :end_turn, criteria: [{"a", true}, {"b", true}]}
    ]

    assert %{
             mean_score: 0.75,
             criteria: [%{text: "a", passed: 2, runs: 2}, %{text: "b", passed: 1, runs: 2}]
           } =
             Canary.summarize(runs)
  end

  test "default_dir/1 picks priv/canaries/<entry> when it exists, else node-core (FAB-707.17)" do
    assert Canary.default_dir("a11y-wcag") |> Path.basename() == "a11y-wcag"
    assert Canary.default_dir("playwright-e2e") |> Path.basename() == "playwright-e2e"
    assert Canary.default_dir("an-entry-without-a-seed") |> Path.basename() == "node-core"
  end

  test "run/3 without :dir measures the entry on its own canary" do
    {:ok, needle} = Fake.start(script: [Fake.response(), Fake.response()])
    report = Canary.run("a11y-wcag", 1, provider: SpyProvider, needle: needle)
    assert inspect(report.arms.with.criteria) =~ "aria-describedby"
  end

  test "calibrate/3 runs only the arm WITHOUT the entry, n times" do
    {:ok, needle} = Fake.start(script: [Fake.response(), Fake.response()])

    report = Canary.calibrate("node-core", 2, provider: SpyProvider, needle: needle)

    seen = needle |> Fake.seen() |> Enum.map(&inspect/1)
    assert length(seen) == 2
    refute Enum.any?(seen, &(&1 =~ "<knowledge>"))
    assert length(report.runs) == 2
    assert report.n == 2
  end

  test "render_calibration/1 reports per criterion how many runs passed and what to swap" do
    runs = [
      %{outcome: :end_turn, criteria: [{"always", true}, {"sometimes", true}, {"never", false}]},
      %{outcome: :end_turn, criteria: [{"always", true}, {"sometimes", false}, {"never", false}]},
      %{outcome: :end_turn, criteria: [{"always", true}, {"sometimes", true}, {"never", false}]}
    ]

    summary = Canary.summarize(runs)

    text =
      Canary.render_calibration(%{
        entry: "a11y-wcag",
        n: 3,
        runs: runs,
        criteria: summary.criteria,
        mean_score: summary.mean_score
      })

    assert text =~ "calibration: a11y-wcag (WITHOUT arm only, n=3)"
    assert text =~ "crit always: 3/3 -> swap"
    assert text =~ "crit sometimes: 2/3 -> keep"
    assert text =~ "crit never: 0/3 -> keep"
    assert text =~ "swap 1 of 3 criteria"
  end
end
