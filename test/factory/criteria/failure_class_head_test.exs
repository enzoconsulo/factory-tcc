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
end
