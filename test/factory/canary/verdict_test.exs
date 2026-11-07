defmodule Factory.Canary.VerdictTest do
  @moduledoc "The D-036 rule, pure: retire only when the score drops AND no criterion gained 30%; a tie keeps."

  use ExUnit.Case, async: true

  alias Factory.Canary.Verdict

  defp arm(score, criteria) do
    %{
      mean_score: score,
      criteria:
        Enum.map(criteria, fn {text, passed, runs} ->
          %{text: text, passed: passed, runs: runs}
        end)
    }
  end

  test "a tie in score and in every criterion keeps the entry" do
    same = arm(0.5, [{"a", 5, 10}, {"b", 5, 10}])

    assert {:keep, reason} = Verdict.decide(same, same)
    assert reason =~ "tie"
  end

  test "a lower score without a 30% criterion retires the entry" do
    assert {:retire, reason} =
             Verdict.decide(arm(0.4, [{"a", 4, 10}]), arm(0.6, [{"a", 6, 10}]))

    assert reason =~ "worse with the entry"
  end

  test "a higher mean score keeps the entry, citing both scores" do
    assert {:keep, reason} =
             Verdict.decide(arm(0.80, [{"a", 8, 10}]), arm(0.75, [{"a", 8, 10}]))

    assert reason =~ "WITH 0.80 x WITHOUT 0.75"
  end

  test "a criterion that gained 3 of 10 runs keeps the entry even with a lower score" do
    with_entry = arm(0.40, [{"a", 3, 10}, {"b", 5, 10}])
    without = arm(0.50, [{"a", 0, 10}, {"b", 10, 10}])

    assert {:keep, reason} = Verdict.decide(with_entry, without)
    assert reason =~ "a (WITH 3/10 x WITHOUT 0/10)"
  end

  test "a gain of 2 of 10 runs is not enough to offset a lower score" do
    assert {:retire, _} =
             Verdict.decide(arm(0.3, [{"a", 2, 10}]), arm(0.4, [{"a", 0, 10}]))
  end

  test "the threshold is exact: 7/10 against 4/10 is a 30% gain, with no float rounding" do
    assert {:keep, _} = Verdict.decide(arm(0.7, [{"a", 7, 10}]), arm(0.7, [{"a", 4, 10}]))
  end

  test "cites the criterion with the largest gain" do
    with_entry = arm(0.5, [{"a", 4, 10}, {"b", 9, 10}])
    without = arm(0.5, [{"a", 0, 10}, {"b", 2, 10}])

    assert {:keep, reason} = Verdict.decide(with_entry, without)
    assert reason =~ "b (WITH 9/10 x WITHOUT 2/10)"
  end

  test "a criterion missing in an arm counts as zero there" do
    assert {:keep, _} = Verdict.decide(arm(0.3, [{"a", 4, 10}]), arm(0.3, []))
    assert {:retire, _} = Verdict.decide(arm(0.2, []), arm(0.3, [{"a", 4, 10}]))
  end
end
