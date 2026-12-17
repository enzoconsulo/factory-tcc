defmodule Factory.Gates.ReviewerTest do
  @moduledoc """
  `parse_conformance/1`: reading the conformance verdict from the agent's structured report,
  in the same spirit as `parse_findings/1` (see `test/factory/gates_test.exs`).
  """

  use ExUnit.Case, async: true

  alias Factory.Gates.Reviewer

  describe "explicit format: [conformance] conforming | nonconforming — reason" do
    test "declares nonconforming with a reason" do
      assert {:nonconforming, reason} =
               Reviewer.parse_conformance(
                 "[conformance] nonconforming — implemented something else"
               )

      assert reason == "implemented something else"
    end

    test "declares conforming explicitly" do
      assert Reviewer.parse_conformance("[conformance] conforming") == :conforming
    end

    test "accepts em dash and hyphen as separator, like parse_findings/1" do
      assert {:nonconforming, "with em dash"} =
               Reviewer.parse_conformance("[conformance] nonconforming — with em dash")

      assert {:nonconforming, "with hyphen"} =
               Reviewer.parse_conformance("[conformance] nonconforming - with hyphen")
    end

    test "accepts the hyphenated 'non-conforming'" do
      assert {:nonconforming, "reason"} =
               Reviewer.parse_conformance("[conformance] non-conforming — reason")
    end
  end

  describe "a missing declaration NEVER fails on its own" do
    test "text that does not mention the field returns :conforming" do
      assert Reviewer.parse_conformance("just a summary of what was done, without the field") ==
               :conforming
    end

    test "empty or nil text returns :conforming" do
      assert Reviewer.parse_conformance("") == :conforming
      assert Reviewer.parse_conformance(nil) == :conforming
    end

    test "a nonconforming line with no reason still fails, with a stated reason" do
      assert {:nonconforming, "no reason given"} =
               Reviewer.parse_conformance("[conformance] nonconforming")
    end

    test "surrounding prose is ignored" do
      text = """
      ## summary

      Implemented the requested module, checked the criteria one by one.

      [conformance] conforming
      """

      assert Reviewer.parse_conformance(text) == :conforming
    end
  end

  describe "any [conformance] line is a verdict, read tolerantly (FAB-404.6)" do
    @nonconforming [
      {"[conformance] nonconforming – x", "x"},
      {"[conformance] nonconforming: x", "x"},
      {"[conformance] non conforming — x", "x"},
      {"[conformance] nonconforming", "no reason given"},
      {"**[conformance]** nonconforming — x", "x"},
      {"[conformance] non_conforming, x", "x"},
      {"  1. [conformance] Nonconforming - x", "x"}
    ]

    for {line, reason} <- @nonconforming do
      test "#{inspect(line)} is nonconforming" do
        assert {:nonconforming, unquote(reason)} = Reviewer.parse_conformance(unquote(line))
      end
    end

    test "an unreadable line is never silent: it fails, quoting the raw text, and logs" do
      log =
        ExUnit.CaptureLog.capture_log(fn ->
          assert {:nonconforming, "unreadable conformance line: [conformance] partial"} =
                   Reviewer.parse_conformance("[conformance] partial")
        end)

      assert log =~ "conformance line is unreadable"
    end

    test "a justification after conforming is ignored, and a list marker is allowed" do
      assert Reviewer.parse_conformance("[conformance] conforming — matches the criteria") ==
               :conforming

      assert Reviewer.parse_conformance("- [conformance] conforming") == :conforming
      assert Reviewer.parse_conformance("**[conformance]** conforming") == :conforming
    end

    test "conforming and then a nonconforming line with a medium dash: the last one wins" do
      text = """
      [conformance] conforming
      [conformance] nonconforming – the endpoint returns 200, the criterion asks for 201
      """

      assert {:nonconforming, "the endpoint returns 200, the criterion asks for 201"} =
               Reviewer.parse_conformance(text)
    end

    test "conformance_declared?/1 reads the same lines" do
      assert Reviewer.conformance_declared?("[conformance] conforming — because")
      assert Reviewer.conformance_declared?("[conformance] nonconforming")
      assert Reviewer.conformance_declared?("[conformance] partial")
      refute Reviewer.conformance_declared?("see [conformance] conforming above")
    end
  end

  describe "a negated verdict rejects; the first verdict word on the line decides (FAB-404.6)" do
    @negated [
      {"[conformance] not conforming — x", "x"},
      {"[conformance] NOT conforming: x", "x"},
      {"[conformance] does not conform to the task — x", "x"},
      {"[conformance] doesn't conform", "no reason given"},
      {"[conformance] fails to conform — x", "x"},
      {"[conformance] partially conforming — x", "x"},
      {"[conformance] unconforming", "no reason given"}
    ]

    for {line, reason} <- @negated do
      test "#{inspect(line)} is nonconforming" do
        assert {:nonconforming, unquote(reason)} = Reviewer.parse_conformance(unquote(line))
      end
    end

    @affirmed [
      "[conformance] conforming — nothing nonconforming found",
      "[conformance] conforming — matches the criteria",
      "[conformance] conforming (not a single gap)"
    ]

    for line <- @affirmed do
      test "#{inspect(line)} is conforming" do
        assert Reviewer.parse_conformance(unquote(line)) == :conforming
      end
    end
  end

  describe "several matching lines: the LAST wins" do
    test "the agent may restate its verdict later in the same report" do
      text = """
      [conformance] conforming

      On second thought, part of the request is missing.

      [conformance] nonconforming — part X is missing
      """

      assert {:nonconforming, "part X is missing"} = Reviewer.parse_conformance(text)
    end
  end
end
