defmodule Factory.GenericDoctrineTest do
  @moduledoc """
  The generic track's doctrines live in `priv/doctrine/generic/`, one per role, named as
  `Factory.Tracks.agent(:generic, role)` returns, and carry the markers the gates read.
  """

  use ExUnit.Case, async: true

  alias Factory.Queue.Worker
  alias Factory.Tracks

  @root :factory |> Application.app_dir("priv") |> Path.join("doctrine/generic")

  defp read!(file), do: File.read!(Path.join(@root, "#{file}.md"))

  for role <- Worker.roles() do
    @role role
    @doctrine_file Tracks.agent(:generic, role)

    test "#{@doctrine_file}.md exists, named by Tracks.agent(:generic, #{@role})" do
      assert File.regular?(Path.join(@root, "#{@doctrine_file}.md"))
    end

    test "#{@doctrine_file}.md names report_result as the reporting channel" do
      assert read!(@doctrine_file) =~ "report_result"
    end
  end

  test "planner.md exists and names report_result as the blocker channel" do
    assert read!("planner") =~ "report_result"
  end

  describe "generic/checker.md — the proof ladder" do
    setup do
      {:ok, text: read!("checker")}
    end

    test "names the three rungs", %{text: text} do
      assert text =~ "[executed]"
      assert text =~ "[inspected]"
      assert text =~ "[judged]"
    end

    test "names the Proof levels section", %{text: text} do
      assert text =~ "Proof levels:"
    end

    test "requires ## Rubric for the judged level", %{text: text} do
      assert text =~ "## Rubric"
    end

    test "describes the levels field contract", %{text: text} do
      assert text =~ "levels"
    end
  end

  # R-Z40 (FAB-707.23): both reviewers know what `<diff commits="0">` means.
  describe "both reviewer doctrines — the commits=\"0\" rule" do
    test "say that no change alone is not nonconformance" do
      for file <- ["doctrine/reviewer.md", "doctrine/generic/generic-reviewer.md"] do
        text = :factory |> Application.app_dir("priv") |> Path.join(file) |> File.read!()
        assert text =~ ~s(commits="0"), file
        assert text =~ "not a nonconformance", file
      end
    end
  end

  describe "generic/generic-reviewer.md — same conformance marker as reviewer.md" do
    test "uses the [conformance] marker the software reviewer gate reads" do
      marker = "[conformance]"

      assert read!("generic-reviewer") =~ marker

      assert :factory
             |> Application.app_dir("priv")
             |> Path.join("doctrine/reviewer.md")
             |> File.read!() =~ marker
    end
  end
end
