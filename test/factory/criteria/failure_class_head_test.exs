defmodule Factory.Criteria.FailureClassHeadTest do
  @moduledoc """
  FAB-404.6 — tool-error phrases only count at the head of a short output and on a non-zero
  exit. A suite that fails and prints "unknown option" inside a test name is the delivery's.
  """

  use ExUnit.Case, async: true

  alias Factory.Criteria.FailureClass

  defp context(attrs) do
    Map.merge(
      %{
        argv: ["mix", "test"],
        output: "",
        code: 1,
        timed_out: false,
        exists_on_disk: fn _path -> false end
      },
      Map.new(attrs)
    )
  end

  defp long_output(line_30) do
    Enum.map_join(1..40, "\n", fn
      30 -> line_30
      n -> "line #{n}: ordinary suite output"
    end)
  end

  test "a 40-line failing suite with 'unknown option' on line 30 is :delivery" do
    output = long_output("  1) test rejects unknown option --x (CliTest)")

    assert FailureClass.classify(context(output: output, code: 1)) == :delivery
  end

  test "the same for 'command not found' and 'Missing script' deep in the output" do
    for phrase <- ["sh: foo: command not found", "error: Missing script: build"] do
      assert FailureClass.classify(context(output: long_output(phrase))) == :delivery,
             phrase
    end
  end

  test "a 2-line tool error with a non-zero code stays :broken_tool" do
    ctx = context(output: "error: unknown option '--x'\nusage: tool [options]", code: 2)

    assert FailureClass.classify(ctx) == :broken_tool
  end

  test "blank lines do not push the phrase out of the head" do
    ctx = context(output: "\n\n\nerror: unknown option '--x'\n", code: 2)

    assert FailureClass.classify(ctx) == :broken_tool
  end

  test "the same short tool error with exit 0 is not a tool failure" do
    ctx = context(output: "error: unknown option '--x'", code: 0)

    assert FailureClass.classify(ctx) == :delivery
  end

  describe "resource-exhaustion words only count at the tail (FAB-404.6)" do
    test "ECONNRESET in a test name in the middle of a 40-line failing suite is :delivery" do
      output =
        Enum.map_join(1..40, "\n", fn
          20 -> "  ✕ retries on ECONNRESET (12 ms)"
          40 -> "Tests: 1 failed, 39 passed"
          n -> "line #{n}: ordinary suite output"
        end)

      assert FailureClass.classify(context(output: output)) == :delivery
    end

    test "an out-of-memory crash at the end of a long output is :environment" do
      output =
        Enum.map_join(1..40, "\n", fn
          40 ->
            "FATAL ERROR: Reached heap limit Allocation failed - JavaScript heap out of memory"

          n ->
            "line #{n}: ordinary suite output"
        end)

      assert FailureClass.classify(context(output: output, code: 134)) == :environment
    end

    test "a short output carrying the signal stays :environment" do
      ctx = context(output: "Error: listen EADDRINUSE: address already in use :::3000
")

      assert FailureClass.classify(ctx) == :environment
    end

    test "a Jest suite left hanging is the delivery's, even on timeout" do
      output = "Jest did not exit one second after the test run has completed.
"

      assert FailureClass.classify(context(output: output, code: nil, timed_out: true)) ==
               :delivery
    end

    test "--detectOpenHandles advice is the delivery's too" do
      output = "Try running with --detectOpenHandles to find leaks.
"

      assert FailureClass.classify(context(output: output, code: nil, timed_out: true)) ==
               :delivery
    end

    test "a plain timeout stays :environment" do
      assert FailureClass.classify(context(output: "", code: nil, timed_out: true)) ==
               :environment
    end
  end

  describe "a system error in the runtime's format counts on any line (FAB-404.6)" do
    # What Jest prints when a test hits a port someone else holds: the error is on line 2 and
    # the last five non-empty lines are the run summary.
    defp jest_failure(error_line) do
      Enum.join(
        [
          "● server › listens on the configured port",
          error_line,
          "    at Server.setupListenHandle [as _listen2] (node:net:1872:16)",
          "Test Suites: 1 failed, 1 total",
          "Tests:       1 failed, 3 passed, 4 total",
          "Snapshots:   0 total",
          "Time:        2.1 s",
          "Ran all test suites."
        ],
        "\n"
      )
    end

    test "EADDRINUSE above Jest's five-line summary is :environment" do
      output = jest_failure("  listen EADDRINUSE: address already in use :::3000")

      assert FailureClass.classify(context(output: output)) == :environment
    end

    test "an EPERM error in Node's format in the middle is :environment" do
      output =
        jest_failure("  Error: EPERM: operation not permitted, unlink 'C:\\x\\db.sqlite'")

      assert FailureClass.classify(context(output: output)) == :environment
    end

    test "Node's error object fields count too" do
      output = jest_failure("    code: 'ECONNRESET',")

      assert FailureClass.classify(context(output: output)) == :environment
    end

    test "the bare word in a test name in the middle is still :delivery" do
      output =
        Enum.map_join(1..40, "\n", fn
          20 -> "  ✕ retries on ECONNRESET (12 ms)"
          n -> "line #{n}: ordinary suite output"
        end)

      assert FailureClass.classify(context(output: output)) == :delivery
    end

    test "heap exhaustion only counts at the tail" do
      heap = "  ✕ survives JavaScript heap out of memory (3 ms)"

      middle =
        Enum.map_join(1..40, "\n", fn
          20 -> heap
          n -> "line #{n}: ordinary suite output"
        end)

      last =
        Enum.map_join(1..40, "\n", fn
          40 -> heap
          n -> "line #{n}: ordinary suite output"
        end)

      assert FailureClass.classify(context(output: middle)) == :delivery
      assert FailureClass.classify(context(output: last)) == :environment
    end
  end
end
