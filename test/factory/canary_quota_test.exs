defmodule Factory.CanaryQuotaTest do
  @moduledoc """
  FAB-707.24: an execution that hits the quota wall does not count. The canary sleeps until the
  announced time (+ margin) and repeats the same execution, so the grade is the one the run would
  have had without the wall; past the budget it aborts instead of grading a partial run.
  """

  use ExUnit.Case, async: true

  @moduletag :capture_log

  alias Factory.Canary
  alias Factory.Canary.QuotaWait
  alias Factory.Provider.Fake
  alias Factory.Quota

  # The wall is what is under test, not the criteria: a canary with none spawns no `node`, and
  # a per-test `invalid_dir` keeps the failure files out of the shared OS tmp dir.
  setup do
    base = Path.join(System.tmp_dir!(), "canary-quota-#{System.unique_integer([:positive])}")
    dir = Path.join(base, "canary")
    File.mkdir_p!(Path.join(dir, "seed"))
    File.mkdir_p!(Path.join(dir, "hidden"))

    File.write!(
      Path.join(dir, "canary.json"),
      Jason.encode!(%{
        "title" => "quota wall",
        "goal" => "nothing",
        "areas" => [],
        "visible" => [],
        "hidden" => []
      })
    )

    on_exit(fn -> File.rm_rf(base) end)
    {:ok, canary: [dir: dir, invalid_dir: Path.join(base, "invalid")]}
  end

  defp sleeper do
    test = self()
    fn ms -> send(test, {:slept, ms}) end
  end

  defp run_with(script, opts, canary) do
    {:ok, needle} = Fake.start(script: script)

    fn ->
      Canary.run(
        "node-core",
        1,
        [provider: Fake, needle: needle, sleep: sleeper()] ++ canary ++ opts
      )
    end
  end

  test "a wall on the first execution: sleeps until reopens_at + margin, repeats, same grade", %{
    canary: canary
  } do
    baseline =
      Canary.run(
        "node-core",
        1,
        [provider: Fake, needle: elem(Fake.start(script: [Fake.response(), Fake.response()]), 1)] ++
          canary
      )

    reopens_at = DateTime.add(DateTime.utc_now(), 3600, :second)

    report =
      run_with([{:error, {:quota, reopens_at}}, Fake.response(), Fake.response()], [], canary).()

    assert report == baseline
    assert_received {:slept, ms}
    expected = 3_600_000 + Quota.margin()
    assert_in_delta ms, expected, 30_000
    refute_received {:slept, _}
  end

  test "an unreadable reopening time uses the exponential backoff, growing per wait", %{
    canary: canary
  } do
    report =
      run_with(
        [{:error, {:quota, nil}}, {:error, {:quota, nil}}, Fake.response(), Fake.response()],
        [],
        canary
      ).()

    assert report.n == 1
    assert_received {:slept, 60_000}
    assert_received {:slept, 120_000}
  end

  test "calibrate repeats the execution that hit the wall too", %{canary: canary} do
    {:ok, needle} = Fake.start(script: [{:error, {:quota, nil}}, Fake.response()])

    report =
      Canary.calibrate(
        "node-core",
        1,
        [provider: Fake, needle: needle, sleep: sleeper()] ++ canary
      )

    assert length(report.runs) == 1
    assert_received {:slept, 60_000}
  end

  test "past the wait limit it aborts with a clear error, never a partial grade", %{
    canary: canary
  } do
    script = List.duplicate({:error, {:quota, nil}}, 5)

    assert_raise QuotaWait.Exhausted, ~r/hit again after 2 waits/, fn ->
      run_with(script, [max_waits: 2], canary).()
    end

    assert_received {:slept, _}
    assert_received {:slept, _}
    refute_received {:slept, _}
  end

  test "past the total waiting time it aborts before sleeping", %{canary: canary} do
    reopens_at = DateTime.add(DateTime.utc_now(), 2 * 3600, :second)

    assert_raise QuotaWait.Exhausted, ~r/in total/, fn ->
      run_with([{:error, {:quota, reopens_at}}], [max_wait_ms: :timer.hours(1)], canary).()
    end

    refute_received {:slept, _}
  end
end
