defmodule Mix.Tasks.Factory.SyntaxTest do
  @moduledoc """
  Proves that `mix factory.syntax` checks syntax WITHOUT running the file: a valid file exits
  0 with a confirmation; an invalid one exits non-zero citing the failure (file/line), with
  no raw stacktrace.
  """

  use ExUnit.Case, async: true

  import ExUnit.CaptureIO

  alias Mix.Tasks.Factory.Syntax

  defp fixture(content) do
    path =
      Path.join(System.tmp_dir!(), "factory-syntax-#{System.unique_integer([:positive])}.exs")

    File.write!(path, content)
    on_exit(fn -> File.rm(path) end)
    path
  end

  describe "a syntactically valid file" do
    test "exits without raising and confirms the path" do
      path = fixture("defmodule Foo, do: :ok\n")

      output = capture_io(fn -> Syntax.run([path]) end)

      assert output =~ "valid syntax"
      assert output =~ path
    end

    # A real probe must parse without running: running it would spend real `claude` quota.
    test "the real probe priv/probes/confinement_cli.exs parses without being run" do
      output = capture_io(fn -> Syntax.run(["priv/probes/confinement_cli.exs"]) end)

      assert output =~ "valid syntax"
    end
  end

  describe "a file with a deliberate syntax error" do
    test "exits non-zero and the message cites the failure, without a raw stacktrace" do
      path = fixture("defmodule Foo do\n  def bar(x) do\n    x +\n  end\nend\n")

      {reason, output} =
        with_io(:stderr, fn -> catch_exit(Syntax.run([path])) end)

      assert reason == {:shutdown, 1}
      # Windows normalizes drive letters and slashes when reporting the location, so compare
      # by file name.
      assert output =~ Path.basename(path)
      refute output =~ "** (SyntaxError)", "raw stacktrace instead of the formatted message"
      refute output =~ "** (TokenMissingError)", "raw stacktrace instead of the formatted message"
      refute output =~ "lib/elixir", "must not cite the parser's OWN source"
    end
  end

  describe "a missing file" do
    test "exits non-zero without a raw exception" do
      {reason, output} =
        with_io(:stderr, fn -> catch_exit(Syntax.run(["does/not/exist/file.exs"])) end)

      assert reason == {:shutdown, 1}
      assert output =~ "does/not/exist/file.exs"
    end
  end

  describe "invalid arguments" do
    test "without exactly one path, raises Mix.Error" do
      assert_raise Mix.Error, fn -> Syntax.run([]) end
      assert_raise Mix.Error, fn -> Syntax.run(["a.exs", "b.exs"]) end
    end
  end
end
