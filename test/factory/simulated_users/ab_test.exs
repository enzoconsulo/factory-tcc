defmodule Factory.SimulatedUsers.AbTest do
  @moduledoc """
  Ranking two variants (FAB-705.4, layer b): pairs matched by profile, a paired bootstrap
  interval with an explicit seed, small differences are a tie, a winner needs every model
  (and at least two) and must not be worse for the accessibility group.
  """

  use ExUnit.Case, async: true

  alias Factory.SimulatedUsers.Ab

  # `spec` is a list of {count, a_completed?, b_completed?, accessibility}.
  defp pairs(spec) do
    rows =
      spec
      |> Enum.flat_map(fn {count, a, b, access} -> List.duplicate({a, b, access}, count) end)
      |> Enum.with_index(1)

    a = for {{done, _b, access}, i} <- rows, do: row(i, done, access, "a")
    b = for {{_a, done, access}, i} <- rows, do: row(i, done, access, "b")
    {a, b}
  end

  defp row(i, completed?, access, variant) do
    %{
      profile_id: "u" <> String.pad_leading("#{i}", 2, "0"),
      accessibility: access,
      variant: variant,
      completed?: completed?
    }
  end

  # 40 pairs, A − B = 16/40 = 0.40.
  defp strong,
    do: pairs([{16, true, false, :none}, {14, true, true, :none}, {10, false, false, :none}])

  # 40 pairs, A − B = 6/40 = 0.15.
  defp weak, do: pairs([{6, true, false, :none}, {34, false, false, :none}])

  @opts [seed: 42, resamples: 2000]

  test "a difference of 0.15 is a tie" do
    assert {:ok, ab} = Ab.compare(%{"haiku-4.5" => weak(), "other" => weak()}, @opts)
    assert %{decision: :tie, actionable?: false, disagreement?: false} = ab
    assert_in_delta ab.per_model["haiku-4.5"].diff, 0.15, 1.0e-9
    assert ab.per_model["haiku-4.5"].verdict == :tie
  end

  test "0.40 in both models is an actionable winner" do
    assert {:ok, ab} = Ab.compare(%{"haiku-4.5" => strong(), "other" => strong()}, @opts)
    assert %{decision: :a, actionable?: true, disagreement?: false} = ab

    %{diff: diff, ci: {lo, hi}, verdict: :a} = ab.per_model["other"]
    assert_in_delta diff, 0.40, 1.0e-9
    assert lo > 0 and lo < diff and hi > diff
  end

  test "0.40 in a single model only leans, not actionable" do
    assert {:ok, %{decision: {:leaning, :a}, actionable?: false}} =
             Ab.compare(%{"haiku-4.5" => strong()}, @opts)
  end

  test "models that disagree are a tie with disagreement?" do
    assert {:ok, %{decision: :tie, actionable?: false, disagreement?: true}} =
             Ab.compare(%{"haiku-4.5" => strong(), "other" => weak()}, @opts)
  end

  test "a winner that is worse for the accessibility group is not a winner" do
    worse_for_access =
      pairs([
        {21, true, false, :none},
        {14, true, true, :none},
        {5, false, true, :keyboard}
      ])

    assert {:ok, ab} =
             Ab.compare(%{"haiku-4.5" => worse_for_access, "other" => worse_for_access}, @opts)

    assert ab.per_model["haiku-4.5"].verdict == :a
    assert ab.per_model["haiku-4.5"].accessibility_diff < 0
    assert ab.decision != :a
    refute ab.actionable?
    assert ab.accessibility_against?
  end

  test "lists not matched by profile are {:error, :unpaired}" do
    {a, b} = strong()
    assert {:error, :unpaired} = Ab.compare(%{"haiku-4.5" => {a, tl(b)}}, @opts)

    renamed = [%{hd(b) | profile_id: "zz"} | tl(b)]
    assert {:error, :unpaired} = Ab.compare(%{"haiku-4.5" => {a, renamed}}, @opts)
  end

  test "the same seed gives the same interval" do
    by_model = %{"haiku-4.5" => strong()}
    {:ok, one} = Ab.compare(by_model, @opts)
    {:ok, two} = Ab.compare(by_model, @opts)
    assert one.per_model["haiku-4.5"].ci == two.per_model["haiku-4.5"].ci
  end
end
