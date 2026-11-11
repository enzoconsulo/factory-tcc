defmodule Factory.Gates.ReviewerFormatsTest do
  @moduledoc """
  FAB-404.6 — the finding parser reads the formats a reviewer really writes, and never drops in
  silence a line that carries a known severity (a dropped `[high]` is a false approval).
  """

  use ExUnit.Case, async: true

  import ExUnit.CaptureLog

  alias Factory.Gates.Reviewer

  describe "parse_findings/1 — formats" do
    for {line, severity, file, number, problem} <- [
          {"[high] lib/a.ex:12-18 — range", :high, "lib/a.ex", 12, "range"},
          {"[high] a.ex:12:5 — column", :high, "a.ex", 12, "column"},
          {"**[high]** a.ex:3 — bold", :high, "a.ex", 3, "bold"},
          {"1. [medium] a.ex — numbered", :medium, "a.ex", nil, "numbered"},
          {"- [low] a.ex:9 - hyphen and bullet", :low, "a.ex", 9, "hyphen and bullet"},
          {"[critical] `lib/a b.ex`:4 — quoted path with a space", :critical, "lib/a b.ex", 4,
           "quoted path with a space"},
          {"[high] `lib/a.ex:7` — line inside the quotes", :high, "lib/a.ex", 7,
           "line inside the quotes"},
          {"[HIGH] a.ex:1 — upper case", :high, "a.ex", 1, "upper case"},
          {"[high] lib/a.ex:42 — the canonical line", :high, "lib/a.ex", 42, "the canonical line"}
        ],
        true do
      @line line
      @expected %{severity: severity, file: file, line: number, problem: problem}

      test "reads: #{line}" do
        assert [@expected] == Reviewer.parse_findings(@line)
      end
    end

    test "a severity-marked line that fits nothing becomes a finding with the raw text" do
      log =
        capture_log(fn ->
          assert [finding] = Reviewer.parse_findings("[high] this has no file at all")

          assert finding.severity == :high
          assert finding.problem == "this has no file at all"
          assert finding.file == ""
          assert finding.line == nil
        end)

      assert log =~ "did not fit"
    end

    test "the raw finding still counts as a defect and survives format/1 -> parse_findings/1" do
      [finding] =
        capture_log_value(fn -> Reviewer.parse_findings("**[medium]** no path here") end)

      refute Reviewer.judge(:conforming, [finding]).approved
      assert Reviewer.format(finding) == "[medium] no path here"

      assert [%{severity: :medium}] =
               capture_log_value(fn -> Reviewer.parse_findings(Reviewer.format(finding)) end)
    end

    test "lines without a severity mark stay ignored" do
      text = """
      I looked at the diff and found nothing wrong with [conformance] either.
      [conformance] conforming
      No high findings.
      """

      assert Reviewer.parse_findings(text) == []
    end
  end

  describe "conformance_declared?/1" do
    test "true for either declaration, false for prose" do
      assert Reviewer.conformance_declared?("x\n[conformance] conforming")
      assert Reviewer.conformance_declared?("[conformance] nonconforming — missing X")
      refute Reviewer.conformance_declared?("done")
      refute Reviewer.conformance_declared?(nil)
      assert Reviewer.conformance_declared?("[conformance] nonconforming")
    end
  end

  defp capture_log_value(fun) do
    parent = self()
    capture_log(fn -> send(parent, {:value, fun.()}) end)

    receive do
      {:value, value} -> value
    end
  end
end
