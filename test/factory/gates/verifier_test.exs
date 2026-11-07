defmodule Factory.Gates.VerifierTest do
  @moduledoc """
  `judge/1` (software track) and `judge_generic/3` (generic track): the gate that closes from
  the `levels` the checker reports. Pure, no database.
  """

  use ExUnit.Case, async: true

  alias Factory.Gates.Verifier
  alias Factory.Tools.ReportResult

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

  defp executed(text, state) do
    %{
      text: text,
      command: "mix test",
      state: state,
      refusal: nil,
      class: nil,
      rerun: false,
      implicit: false,
      output: "",
      mirror: false
    }
  end

  defp inconclusive(text) do
    %{
      text: text,
      command: "mix test",
      state: :inconclusive,
      refusal: nil,
      class: :broken_tool,
      rerun: false,
      implicit: false,
      output: "",
      mirror: false
    }
  end

  defp refused(text) do
    %{
      text: text,
      command: "rm -rf /",
      state: :not_run,
      refusal: :binary_not_allowed,
      class: nil,
      rerun: false,
      implicit: false,
      output: "",
      mirror: false
    }
  end

  defp report(levels), do: %{levels: levels}

  defp level(criterion, level, passed, evidence \\ "ok") do
    %{"criterion" => criterion, "level" => level, "passed" => passed, "evidence" => evidence}
  end

  describe "judge_generic/3 — the four outcomes" do
    test "a command-less criterion with no levels item does not approve: :missing_label" do
      results = [no_command("the button exists")]

      verdict = Verifier.judge_generic(results, [], "")

      refute verdict.approved
      assert verdict.reason == :missing_label
    end

    test "a judged item with no ## Rubric in the task text fails with :missing_rubric" do
      results = [no_command("the screen follows the layout")]
      reports = [report([level("the screen follows the layout", "judged", true)])]

      verdict = Verifier.judge_generic(results, reports, "no rubric section at all")

      refute verdict.approved
      assert verdict.reason == :missing_rubric
    end

    test "an inspected item with passed: false fails with :criterion_failed" do
      results = [no_command("the file was generated")]
      reports = [report([level("the file was generated", "inspected", false, "file missing")])]

      verdict = Verifier.judge_generic(results, reports, "")

      refute verdict.approved
      assert verdict.reason == :criterion_failed
    end

    test "everything labelled and passing (one judged with a rubric) approves" do
      results = [
        no_command("the screen opens without error"),
        no_command("the text follows the rubric")
      ]

      reports = [
        report([
          level("the screen opens without error", "inspected", true, "opened, saw no error"),
          level("the text follows the rubric", "judged", true, "meets both items")
        ])
      ]

      task_text = "## Rubric\n- item one\n- item two\n"

      verdict = Verifier.judge_generic(results, reports, task_text)

      assert verdict.approved
      assert verdict.reason == :approved
      assert verdict.report =~ "Proof levels:"
    end
  end

  describe "judge_generic/3 — criterion with a command" do
    test "keeps the machine's level, even if the agent does not label it" do
      results = [executed("mix test passes", :passed)]

      verdict = Verifier.judge_generic(results, [], "")

      assert verdict.approved
      assert verdict.reason == :approved
    end

    test "a failed command fails even with the rest labelled and passing" do
      results = [
        executed("mix test passes", :failed),
        no_command("the screen opens")
      ]

      reports = [report([level("the screen opens", "inspected", true)])]

      verdict = Verifier.judge_generic(results, reports, "")

      refute verdict.approved
      assert verdict.reason == :criterion_failed
    end

    test "an :inconclusive command does not approve, even with the rest labelled and passing" do
      results = [
        inconclusive("mix test passes"),
        no_command("the screen opens")
      ]

      reports = [report([level("the screen opens", "inspected", true)])]

      verdict = Verifier.judge_generic(results, reports, "")

      refute verdict.approved
      assert verdict.reason == :no_proof
    end

    test "a command refused by the allowlist does not approve, even with the rest passing" do
      results = [
        refused("dangerous command"),
        no_command("the screen opens")
      ]

      reports = [report([level("the screen opens", "inspected", true)])]

      verdict = Verifier.judge_generic(results, reports, "")

      refute verdict.approved
      assert verdict.reason == :criterion_unrunnable
    end
  end

  describe "ReportResult.split/1 — regression with the new field" do
    test "accepts levels without a warning" do
      {accepted, warnings} =
        ReportResult.split(%{
          summary: "checked the screen",
          levels: [level("the screen opens", "inspected", true)]
        })

      assert accepted.levels == [level("the screen opens", "inspected", true)]
      assert warnings == []
    end

    test "still drops status and attempts, with a warning" do
      {accepted, warnings} =
        ReportResult.split(%{
          levels: [level("the screen opens", "inspected", true)],
          status: "done",
          attempts: 1
        })

      assert Map.has_key?(accepted, :levels)
      refute Map.has_key?(accepted, :status)
      refute Map.has_key?(accepted, :attempts)
      assert length(warnings) == 2
      assert Enum.any?(warnings, &(&1 =~ "status"))
      assert Enum.any?(warnings, &(&1 =~ "attempts"))
    end
  end

  describe "judge/1 — software track regression" do
    test "approves when no criterion failed and none is inconclusive" do
      results = [executed("mix test passes", :passed), no_command("any judgement")]

      verdict = Verifier.judge(results)

      assert verdict.approved
      assert verdict.reason == :approved
      assert verdict.results == results
    end

    test "fails when a criterion with a command failed" do
      results = [executed("mix test passes", :failed)]

      verdict = Verifier.judge(results)

      refute verdict.approved
      assert verdict.reason == :criterion_failed
    end

    test "does not approve with an inconclusive pending: :no_proof" do
      results = [
        %{inconclusive("mix test passes") | class: :environment}
      ]

      verdict = Verifier.judge(results)

      refute verdict.approved
      assert verdict.reason == :no_proof
    end
  end
end
