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
  alias Factory.Tools.Refusal
  alias Factory.Tools.ReportResult

  setup do
    # The OS pid too: the integer alone starts almost equal in every fresh VM, and two VMs
    # sharing `TEMP` would share (and delete) each other's repository.
    root =
      Path.join(
        System.tmp_dir!(),
        "agent-tools-#{System.pid()}-#{System.unique_integer([:positive])}"
      )

    File.mkdir_p!(Path.join(root, "lib"))
    {:ok, collector} = ReportResult.start_collector()
    on_exit(fn -> File.rm_rf(root) end)
    {:ok, root: root, collector: collector}
  end

  describe "build/4 — known role" do
    test "for the builder, returns the nine catalog tools (with report_result)",
         %{root: root, collector: collector} do
      assert {:ok, tools} = Tools.build("builder", root, [], collector)

      {:ok, expected} = Catalog.for_role("builder")

      assert Map.keys(tools) |> Enum.sort() == Map.keys(expected) |> Enum.sort()
      assert map_size(expected) == 9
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

    # Answers a yes/no question to git by its EXIT CODE alone (0 = yes, 1 = no; anything else
    # fails the test). Never by its output: with several VMs spawning processes on Windows,
    # `System.cmd` now and then hands back git's output EMPTY with the exit code intact —
    # measured with 4 VMs in parallel, ~3% of `git log` and `git rev-list --count` calls in a
    # fresh repository came back `""`. Comparing `git log` output turned that into a failure.
    defp git_yes?(root, args) do
      case System.cmd("git", args, cd: root, stderr_to_stdout: true) do
        {_, 0} -> true
        {_, 1} -> false
        {out, code} -> flunk("git #{Enum.join(args, " ")} exited #{code}: #{inspect(out)}")
      end
    end

    # Any branch or tag at all — a fresh `git init` has none, any commit creates one.
    defp any_commit?(root), do: git_yes?(root, ["show-ref", "--quiet"])

    test "git add / commit / push are refused and nothing is committed",
         %{root: root, collector: collector} do
      {:ok, tools} = Tools.build("builder", root, [], collector)
      refute any_commit?(root)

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

      refute any_commit?(root)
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
      refute any_commit?(root)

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
      refute any_commit?(root)
    end

    test "the system's own commit still works", %{root: root} do
      System.cmd("git", ["config", "user.email", "t@t"], cd: root)
      System.cmd("git", ["config", "user.name", "t"], cd: root)
      File.write!(Path.join(root, "lib/y.ex"), "y")

      assert {:ok, _} =
               Git.commit(root, ["lib/x.ex", "lib/y.ex"], "system commit")

      # `:/<text>` names the youngest commit whose message matches: resolves only if it exists.
      assert git_yes?(root, ["rev-parse", "--verify", "-q", ":/system commit"])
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

  describe "delete — a file inside the task's areas" do
    setup %{root: root} do
      {_, 0} = System.cmd("git", ["init", "-q"], cd: root)
      System.cmd("git", ["config", "user.email", "t@t"], cd: root)
      System.cmd("git", ["config", "user.name", "t"], cd: root)
      File.write!(Path.join(root, "lib/old.ex"), "old")
      File.write!(Path.join(root, "lib/keep.ex"), "keep")
      {_, 0} = System.cmd("git", ["add", "-A"], cd: root)
      {_, 0} = System.cmd("git", ["commit", "-q", "-m", "base"], cd: root)
      :ok
    end

    test "removes the file and names the path", %{root: root, collector: collector} do
      {:ok, tools} = Tools.build("builder", root, [%Area{path: "lib/old.ex"}], collector)

      assert {:ok, answer} = tools["delete"].(%{"path" => "lib/old.ex"}, root)
      assert answer =~ "lib/old.ex"
      refute File.exists?(Path.join(root, "lib/old.ex"))
    end

    test "outside the areas it refuses and the file stays", %{root: root, collector: collector} do
      {:ok, tools} = Tools.build("builder", root, [%Area{path: "lib/old.ex"}], collector)

      assert {:error, {:outside_areas, ["lib/old.ex"]}} =
               tools["delete"].(%{"path" => "lib/keep.ex"}, root)

      assert File.exists?(Path.join(root, "lib/keep.ex"))
    end

    test "the task commit carries the removal", %{root: root, collector: collector} do
      areas = [%Area{path: "lib/old.ex"}]
      {:ok, tools} = Tools.build("builder", root, areas, collector)
      {:ok, _} = tools["delete"].(%{"path" => "lib/old.ex"}, root)

      assert {:ok, ["lib/old.ex"]} = Git.uncommitted(root, ["lib/old.ex"])
      assert {:ok, _} = Git.commit(root, ["lib/old.ex"], "T: remove old")
      assert {:ok, ["lib/old.ex"]} = Git.absent(root, ["lib/old.ex"])
      assert {:ok, []} = Git.uncommitted(root, ["lib/old.ex"])
    end

    test "a directory or a missing file is refused and nothing changes",
         %{root: root, collector: collector} do
      {:ok, tools} = Tools.build("builder", root, [%Area{path: "lib"}], collector)

      assert {:error, :not_a_file} = tools["delete"].(%{"path" => "lib"}, root)
      assert {:error, :file_missing} = tools["delete"].(%{"path" => "lib/none.ex"}, root)
      assert File.exists?(Path.join(root, "lib/old.ex"))
      assert File.exists?(Path.join(root, "lib/keep.ex"))
    end

    test "a role without write does not receive it", %{root: root, collector: collector} do
      for role <- ~w[verifier reviewer planner researcher] do
        {:ok, tools} = Tools.build(role, root, [], collector)
        refute Map.has_key?(tools, "delete")
      end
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

  describe "write and edit of _management/ci.json — refused when the result breaks the schema (FAB-407.16)" do
    setup %{root: root, collector: collector} do
      File.mkdir_p!(Path.join(root, "_management"))
      areas = [%Area{path: "_management/ci.json"}]
      {:ok, tools} = Tools.build("builder", root, areas, collector)
      %{tools: tools, ci: Path.join(root, "_management/ci.json")}
    end

    test "write with stages as an object is refused with the schema's message, the file intact",
         %{root: root, tools: tools, ci: ci} do
      File.write!(ci, ~s({"stages": []}))

      assert {:error, reason} =
               tools["write"].(
                 %{
                   "path" => "_management/ci.json",
                   "content" => ~s({"stages": {"tests": "npm test"}})
                 },
                 root
               )

      message = Refusal.message(reason, root)
      assert message =~ "_management/ci.json"
      assert message =~ "stages must be a list"
      refute message =~ "\n"
      assert File.read!(ci) == ~s({"stages": []})
    end

    test "write with a valid content is written", %{root: root, tools: tools, ci: ci} do
      content = ~s({"stages": [{"name": "tests", "command": "npm test"}]})

      assert {:ok, _} =
               tools["write"].(%{"path" => "_management/ci.json", "content" => content}, root)

      assert File.read!(ci) == content
    end

    test "edit that leaves the file invalid is refused and changes nothing",
         %{root: root, tools: tools, ci: ci} do
      before = ~s({"stages": [{"name": "tests", "command": "npm test"}]})
      File.write!(ci, before)

      assert {:error, reason} =
               tools["edit"].(
                 %{
                   "path" => "_management/ci.json",
                   "target" => ~s("command": "npm test"),
                   "new" => ~s("command": "")
                 },
                 root
               )

      assert Refusal.message(reason, root) =~ "command"
      assert File.read!(ci) == before
    end
  end

  describe "run — an installer gets the installer's limit (FAB-305.4)" do
    setup %{root: root, collector: collector} do
      test = self()

      runner = fn tree, program, argv, opts ->
        send(test, {:ran, tree, program, argv, opts})
        {:ok, %{code: 0, stdout: "", stderr: "", duration_ms: 1, reason: :normal}}
      end

      {:ok, tools} = Tools.build("builder", root, [], collector, runner: runner)
      {:ok, run: tools["run"]}
    end

    test "the installer of any toolchain runs with ten minutes", %{run: run, root: root} do
      for {program, argv} <- [
            {"npx", ["playwright", "install", "chromium"]},
            {"npx", ["playwright", "install", "--with-deps", "chromium"]},
            {"npm", ["ci"]},
            {"npm", ["install"]},
            {"mix", ["deps.get"]}
          ] do
        assert {:ok, %{code: 0}} = run.(%{"program" => program, "args" => argv}, root)
        assert_received {:ran, ^root, ^program, ^argv, opts}
        assert opts[:timeout] <= 600_000 and opts[:timeout] > 540_000
      end
    end

    test "a program that carries the whole line is judged token by token", %{run: run, root: root} do
      assert {:ok, _} = run.(%{"program" => "npm ci"}, root)
      assert_received {:ran, ^root, "npm ci", [], opts}
      assert opts[:timeout] <= 600_000 and opts[:timeout] > 540_000
    end

    test "every other command keeps the default limit", %{run: run, root: root} do
      for {program, argv} <- [
            {"npm", ["test"]},
            {"npx", ["playwright", "test"]},
            {"npx", ["cowsay", "install"]},
            {"mix", ["test"]},
            {"npmx", ["ci"]}
          ] do
        assert {:ok, _} = run.(%{"program" => program, "args" => argv}, root)
        assert_received {:ran, ^root, ^program, ^argv, opts}
        assert Keyword.get(opts, :timeout, 120_000) == 120_000
      end
    end

    test "h. every command reaches the runner with the tree's tools first (R-U16)", %{
      run: run,
      root: root
    } do
      assert {:ok, _} = run.(%{"program" => "python", "args" => ["-m", "pytest"]}, root)
      assert_received {:ran, ^root, "python", ["-m", "pytest"], opts}
      assert opts[:activate] == true
    end
  end

  describe "run — a scaffold goes through Factory.Queue.ManagedScaffold, a builder's only (R-U15)" do
    setup %{root: root, collector: collector} do
      test = self()

      runner = fn dir, program, argv, opts ->
        send(test, {:ran, dir, program, argv, opts})
        File.write!(Path.join(dir, "package.json"), "{}")
        {:ok, %{code: 0, stdout: "", stderr: "", duration_ms: 1, reason: :normal}}
      end

      # The scaffold's directory, set aside next to the tree, is swept by the factory later.
      on_exit(fn ->
        for leftover <- Path.wildcard(Path.join(Path.dirname(root), Path.basename(root) <> "-*")),
            do: File.rm_rf(leftover)
      end)

      {:ok,
       runner: runner, areas: [%Area{path: "package.json"}], collector: collector, root: root}
    end

    test "f. as a builder it runs in the scaffold's own directory and the file reaches the tree",
         %{root: root, runner: runner, areas: areas, collector: collector} do
      {:ok, tools} = Tools.build("builder", root, areas, collector, runner: runner)

      assert {:ok, %{code: 0, stdout: out}} =
               tools["run"].(%{"program" => "npx", "args" => ["create-expo-app", "."]}, root)

      assert_received {:ran, dir, "npx", ["create-expo-app", "."], _opts}
      assert dir == Path.join([Path.dirname(root), "_scaffold", Path.basename(root)])
      assert File.read!(Path.join(root, "package.json")) == "{}"
      assert out =~ "copied into the tree (1):"
    end

    test "f. as a verifier it is refused with the sentence",
         %{root: root, runner: runner, areas: areas, collector: collector} do
      {:ok, tools} = Tools.build("verifier", root, areas, collector, runner: runner)

      assert {:error, "refused: only a builder runs a scaffold"} =
               tools["run"].(%{"program" => "npx", "args" => ["create-expo-app", "."]}, root)

      refute_received {:ran, _, _, _, _}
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

  describe "read tools see the packages linked from the tree's dependency store (FAB-503.5)" do
    test "list, read and search reach node_modules/<pkg> linked into <trees>/_deps", %{
      collector: collector
    } do
      # Under `_build`: the 8.3 form of the Windows temp dir is refused by a documented limit.
      trees =
        Path.join([
          File.cwd!(),
          "_build",
          "test",
          "tmp",
          "at-#{System.unique_integer([:positive])}"
        ])

      root = Path.join(trees, "tree")
      package = Path.join(trees, "_deps/digest/pkg")
      File.mkdir_p!(Path.join(root, "node_modules"))
      File.mkdir_p!(package)
      File.write!(Path.join(package, "index.js"), "linked\n")
      link = Path.join(root, "node_modules/pkg")

      if match?({:error, _}, File.ln_s(package, link)) do
        win = &String.replace(&1, "/", "\\")
        {_out, 0} = System.cmd("cmd", ["/c", "mklink", "/J", win.(link), win.(package)])
      end

      on_exit(fn ->
        if match?({:win32, _}, :os.type()),
          do: System.cmd("cmd", ["/c", "rmdir", "/s", "/q", String.replace(trees, "/", "\\")]),
          else: File.rm_rf(trees)
      end)

      {:ok, tools} = Tools.build("builder", root, [], collector)

      assert {:ok, ["node_modules/pkg/index.js"]} =
               tools["list"].(%{"pattern" => "node_modules/pkg/*"}, root)

      assert {:ok, "linked\n"} = tools["read"].(%{"path" => "node_modules/pkg/index.js"}, root)

      assert {:ok, [{"node_modules/pkg/index.js", 1, "linked"}]} =
               tools["search"].(%{"text" => "linked", "pattern" => "node_modules/**"}, root)

      # Writing never reaches the store, even from the tool that knows it.
      assert {:error, _} =
               tools["write"].(%{"path" => "node_modules/pkg/index.js", "content" => "x"}, root)

      assert {:error, _} =
               tools["edit"].(
                 %{"path" => "node_modules/pkg/index.js", "target" => "linked", "new" => "x"},
                 root
               )

      assert File.read!(Path.join(package, "index.js")) == "linked\n"
    end
  end
end
