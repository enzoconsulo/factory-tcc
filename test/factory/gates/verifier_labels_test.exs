defmodule Factory.Gates.VerifierLabelsTest do
  @moduledoc """
  FAB-404.6 — the checker echoes criterion text from memory; the label match tolerates the
  difference (normalized text, then order when unambiguous) and only then says `:missing_label`.
  """

  use ExUnit.Case, async: true

  alias Factory.Gates.Verifier

  defp no_command(text) do
    %{
      text: text,
      command: nil,
      state: :not_run,
      refusal: :no_command,
      class: nil,
      rerun: false,
      implicit: false,
      output: "",
      mirror: false
    }
  end

  defp level(criterion, level \\ "inspected", passed \\ true) do
    %{"criterion" => criterion, "level" => level, "passed" => passed, "evidence" => "ok"}
  end

  defp judge(results, levels), do: Verifier.judge_generic(results, [%{levels: levels}], "")

  test "a different case and an extra final period still match" do
    verdict =
      judge([no_command("The button opens the modal")], [level("the button opens the modal.")])

    assert verdict.approved
  end

  test "extra spaces and typographic quotes are ignored" do
    verdict =
      judge(
        [no_command("the \"submit\" button   works")],
        [level("The “submit” button works!")]
      )

    assert verdict.approved
  end

  test "two criteria and two paraphrased labels match by order" do
    results = [no_command("first criterion text"), no_command("second criterion text")]

    verdict =
      judge(results, [
        level("1st thing, rephrased: criterion"),
        level("2nd thing, rephrased: text")
      ])

    assert verdict.approved
  end

  test "pairing by order keeps each criterion's own passed flag" do
    results = [no_command("first criterion text"), no_command("second criterion text")]

    verdict =
      judge(results, [level("paraphrase first"), level("paraphrase second", "inspected", false)])

    assert verdict.reason == :criterion_failed
  end

  test "one label for two criteria stays :missing_label" do
    results = [no_command("first criterion text"), no_command("second criterion text")]

    verdict = judge(results, [level("something else entirely")])

    assert verdict.reason == :missing_label
  end

  test "a label that matches one criterion exactly does not get reused for the other" do
    results = [no_command("first criterion text"), no_command("second criterion text")]

    verdict = judge(results, [level("first criterion text")])

    assert verdict.reason == :missing_label
  end

  test "more unowned labels than unlabelled criteria is ambiguous: :missing_label" do
    results = [no_command("first criterion text"), no_command("second criterion text")]

    verdict = judge(results, [level("first criterion text"), level("x"), level("y")])

    assert verdict.reason == :missing_label
  end

  test "a stray rubric item never lends its verdict to the criterion nobody checked" do
    results = [
      no_command("the slide 3 shows the revenue chart"),
      no_command("every slide has presenter notes")
    ]

    verdict =
      judge(results, [
        level("the slide 3 shows the revenue chart"),
        level("Rubric item 2: font size at least 24 pt")
      ])

    assert verdict.reason == :missing_label
  end

  test "a paraphrase that shares a word with its criterion still pairs by order" do
    results = [
      no_command("Slide 3 shows the revenue chart"),
      no_command("Every slide has presenter notes")
    ]

    verdict =
      judge(results, [
        level("revenue chart on slide three"),
        level("presenter notes exist on all slides")
      ])

    assert verdict.approved
  end

  test "the software track reads the agent's failed label with the same tolerance" do
    results = [no_command("The file is generated")]

    verdict =
      Verifier.judge(results, [%{levels: [level("the file is generated.", "inspected", false)]}])

    assert verdict.reason == :criterion_failed
  end
end
