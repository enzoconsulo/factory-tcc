defmodule Factory.Foundation.P2SlowInstallerTest do
  @moduledoc """
  P2 of the foundation proof — a slow installer, asked through the agent's `run` tool.

  With `:installer_timeout_ms` set by the test: an installer double that takes MORE than the limit
  of an ordinary command and less than the installer's is given the installer's limit and is not
  cut; one that passes the installer's limit is killed by the machine (its child too), the result
  says it was the limit and how long it ran, the mark of the install stays, and the next request
  starts on a clean dependency directory. Structurally: the client's limit
  (`ToolServer.mcp_config/1`) is above the installer's, and the wall of a session that may install
  is the default one plus the installer's.

  The doubles are real processes (`node`), so the kill is the machine's own (`Command.run/4`).
  Not async: it changes the application environment.
  """

  use ExUnit.Case, async: false

  import Factory.FoundationCase

  alias Factory.Agents.Tools
  alias Factory.Ecosystems
  alias Factory.Foundation
  alias Factory.Provider.ClaudeCLI
  alias Factory.Provider.ClaudeCLI.ToolServer
  alias Factory.Tools.Command
  alias Factory.Tools.Refusal
  alias Factory.Tools.ReportResult

  @moduletag :foundation
  @moduletag :capture_log
  @moduletag timeout: 120_000

  if is_nil(System.find_executable("node")) do
    @moduletag skip: "node is not in the PATH: the slow installer double is a node process"
  end

  @slow """
  const fs = require('fs');
  const { spawn } = require('child_process');
  const [dir, pids] = process.argv.slice(2);
  fs.mkdirSync(dir, { recursive: true });
  fs.writeFileSync(dir + '/partial.txt', 'half an install');
  const child = spawn(process.execPath, ['-e', 'setTimeout(() => {}, 60000)'], { stdio: 'ignore' });
  fs.writeFileSync(pids, process.pid + ' ' + child.pid);
  setTimeout(() => {}, 60000);
  """

  defp run_tool(tree, runner, [program | args]) do
    {:ok, collector} = ReportResult.start_collector()
    {:ok, tools} = Tools.build("builder", tree, [], collector, runner: runner)
    tools["run"].(%{"program" => program, "args" => args}, tree)
  end

  defp alive?(pid) do
    probe =
      "try { process.kill(#{pid}, 0); console.log('alive') } catch (e) { console.log('dead') }"

    {:ok, %{stdout: out}} = Command.run(System.tmp_dir!(), "node", ["-e", probe])
    String.trim(out) == "alive"
  end

  defp gone?(pids, tries \\ 30)
  defp gone?(pids, 0), do: not Enum.any?(pids, &alive?/1)

  defp gone?(pids, tries) do
    if Enum.any?(pids, &alive?/1) do
      Process.sleep(100)
      gone?(pids, tries - 1)
    else
      true
    end
  end

  # Cells red by a defect of `lib/` (the proof proves, it does not fix): skipped with the
  # invariant that failed, until the card that owns it fixes it.
  @defects %{}

  for sheet <- Foundation.applicable(:p2) do
    if reason = Map.get(@defects, sheet.id) do
      @tag skip: reason
    end

    @tag foundation: {:p2, sheet.id}

    @tag ecosystem: sheet.id
    test "#{cell(sheet, :p2)} the installer has the installer's limit; past it the machine " <>
           "kills it and the next request starts clean" do
      sheet = Foundation.sheet!(unquote(sheet.id))
      base = base!("p2")
      tree = repo!(Path.join(base, "tree"), %{"README.md" => "x\n"})
      test = self()

      # Structural: the client waits longer than the installer may run, and the session that may
      # install has the installer's time on top of its own.
      put_env!(:installer_timeout_ms, Command.default_timeout() + 1_000)
      prefix = Enum.join(sheet.installer, " ")
      run = fn _, _ -> {:ok, %{code: 0, stdout: "", reason: :normal}} end

      {:ok, session} =
        ToolServer.open(root: tree, tools: %{"run" => run}, run_prefixes: [prefix])

      entry =
        session
        |> ToolServer.mcp_config()
        |> Jason.decode!()
        |> get_in(["mcpServers", ToolServer.server_name()])

      assert entry["timeout"] > Ecosystems.installer_timeout()

      assert ClaudeCLI.session_timeout([], %{session: session, config: "unused.json"}) ==
               ClaudeCLI.default_timeout() + Ecosystems.installer_timeout()

      ToolServer.close(session)

      # (a) slower than an ordinary command may be, under the installer's limit: not cut.
      under = fn dir, _program, _args, opts ->
        send(test, {:limit, opts[:timeout]})
        Command.run(dir, "node", ["-e", "setTimeout(() => {}, 300)"], opts)
      end

      assert {:ok, %{code: 0, reason: :normal}} = run_tool(tree, under, sheet.installer)
      assert_received {:limit, limit}
      assert limit <= Ecosystems.installer_timeout() and limit > Command.default_timeout()
      assert limit > Command.default_timeout()

      # (b) past the installer's limit: killed by the machine, with its child.
      put_env!(:installer_timeout_ms, 1_500)
      script = Path.join(base, "slow.js")
      File.write!(script, unquote(@slow))
      pids_file = Path.join(base, "pids.txt")

      over = fn dir, _program, _args, opts ->
        Command.run(dir, "node", [script, Path.join(dir, sheet.deps_dir), pids_file], opts)
      end

      assert {:ok, %{reason: :timeout, duration_ms: ran} = killed} =
               run_tool(tree, over, sheet.installer)

      # The limit applied is what was left of the request's 1.5 s (R-U14).
      assert killed.limit_ms <= 1_500 and killed.limit_ms >= 750

      assert ran >= killed.limit_ms and ran < 30_000,
             "the kill came at #{ran} ms, not at the limit"

      sentence = Refusal.killed(killed)
      assert sentence =~ " s" and sentence =~ "kind: environment", sentence

      pids = pids_file |> File.read!() |> String.split()
      assert length(pids) == 2
      assert gone?(pids), "a process of the killed installer is still alive: #{inspect(pids)}"
      assert installing?(tree), "the mark of the dead install is gone"

      # (c) the next request starts on a clean dependency directory.
      next = fn dir, _program, _args, _opts ->
        send(test, {:entry, File.exists?(Path.join(dir, sheet.deps_dir))})
        {:ok, %{code: 0, stdout: "", stderr: "", duration_ms: 1, reason: :normal}}
      end

      assert {:ok, %{code: 0}} = run_tool(tree, next, sheet.installer)
      assert_received {:entry, false}, "#{sheet.deps_dir} of the dead install was still there"
      refute installing?(tree)

      record!(:p2, sheet.id, Foundation.degree(sheet, :p2))
    end
  end
end
