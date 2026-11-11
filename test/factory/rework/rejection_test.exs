defmodule Factory.Rework.RejectionTest do
  @moduledoc """
  The `<last-rejection>` block the rework builder reads (FAB-405.5): what the gate that
  rejected the task wrote, bounded so a huge report cannot swallow the builder's context.
  """

  use ExUnit.Case, async: true

  alias Factory.Criteria
  alias Factory.Rework.Rejection

  defp failed_result(text, command, output) do
    %{
      text: text,
      command: command,
      state: :failed,
      refusal: nil,
      class: :delivery,
      rerun: false,
      implicit: false,
      output: output,
      exit_status: 1,
      mirror: false
    }
  end

  describe "block/3 — commit" do
    test "keeps only the refusal line and the fixed sentence" do
      report =
        "## summary\nDid things\n\ncommit refused: changes outside the task's areas: package.json\n\n## notes\nunrelated NOISE-LINE"

      block = Rejection.block(:commit, 2, report)

      assert String.starts_with?(block, ~s(<last-rejection gate="commit" cycle="2">))
      assert block =~ "commit refused: changes outside the task's areas: package.json"
      assert block =~ "Only the task's areas may change"
      assert block =~ "report a `blocker`"
      refute block =~ "NOISE-LINE"
      refute block =~ "Did things"
    end
  end

  describe "block/3 — verifier" do
    test "carries the gate, the cycle, the command and the output of each failed criterion" do
      report =
        Criteria.report([failed_result("it sorts", "mix test t.exs", "1) test sorts FAILED")])

      block = Rejection.block(:verifier, 2, report)

      assert String.starts_with?(block, ~s(<last-rejection gate="verifier" cycle="2">))
      assert String.ends_with?(block, "</last-rejection>")
      assert block =~ "it sorts"
      assert block =~ "mix test t.exs"
      assert block =~ "1) test sorts FAILED"
    end

    test "a 50 KB report fits in about 6 KB and keeps the TAIL of every criterion" do
      results =
        for n <- 1..3 do
          failed_result(
            "criterion #{n}",
            "mix test t#{n}.exs",
            String.duplicate("noise ", 3_000) <> "THE-REAL-FAILURE-#{n}"
          )
        end

      report = Criteria.report(results)
      assert byte_size(report) > 50_000

      block = Rejection.block(:verifier, 1, report)

      assert byte_size(block) <= 6_300
      for n <- 1..3, do: assert(block =~ "THE-REAL-FAILURE-#{n}")
      assert block =~ "cut"
    end

    test "many failed criteria still fit, saying how many were left out" do
      results =
        for n <- 1..60,
            do: failed_result("c#{n}", "mix test t#{n}.exs", String.duplicate("boom ", 50))

      block = Rejection.block(:verifier, 1, Criteria.report(results))

      assert byte_size(block) <= 6_300
      assert block =~ "omitted"
    end

    test "a verifier report with no failed criterion falls back to the report itself" do
      block = Rejection.block(:verifier, 1, "Role verifier: missing label for X")

      assert block =~ "missing label for X"
    end
  end

  describe "block/3 — reviewer" do
    test "brings the findings whole" do
      report = "[high] lib/a.ex:10 — off by one\n[low] lib/b.ex:2 — naming"

      block = Rejection.block(:reviewer, 3, report)

      assert block =~ ~s(gate="reviewer" cycle="3")
      assert block =~ "[high] lib/a.ex:10 — off by one"
      assert block =~ "[low] lib/b.ex:2 — naming"
    end
  end

  test "no report, no block" do
    assert Rejection.block(:verifier, 1, nil) == nil
    assert Rejection.block(:reviewer, 1, "  ") == nil
  end
end
