defmodule Factory.Agents.ToolsTest do
  @moduledoc """
  The real tool map built for an agent. Each test proves the tool calls the real module, not
  a stub. `report_result` needs no `cycle_id`: it goes to the in-memory collector.
  """

  use ExUnit.Case, async: true

  alias Factory.Agents.Tools
  alias Factory.Publishing.Git
  alias Factory.Tasks.Area
  alias Factory.Tools.Catalog
  alias Factory.Tools.ReportResult

  setup do
    root = Path.join(System.tmp_dir!(), "agent-tools-#{System.unique_integer([:positive])}")
    File.mkdir_p!(Path.join(root, "lib"))
    {:ok, collector} = ReportResult.start_collector()
    on_exit(fn -> File.rm_rf(root) end)
    {:ok, root: root, collector: collector}
  end

  describe "build/4 — known role" do
    test "for the builder, returns the eight catalog tools (with report_result)",
         %{root: root, collector: collector} do
      assert {:ok, tools} = Tools.build("builder", root, [], collector)

      {:ok, expected} = Catalog.for_role("builder")

      assert Map.keys(tools) |> Enum.sort() == Map.keys(expected) |> Enum.sort()
      assert map_size(expected) == 8
      assert Map.has_key?(tools, "report_result")

      for {_name, function} <- tools do
        assert is_function(function, 2)
      end
    end

    test "each tool calls the real module, not a stub", %{root: root, collector: collector} do
      File.write!(Path.join(root, "lib/x.ex"), "real content")
      {:ok, tools} = Tools.build("builder", root, [], collector)

      assert {:ok, "real content"} = tools["read"].(%{"path" => "lib/x.ex"}, root)
      assert {:ok, files} = tools["list"].(%{}, root)
      assert "lib/x.ex" in files

      assert {:ok, matches} = tools["search"].(%{"text" => "real"}, root)
      assert [{"lib/x.ex", 1, "real content"}] = matches

      assert {:error, :file_missing} = tools["read"].(%{"path" => "does/not/exist"}, root)

      # `run` must call the REAL `Command`: a program that exists on the test's OS.
      {program, args} =
        if match?({:win32, _}, :os.type()),
          do: {"cmd", ["/c", "echo", "hi"]},
          else: {"echo", ["hi"]}

      assert {:ok, result} =
               tools["run"].(%{"program" => program, "args" => args}, root)

      assert result.code == 0
      assert result.stdout =~ "hi"
    end

    test "a role that cannot write (verifier) gets neither write nor edit", %{
      root: root,
      collector: collector
    } do
      assert {:ok, tools} = Tools.build("verifier", root, [], collector)

      refute Map.has_key?(tools, "write")
      refute Map.has_key?(tools, "edit")
      assert Map.has_key?(tools, "run")
      assert Map.has_key?(tools, "report_result")
    end
  end

  describe "run — git writes go through the area-restricted commit, never through the tool" do
    setup %{root: root} do
      {_, 0} = System.cmd("git", ["init", "-q"], cd: root)
      File.write!(Path.join(root, "lib/x.ex"), "x")
      :ok
    end

    defp git_head(root) do
      {out, _} = System.cmd("git", ["log", "--oneline"], cd: root, stderr_to_stdout: true)
      out
    end

    test "git add / commit / push are refused and nothing is committed",
         %{root: root, collector: collector} do
      {:ok, tools} = Tools.build("builder", root, [], collector)
      before = git_head(root)

      for args <- [
            ["add", "-A"],
            ["commit", "-m", "x"],
            ["push"],
            ["-C", ".", "commit", "-m", "x"],
            []
          ] do
        assert {:error, message} = tools["run"].(%{"program" => "git", "args" => args}, root)
        assert message =~ "commits are made by the system, restricted to the task's areas"
      end

      assert {:error, _} = tools["run"].(%{"program" => "GIT.EXE", "args" => ["commit"]}, root)

      assert {:error, _} =
               tools["run"].(%{"program" => "cmd", "args" => ["/c", "git", "commit"]}, root)

      assert git_head(root) == before
    end

    test "read-only git passes", %{root: root, collector: collector} do
      {:ok, tools} = Tools.build("builder", root, [], collector)

      assert {:ok, %{code: 0, stdout: out}} =
               tools["run"].(%{"program" => "git", "args" => ["status", "--short"]}, root)

      assert out =~ "lib/"
    end

    test "through the loop: an agent asking `run git commit` is refused, nothing committed",
         %{root: root, collector: collector} do
      alias Factory.Agents.Loop
      alias Factory.Provider.Fake

      {:ok, tools} = Tools.build("builder", root, [], collector)
      before = git_head(root)

      use_run = %{
        type: :tool_use,
        id: "u1",
        name: "run",
        arguments: %{"program" => "git", "args" => ["commit", "-am", "sneaky"]}
      }

      {:ok, needle} =
        Fake.start(
          script: [
            Fake.response(blocks: [use_run], stop_reason: :tool_use),
            Fake.response(blocks: [%{type: :text, text: "done"}])
          ]
        )

      assert {:ok, %{messages: messages}} =
               Loop.run(needle: needle, tools: tools, model: "haiku-4.5", root: root)

      [%{content: [result]}] = Enum.filter(messages, &(&1.role == :user))
      assert inspect(result.content) =~ "restricted to the task's areas"
      assert git_head(root) == before
    end

    test "the system's own commit still works", %{root: root} do
      System.cmd("git", ["config", "user.email", "t@t"], cd: root)
      System.cmd("git", ["config", "user.name", "t"], cd: root)
      File.write!(Path.join(root, "lib/y.ex"), "y")

      assert {:ok, _} =
               Git.commit(root, ["lib/x.ex", "lib/y.ex"], "system commit")

      assert git_head(root) =~ "system commit"
    end
  end

  describe "build/4 — unknown role" do
    test "propagates the catalog error, never an empty map", %{root: root, collector: collector} do
      assert {:error, :unknown_role} = Tools.build("nonexistent", root, [], collector)
    end
  end

  describe "report_result — callable during the loop, without a cycle_id" do
    test "accepts the report without failing and without any cycle_id", %{
      root: root,
      collector: collector
    } do
      {:ok, tools} = Tools.build("builder", root, [], collector)

      assert %{recorded: true, warnings: []} =
               tools["report_result"].(
                 %{"summary" => "created the module", "files" => ["lib/x.ex"]},
                 root
               )
    end

    test "several calls in the same turn land in the SAME collector, in order", %{
      root: root,
      collector: collector
    } do
      {:ok, tools} = Tools.build("builder", root, [], collector)

      tools["report_result"].(%{"summary" => "part 1"}, root)
      tools["report_result"].(%{"summary" => "part 2"}, root)

      assert [%{summary: "part 1"}, %{summary: "part 2"}] = ReportResult.reports(collector)
    end

    test "a system field (status) is ignored with a warning, as in record/2", %{
      root: root,
      collector: collector
    } do
      {:ok, tools} = Tools.build("builder", root, [], collector)

      assert %{warnings: [warning]} =
               tools["report_result"].(
                 %{"summary" => "done it", "status" => "done"},
                 root
               )

      assert warning =~ "status"
      assert [%{summary: "done it"}] = ReportResult.reports(collector)
    end
  end

  describe "write — confinement by areas" do
    test "writes the content to disk when the path belongs to the areas", %{
      root: root,
      collector: collector
    } do
      areas = [%Area{path: "lib/allowed.ex"}]
      {:ok, tools} = Tools.build("builder", root, areas, collector)

      assert {:ok, _} =
               tools["write"].(
                 %{"path" => "lib/allowed.ex", "content" => "new code"},
                 root
               )

      assert File.read!(Path.join(root, "lib/allowed.ex")) == "new code"
    end

    test "refuses to write outside the areas and does not create the file", %{
      root: root,
      collector: collector
    } do
      areas = [%Area{path: "lib/allowed.ex"}]
      {:ok, tools} = Tools.build("builder", root, areas, collector)

      assert {:error, {:outside_areas, ["lib/allowed.ex"]}} =
               tools["write"].(
                 %{"path" => "lib/outside.ex", "content" => "should not"},
                 root
               )

      refute File.exists?(Path.join(root, "lib/outside.ex"))
    end

    test "edit also respects the areas", %{root: root, collector: collector} do
      File.write!(Path.join(root, "lib/outside.ex"), "old")
      areas = [%Area{path: "lib/allowed.ex"}]
      {:ok, tools} = Tools.build("builder", root, areas, collector)

      assert {:error, {:outside_areas, ["lib/allowed.ex"]}} =
               tools["edit"].(
                 %{"path" => "lib/outside.ex", "target" => "old", "new" => "new"},
                 root
               )

      assert File.read!(Path.join(root, "lib/outside.ex")) == "old"
    end
  end

  describe "run output cap, read window and refusals" do
    test "a 100 KB output reaches the model as head + marker + tail", %{
      root: root,
      collector: collector
    } do
      {:ok, tools} = Tools.build("builder", root, [], collector)

      assert {:ok, %{stdout: stdout}} =
               tools["run"].(
                 %{
                   "program" => "erl",
                   "args" => [
                     "-noshell",
                     "-eval",
                     "io:put_chars(lists:duplicate(100000, $x)), halt()."
                   ]
                 },
                 root
               )

      assert byte_size(stdout) <= 17_000
      assert stdout =~ ~r/\[\.\.\. \d+ bytes omitted \.\.\.\]/
    end

    test "a short output is intact", %{root: root, collector: collector} do
      {:ok, tools} = Tools.build("builder", root, [], collector)

      assert {:ok, %{stdout: stdout}} =
               tools["run"].(
                 %{
                   "program" => "erl",
                   "args" => ["-noshell", "-eval", "io:put_chars([115,104,111,114,116]), halt()."]
                 },
                 root
               )

      assert stdout == "short"
    end

    test "read passes offset and limit", %{root: root, collector: collector} do
      File.write!(Path.join(root, "lib/big.txt"), Enum.map_join(1..2000, "
", &"line #{&1}"))
      {:ok, tools} = Tools.build("builder", root, [], collector)

      assert {:ok, text} =
               tools["read"].(%{"path" => "lib/big.txt", "offset" => 801, "limit" => 100}, root)

      assert String.starts_with?(text, "line 801
")
    end
  end
end
