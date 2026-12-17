defmodule Factory.Canary.Verdict do
  @moduledoc """
  The `remove-when` rule of an A/B canary run (D-036), pure: no I/O, no database.

  An arm is `%{mean_score: float, criteria: [%{text: String.t(), passed: integer, runs: integer}]}`
  (what `Factory.Canary.summarize/1` produces). `decide/2` answers `{:retire, reason}` ONLY when
  the entry HURTS: the mean score WITH it is lower than WITHOUT it AND no criterion gained 30% or
  more of the runs (passed WITH minus passed WITHOUT, as a fraction of the runs). A tie keeps the
  entry: it costs a few hundred tokens and may help where the canary does not look (FAB-707.17,
  lote 2). Otherwise `{:keep, reason}`, naming the criterion with the largest gain, the two
  scores, or the tie.

  The gain is compared with integers (no float rounding at exactly 30%).
  """

  @type arm :: %{mean_score: float(), criteria: [map()]}

  @spec decide(arm(), arm()) :: {:keep | :retire, String.t()}
  def decide(with_arm, without_arm) do
    cond do
      best = best_criterion_gain(with_arm, without_arm) ->
        {:keep, "criterion gained 30% or more: #{describe(best)}"}

      with_arm.mean_score > without_arm.mean_score ->
        {:keep,
         "mean score is higher with the entry: WITH #{format(with_arm.mean_score)} x " <>
           "WITHOUT #{format(without_arm.mean_score)}"}

      with_arm.mean_score == without_arm.mean_score ->
        {:keep,
         "tie, kept (no measured gain, no harm): mean score WITH #{format(with_arm.mean_score)} x " <>
           "WITHOUT #{format(without_arm.mean_score)}"}

      true ->
        {:retire,
         "worse with the entry: mean score WITH #{format(with_arm.mean_score)} x " <>
           "WITHOUT #{format(without_arm.mean_score)}, and no criterion gained 30%"}
    end
  end

  defp best_criterion_gain(with_arm, without_arm) do
    (with_arm.criteria ++ without_arm.criteria)
    |> Enum.map(& &1.text)
    |> Enum.uniq()
    |> Enum.map(&compare(&1, with_arm, without_arm))
    |> Enum.filter(fn %{num: num, den: den} -> num * 10 >= 3 * den end)
    |> Enum.max_by(fn %{num: num, den: den} -> num / den end, fn -> nil end)
  end

  # gain = w.passed/w.runs - s.passed/s.runs, kept as the fraction num/den. A criterion absent
  # from an arm counts 0 passed of 0 runs there.
  defp compare(text, with_arm, without_arm) do
    w = counts(with_arm, text)
    s = counts(without_arm, text)

    {num, den} = gain(w, s)
    %{text: text, with: w, without: s, num: num, den: den}
  end

  defp gain(%{runs: 0}, _s), do: {0, 1}
  defp gain(w, %{runs: 0}), do: {w.passed, w.runs}
  defp gain(w, s), do: {w.passed * s.runs - s.passed * w.runs, w.runs * s.runs}

  defp counts(arm, text) do
    case Enum.find(arm.criteria, &(&1.text == text)) do
      nil -> %{passed: 0, runs: 0}
      found -> Map.take(found, [:passed, :runs])
    end
  end

  defp describe(%{text: text, with: w, without: s}) do
    "#{text} (WITH #{w.passed}/#{w.runs} x WITHOUT #{s.passed}/#{s.runs})"
  end

  defp format(score), do: :erlang.float_to_binary(score * 1.0, decimals: 2)
end
