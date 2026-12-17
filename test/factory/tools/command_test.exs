defmodule Factory.Tools.CommandTest do
  @moduledoc """
  The command tool, and above all the killing of the process TREE. The grandchild test is the
  one that matters: a test that only checks "the command ended" would miss orphans.
  """

  use ExUnit.Case, async: true

  alias Factory.Tools.Command
  alias Factory.Tools.ProcessTree
  alias Factory.Tools.Refusal

  @moduletag :capture_log

  setup do
    root =
      Path.join([
        File.cwd!(),
        "_build",
        "test",
        "tmp",
        "cmd-#{System.unique_integer([:positive])}"
      ])

    File.mkdir_p!(Path.join(root, "sub"))
    on_exit(fn -> File.rm_rf(root) end)
    {:ok, root: root}
  end

  defp windows?, do: ProcessTree.platform() == :windows

  # A command that only prints, on each platform.
  defp echo(text) do
    if windows?(), do: "echo #{text}", else: "echo '#{text}'"
  end

  describe "the basics" do
    test "runs a command and returns the output", %{root: root} do
      assert {:ok, result} = Command.run_split_streams(root, echo("hello"))

      assert result.reason == :normal
      assert result.code == 0
      assert result.stdout =~ "hello"
    end

    test "returns the duration", %{root: root} do
      assert {:ok, %{duration_ms: duration}} = Command.run_split_streams(root, echo("x"))
      assert is_integer(duration) and duration >= 0
    end

    test "a non-zero exit code is returned as is", %{root: root} do
      line = if windows?(), do: "exit 3", else: "exit 3"

      assert {:ok, %{code: 3, reason: :normal}} = Command.run_split_streams(root, line)
    end

    test "a missing executable returns a named error", %{root: root} do
      assert {:error, {:executable_missing, "program-that-does-not-exist"}} =
               Command.run(root, "program-that-does-not-exist", [])
    end
  end

  describe "status/1 of start/4: a late answer is not an exit (FAB-503.8)" do
    # A pump writing the app's output to a stalled disk answers late; the app is still alive.
    # Suspending the pump is that stall, made exact.
    test "a pump that answers late reads as running, and the late answer is dropped", %{
      root: root
    } do
      {program, args} =
        if windows?(), do: {"ping", ["-n", "30", "127.0.0.1"]}, else: {"sleep", ["30"]}

      assert {:ok, handle} = Command.start(root, program, args)

      try do
        started = System.monotonic_time(:millisecond)
        true = :erlang.suspend_process(handle.pump)

        try do
          status = Command.status(handle)
          refute match?({:exited, _}, status), "a busy pump read as #{inspect(status)}"
        after
          Process.sleep(max(3_000 - (System.monotonic_time(:millisecond) - started), 0))
          true = :erlang.resume_process(handle.pump)
        end

        assert Command.status(handle) == :running
        Process.sleep(200)
        {:messages, mailbox} = Process.info(self(), :messages)
        refute Enum.any?(mailbox, &match?({tag, _} when is_reference(tag), &1)), inspect(mailbox)
      after
        Command.stop(handle)
      end
    end

    test "a process that really exited with 3 still reads as {:exited, 3}", %{root: root} do
      {program, args} =
        if windows?(), do: {"cmd", ["/c", "exit 3"]}, else: {"sh", ["-c", "exit 3"]}

      assert {:ok, handle} = Command.start(root, program, args)

      try do
        assert wait_exit(handle, 10_000) == {:exited, 3}
      after
        Command.stop(handle)
      end
    end

    defp wait_exit(handle, budget_ms) do
      case Command.status(handle) do
        :running when budget_ms > 0 ->
          Process.sleep(50)
          wait_exit(handle, budget_ms - 50)

        status ->
          status
      end
    end
  end

  describe "SEPARATE stdout and stderr" do
    test "a command writing to both returns both, separately", %{root: root} do
      line =
        if windows?() do
          "echo normal-output & echo error-output 1>&2"
        else
          "echo normal-output; echo error-output 1>&2"
        end

      assert {:ok, result} = Command.run_split_streams(root, line)

      assert result.stdout =~ "normal-output"
      refute result.stdout =~ "error-output"

      assert result.stderr =~ "error-output"
      refute result.stderr =~ "normal-output"
    end

    test "a command writing only to stderr leaves stdout empty", %{root: root} do
      line =
        if windows?(), do: "echo only-error 1>&2", else: "echo only-error 1>&2"

      assert {:ok, result} = Command.run_split_streams(root, line)

      assert String.trim(result.stdout) == ""
      assert result.stderr =~ "only-error"
    end
  end

  describe "stdin from a file" do
    # Copies stdin to stdout byte for byte, with no text API that could convert newlines.
    # On Windows that needs a `.ps1` script with raw streams; on Unix `cat` does it.
    defp copy_stdin(root) do
      if windows?() do
        script = Path.join(root, "copy-#{System.unique_integer([:positive])}.ps1")

        File.write!(script, """
        $in = [Console]::OpenStandardInput()
        $out = [Console]::OpenStandardOutput()
        $in.CopyTo($out)
        $out.Flush()
        """)

        ~s(powershell -NoProfile -ExecutionPolicy Bypass -File "#{String.replace(script, "/", "\\")}")
      else
        "cat"
      end
    end

    # The same copy, also writing a fixed line to stderr, to prove stream separation still
    # holds with stdin from a file.
    defp copy_stdin_with_error(root) do
      if windows?() do
        script = Path.join(root, "copy-error-#{System.unique_integer([:positive])}.ps1")

        File.write!(script, """
        $in = [Console]::OpenStandardInput()
        $out = [Console]::OpenStandardOutput()
        $in.CopyTo($out)
        $out.Flush()
        [Console]::Error.WriteLine('fixed-error')
        """)

        ~s(powershell -NoProfile -ExecutionPolicy Bypass -File "#{String.replace(script, "/", "\\")}")
      else
        "cat; echo fixed-error 1>&2"
      end
    end

    test "text with newlines, quotes, & | backticks and %VAR% reaches stdin INTACT", %{
      root: root
    } do
      content =
        "line one\nline two with \"quotes\"\nwith & and | and `backtick` and %VAR%\nend without newline"

      file = Path.join(root, "input.txt")
      File.write!(file, content)

      line = copy_stdin(root)

      assert {:ok, result} =
               Command.run_split_streams(root, line, stdin: {:file, file})

      assert result.reason == :normal
      assert result.stdout == content, "stdin did not arrive byte for byte equal to the file"
    end

    test "without the stdin option the default stays empty (does not wait for data)", %{
      root: root
    } do
      # Without `< nul` / `< /dev/null` this command would wait for stdin and only return on
      # timeout (reason :timeout, not :normal).
      line = copy_stdin(root)

      assert {:ok, result} = Command.run_split_streams(root, line, timeout: 3_000)

      assert result.reason == :normal
      assert result.stdout == ""
    end

    test "stdout and stderr stay SEPARATE with stdin from a file", %{root: root} do
      content = "input-content"
      file = Path.join(root, "input2.txt")
      File.write!(file, content)

      line = copy_stdin_with_error(root)

      assert {:ok, result} =
               Command.run_split_streams(root, line, stdin: {:file, file})

      assert result.stdout == content
      refute result.stdout =~ "fixed-error"

      assert result.stderr =~ "fixed-error"
      refute result.stderr =~ "input-content"
    end

    test "a missing input file returns a named error", %{root: root} do
      missing = Path.join(root, "does-not-exist.txt")

      assert {:error, {:input_file_missing, ^missing}} =
               Command.run_split_streams(root, echo("x"), stdin: {:file, missing})
    end
  end

  describe "the collector drains what arrives AFTER exit_status" do
    # `Command.collect/5` is public only for this: the defect is a message ORDER in the
    # process mailbox. Building that order by hand makes the test deterministic.
    defp fake_start, do: System.monotonic_time(:millisecond)

    test "a {:data, _} arriving AFTER {:exit_status, _} is not lost" do
      port = make_ref()
      send(self(), {port, {:exit_status, 0}})
      send(self(), {port, {:data, "late-output"}})
      send(self(), {port, :eof})

      assert {:ok, result} = Command.collect(port, nil, 5_000, fake_start(), [])

      assert result.reason == :normal
      assert result.code == 0
      assert result.stdout == "late-output"
    end

    test "several late chunks arrive complete and IN ORDER" do
      port = make_ref()
      send(self(), {port, {:data, "first-"}})
      send(self(), {port, {:exit_status, 0}})
      send(self(), {port, {:data, "second-"}})
      send(self(), {port, {:data, "third"}})
      send(self(), {port, :eof})

      assert {:ok, result} = Command.collect(port, nil, 5_000, fake_start(), [])

      assert result.stdout == "first-second-third"
    end

    test "with no late data, the result is still correct" do
      port = make_ref()
      send(self(), {port, {:data, "single"}})
      send(self(), {port, :eof})
      send(self(), {port, {:exit_status, 0}})

      assert {:ok, result} = Command.collect(port, nil, 5_000, fake_start(), [])

      assert result.stdout == "single"
    end

    test "data arriving long after exit_status (past any fixed window) is not lost" do
      port = make_ref()
      me = self()
      send(me, {port, {:exit_status, 0}})

      spawn_link(fn ->
        Process.sleep(300)
        send(me, {port, {:data, "very-late"}})
        send(me, {port, :eof})
      end)

      assert {:ok, result} = Command.collect(port, nil, 5_000, fake_start(), [])

      assert result.reason == :normal
      assert result.code == 0
      assert result.stdout == "very-late"
    end

    test "exit_status without eof waits for the pipe to close, bounded by the timeout" do
      port = make_ref()
      send(self(), {port, {:data, "partial"}})
      send(self(), {port, {:exit_status, 0}})

      assert {:ok, result} = Command.collect(port, nil, 100, fake_start(), [])

      assert result.reason == :timeout
      assert result.stdout == "partial"
    end
  end

  describe "under real concurrency the output never disappears" do
    test "git log with an invalid option, 100 times in parallel, never returns empty output", %{
      root: root
    } do
      # `git log --invalid-option` only complains about the OPTION once the repository has a
      # commit; in an empty repo it complains about the missing commit first.
      {_, 0} = System.cmd("git", ["init", "--quiet"], cd: root)
      {_, 0} = System.cmd("git", ["config", "user.email", "test@example.com"], cd: root)
      {_, 0} = System.cmd("git", ["config", "user.name", "Test"], cd: root)

      {_, 0} =
        System.cmd("git", ["commit", "--allow-empty", "-m", "initial", "--quiet"], cd: root)

      results =
        1..100
        |> Task.async_stream(
          fn _ -> Command.run_split_streams(root, "git log --invalid-option") end,
          max_concurrency: 24,
          timeout: 30_000
        )
        |> Enum.map(fn {:ok, result} -> result end)

      empty =
        Enum.filter(results, fn {:ok, result} ->
          String.trim(result.stdout <> result.stderr) == ""
        end)

      assert empty == [],
             "#{length(empty)} of 100 runs came back with empty output"

      assert Enum.all?(results, fn {:ok, result} ->
               result.stdout <> result.stderr =~ "unrecognized argument"
             end)
    end
  end

  describe "run/4 under load" do
    test "150 commands in parallel never lose their output", %{root: root} do
      {program, args} =
        if windows?(),
          do: {"cmd", ["/c", "echo", "known-output"]},
          else: {"echo", ["known-output"]}

      results =
        1..150
        |> Task.async_stream(fn _ -> Command.run(root, program, args) end,
          max_concurrency: 50,
          timeout: 60_000
        )
        |> Enum.map(fn {:ok, result} -> result end)

      bad =
        Enum.reject(results, fn
          {:ok, %{code: 0, reason: :normal, stdout: out}} -> String.trim(out) == "known-output"
          _ -> false
        end)

      assert bad == [], "#{length(bad)} of 150 runs lost or corrupted: #{inspect(bad)}"
    end
  end

  describe "run/4 arguments" do
    test "arguments with spaces, & | ^ and a trailing backslash arrive literal", %{root: root} do
      {program, prefix} = if windows?(), do: {"cmd", ["/c", "echo"]}, else: {"echo", []}
      assert {:ok, %{stdout: out}} = Command.run(root, program, prefix ++ ["a b&c|d^e\\"])
      assert out =~ "a b&c|d^e"
    end

    test "arguments with quotes or percent signs still work", %{root: root} do
      {program, prefix} = if windows?(), do: {"cmd", ["/c", "echo"]}, else: {"echo", []}
      assert {:ok, %{stdout: out, code: 0}} = Command.run(root, program, prefix ++ ["50%x"])
      assert out =~ "50%x"
      assert {:ok, %{stdout: out, code: 0}} = Command.run(root, program, prefix ++ ["a\"b"])
      assert out =~ "a"
    end
  end

  # FAB-503.5: `pip` refuses to install outside a virtual environment in every child.
  describe "PIP_REQUIRE_VIRTUALENV in the child (FAB-503.5)" do
    defp read_pip_var(root, opts) do
      {program, args} =
        if windows?(),
          do: {"cmd", ["/c", "echo", "%PIP_REQUIRE_VIRTUALENV%"]},
          else: {"sh", ["-c", "echo $PIP_REQUIRE_VIRTUALENV"]}

      assert {:ok, %{stdout: out, code: 0}} = Command.run(root, program, args, opts)
      String.trim(out)
    end

    test "a child without env: reads 1", %{root: root} do
      assert read_pip_var(root, []) == "1"

      line =
        if windows?(), do: "echo %PIP_REQUIRE_VIRTUALENV%", else: "echo $PIP_REQUIRE_VIRTUALENV"

      assert {:ok, %{stdout: out}} = Command.run_split_streams(root, line)
      assert String.trim(out) == "1"
    end

    test "with activate: true, the same", %{root: root} do
      File.mkdir_p!(Path.join(root, if(windows?(), do: ".venv/Scripts", else: ".venv/bin")))
      assert read_pip_var(root, activate: true) == "1"
    end

    test "the caller's env: wins", %{root: root} do
      assert read_pip_var(root, env: [{"PIP_REQUIRE_VIRTUALENV", "0"}]) == "0"
    end
  end

  # FAB-403.7: on Windows the pipe loses the end of the output under load, so `git log
  # --format=%H %s` (the reviewer's commit list) and accented paths must not ride it.
  describe "percent signs and non-ASCII go through the output file (FAB-403.7)" do
    defp git!(root, args) do
      {_, 0} =
        System.cmd("git", ["-c", "user.name=t", "-c", "user.email=t@t" | args],
          cd: root,
          stderr_to_stdout: true
        )

      :ok
    end

    test "git log --format=%H %s goes through the file and answers <hash> <subject>",
         %{root: root} do
      git!(root, ["init", "-q"])
      git!(root, ["commit", "-q", "--allow-empty", "-m", "T-001: subject"])
      args = ["log", "-1", "--format=%H %s"]

      if windows?() do
        assert {:file, line} = Command.capture_route(System.find_executable("git"), args, nil)
        assert line =~ "--format=%%H %%s"
      end

      assert {:ok, %{code: 0, stdout: out}} = Command.run(root, "git", args)
      assert String.trim(out) =~ ~r/^[0-9a-f]{40} T-001: subject$/
    end

    test "an accented path goes through the file and arrives intact", %{root: root} do
      git!(root, ["init", "-q"])
      File.mkdir_p!(Path.join(root, "docs"))
      File.write!(Path.join(root, "docs/introdução.md"), "x")
      git!(root, ["add", "--", "docs/introdução.md"])
      git!(root, ["commit", "-q", "-m", "accent"])
      args = ["-c", "core.quotepath=off", "ls-files", "--", "docs/introdução.md"]

      if windows?() do
        assert {:file, _line} = Command.capture_route(System.find_executable("git"), args, nil)
      end

      assert {:ok, %{code: 0, stdout: out}} = Command.run(root, "git", args)
      assert String.trim(out) == "docs/introdução.md"
    end

    test "a bare argument with cmd metacharacters goes through the file, caret-escaped" do
      if windows?() do
        git = System.find_executable("git")

        assert {:file, line} =
                 Command.capture_route(git, ["rev-parse", "--verify", "--quiet", "HEAD^"], nil)

        assert line =~ " HEAD^^ 2>&1"
        assert {:file, line} = Command.capture_route(git, ["x", "a&b|c<d>e(f)"], nil)
        assert line =~ " a^&b^|c^<d^>e^(f^) 2>&1"
        assert :pipe = Command.capture_route("C:/tools/shim.cmd", ["a(b)"], nil)
      end
    end

    test "the parent asked as HEAD^ and metacharacters in bare arguments arrive intact",
         %{root: root} do
      git!(root, ["init", "-q"])
      git!(root, ["commit", "-q", "--allow-empty", "-m", "one"])
      git!(root, ["commit", "-q", "--allow-empty", "-m", "two"])
      # The reference through `Command` too (the pipe route: no metacharacter): `System.cmd/3`
      # now and then hands back git's output empty on Windows (FAB-503.5).
      {:ok, %{code: 0, stdout: parent}} = Command.run(root, "git", ["rev-parse", "HEAD~1"])

      assert {:ok, %{code: 0, stdout: out}} =
               Command.run(root, "git", ["rev-parse", "--verify", "--quiet", "HEAD^"])

      assert out == parent

      assert {:ok, %{code: 0, stdout: quoted}} =
               Command.run(root, "git", ["rev-parse", "--sq-quote", "a&b|c<d>e(f)^", "x y&z"])

      assert String.trim(quoted) == "'a&b|c<d>e(f)^' 'x y&z'"
    end

    test "an argument with a quote goes through the file, its quotes caret-escaped" do
      if windows?() do
        git = System.find_executable("git")
        assert {:file, line} = Command.capture_route(git, ["log", "--grep=a\"b"], nil)
        assert line =~ ~S( --grep=a\^"b 2>&1)
        assert {:file, line} = Command.capture_route(git, ["x", "x y\"&z\\"], nil)
        assert line =~ ~S( ^"x y\^"^&z\\^" 2>&1)
        assert :pipe = Command.capture_route("C:/tools/shim.cmd", ["a\"b"], nil)
      end
    end

    test "a line break or a NUL still takes the pipe" do
      if windows?() do
        git = System.find_executable("git")
        assert :pipe = Command.capture_route(git, ["log", "--grep=a\nb"], nil)
        assert :pipe = Command.capture_route(git, ["log", "--grep=a\r\"b"], nil)
        assert :pipe = Command.capture_route(git, ["log", "--grep=a" <> <<0>> <> "b"], nil)
      end
    end

    test "quotes and the backslashes before them arrive intact", %{root: root} do
      args = [~S(a"b), ~S("), ~S(a\"b), ~S(a\\"), ~S(x y"z), "x y\\", ~S(a"&"b), ~S[")"]]

      if windows?() do
        git = System.find_executable("git")

        assert {:file, _line} =
                 Command.capture_route(git, ["rev-parse", "--sq-quote" | args], nil)
      end

      assert {:ok, %{code: 0, stdout: quoted}} =
               Command.run(root, "git", ["rev-parse", "--sq-quote" | args])

      assert String.trim(quoted) ==
               ~S['a"b' '"' 'a\"b' 'a\\"' 'x y"z' 'x y\' 'a"&"b' '")"']
    end

    test "a % around a .cmd still takes the pipe: `call` would expand it again" do
      if windows?() do
        assert :pipe = Command.capture_route("C:/tools/50%/shim.cmd", ["t"], nil)
        assert :pipe = Command.capture_route("C:/tools/shim.cmd", ["t"], "C:/%x%/bin")
        assert {:file, _} = Command.capture_route("C:/tools/shim.cmd", ["t"], "C:/bin")
      end
    end
  end

  describe "timeout" do
    test "a command exceeding the timeout returns reason :timeout, not :normal", %{root: root} do
      # A timeout is NOT a failed test; the rework ladder treats them differently.
      line = if windows?(), do: "ping -n 30 127.0.0.1", else: "sleep 30"

      assert {:ok, result} = Command.run_split_streams(root, line, timeout: 800)

      assert result.reason == :timeout
      assert result.code == nil, "no exit code: the command never finished"
      assert result.limit_ms == 800, "the result carries the limit the machine applied"
      refute Map.has_key?(result, :installer)
    end

    test "a fast command does not trigger the timeout", %{root: root} do
      assert {:ok, %{reason: :normal} = result} =
               Command.run_split_streams(root, echo("fast"), timeout: 10_000)

      refute Map.has_key?(result, :limit_ms), "a command that ended normally does not change"
    end

    test "the default timeout is two minutes" do
      assert Command.default_timeout() == 120_000
    end

    test "a timeout does not lose what was written before the tree was killed" do
      port = make_ref()
      send(self(), {port, {:data, "written-before-timeout"}})

      assert {:ok, result} =
               Command.collect(port, nil, 50, System.monotonic_time(:millisecond), [])

      assert result.reason == :timeout
      assert result.code == nil
      assert result.stdout == "written-before-timeout"
      assert result.limit_ms == 50
    end
  end

  describe "the process tree — the GRANDCHILD test" do
    test "killing on timeout ALSO kills the child", %{root: root} do
      # The command launches a CHILD that writes its own PID and sleeps. If only the launched
      # process dies, the child stays alive. The child lives in its own script to avoid three
      # levels of nested quoting.
      pidfile = Path.join(root, "grandchild.pid")
      child = Path.join(root, if(windows?(), do: "child.ps1", else: "child.sh"))

      if windows?() do
        File.write!(
          child,
          "$PID | Out-File -Encoding ascii '#{pidfile}'\nStart-Sleep -Seconds 30\n"
        )
      else
        File.write!(child, "#!/bin/sh\necho $$ > \"#{pidfile}\"\nsleep 30\n")
        File.chmod!(child, 0o755)
      end

      line =
        if windows?() do
          ~s(start /b powershell -NoProfile -ExecutionPolicy Bypass -File "#{String.replace(child, "/", "\\")}" & ping -n 30 127.0.0.1)
        else
          ~s(sh "#{child}" & sleep 30)
        end

      assert {:ok, %{reason: :timeout}} = Command.run_split_streams(root, line, timeout: 4_000)

      grandchild = read_pid(pidfile)

      if grandchild do
        # Give taskkill /T a moment to propagate.
        Process.sleep(500)

        refute survived?(grandchild),
               "the grandchild (pid #{grandchild}) survived the timeout: an orphan process."
      else
        flunk("""
        the child never wrote its PID, so this test proved nothing.
        Without the grandchild's PID it would only confirm that the command ended.
        """)
      end
    end

    test "killing a pid that already died is not an error" do
      assert :ok = ProcessTree.kill(999_999)
    end

    test "an invalid pid is refused" do
      assert {:error, :invalid_pid} = ProcessTree.kill(0)
      assert {:error, :invalid_pid} = ProcessTree.kill(-1)
    end

    test "alive? recognizes the runtime's own process" do
      # Otherwise `alive?` always returning false would make the grandchild test pass vacuously.
      my_pid = :os.getpid() |> List.to_string() |> String.to_integer()

      assert ProcessTree.alive?(my_pid)
    end

    test "alive? returns false for a nonexistent pid" do
      refute ProcessTree.alive?(999_998)
    end
  end

  describe "working directory" do
    test "runs in the project root, never in the factory root", %{root: root} do
      mark = "mark-#{System.unique_integer([:positive])}"
      File.write!(Path.join(root, "#{mark}.txt"), "x")

      line = if windows?(), do: "dir /b", else: "ls"

      assert {:ok, result} = Command.run_split_streams(root, line)
      assert result.stdout =~ mark
    end

    test "can run in a project subdirectory", %{root: root} do
      File.write!(Path.join([root, "sub", "inside-sub.txt"]), "x")

      line = if windows?(), do: "dir /b", else: "ls"

      assert {:ok, result} = Command.run_split_streams(root, line, dir: "sub")
      assert result.stdout =~ "inside-sub"
    end

    test "refuses to run OUTSIDE the confinement", %{root: root} do
      assert {:error, :outside_confinement} =
               Command.run_split_streams(root, "dir", dir: "../..")
    end
  end

  describe "the output cap (FAB-301.4)" do
    @cap 200_000

    defp flood(root) do
      path = Path.join(root, "flood.js")
      pidfile = Path.join(root, "flood.pid")

      File.write!(path, """
      require('fs').writeFileSync(#{inspect(pidfile)}, String(process.pid));
      const line = 'x'.repeat(99) + '\\n';
      function go() { for (let i = 0; i < 200; i++) process.stdout.write(line); setTimeout(go, 1); }
      go();
      """)

      {path, pidfile}
    end

    defp wait_dead(pid, deadline \\ 10_000) do
      cond do
        not ProcessTree.alive?(pid) ->
          true

        deadline <= 0 ->
          false

        true ->
          Process.sleep(100)
          wait_dead(pid, deadline - 100)
      end
    end

    defp assert_capped(result, pidfile) do
      assert %{reason: :output_cap, code: nil, stdout: stdout} = result
      assert byte_size(stdout) <= @cap + 500
      assert stdout =~ "printed more than"
      assert result.duration_ms < 25_000
      pid = read_pid(pidfile)
      assert pid, "the flooder never wrote its pid"
      assert wait_dead(pid), "the flooder (pid #{pid}) survived the cap"
    end

    test "a flood through run/4 is stopped at the cap and the tree dies", %{root: root} do
      {path, pidfile} = flood(root)

      assert {:ok, result} =
               Command.run(root, "node", [path], max_output: @cap, timeout: 30_000)

      assert_capped(result, pidfile)
    end

    test "the same through the pipe fallback (a quote in the arguments)", %{root: root} do
      {path, pidfile} = flood(root)

      assert {:ok, result} =
               Command.run(root, "node", [path, "a\"b"], max_output: @cap, timeout: 30_000)

      assert_capped(result, pidfile)
    end

    test "a flood through run_split_streams/3 is stopped at the cap", %{root: root} do
      {path, pidfile} = flood(root)
      line = "node \"#{path}\""

      assert {:ok, result} =
               Command.run_split_streams(root, line, max_output: @cap, timeout: 30_000)

      assert_capped(result, pidfile)
    end

    test "output under the cap is untouched", %{root: root} do
      assert {:ok, %{code: 0, reason: :normal, stdout: stdout}} =
               Command.run(root, "node", ["-e", "console.log('hello')"], max_output: @cap)

      assert String.trim(stdout) == "hello"
    end

    test "the default cap is 16 MiB" do
      assert Command.default_max_output() == 16 * 1024 * 1024
    end
  end

  describe "temporary names (FAB-301.4)" do
    test "temp_path/2 carries the OS pid of this VM and never repeats" do
      first = Command.temp_path("cmd-out", "")
      second = Command.temp_path("cmd-out", ".txt")

      assert Path.basename(first) =~ "cmd-out-#{System.pid()}-"
      assert String.ends_with?(second, ".txt")
      assert first != second
      assert Path.expand(Path.dirname(first)) == Path.expand(System.tmp_dir!())
    end
  end

  describe "platform" do
    test "the platform is recognized" do
      assert ProcessTree.platform() in [:windows, :unix]
    end

    test "this run exercised this machine's branch", %{root: root} do
      # Not only detection (which would be tautological): the script the shell read must be
      # this platform's — `.bat` on Windows, `.sh` on Unix.
      expected = if match?({:win32, _}, :os.type()), do: :windows, else: :unix

      assert ProcessTree.platform() == expected,
             "platform detection (#{ProcessTree.platform()}) does not match the OS " <>
               "(#{inspect(:os.type())})"

      {line, extension} =
        if windows?(), do: {"echo %~x0", ".bat"}, else: {~s(echo "$0"), ".sh"}

      assert {:ok, %{code: 0, stdout: stdout}} = Command.run_split_streams(root, line)

      assert String.ends_with?(String.trim(stdout), extension),
             "the script that ran is not this platform's #{extension}: #{inspect(stdout)}"
    end
  end

  describe "a .cmd shim (npm on Windows)" do
    test "run/4 executes a .cmd and returns its output and exit code", %{root: root} do
      if windows?() do
        shim = Path.join(root, "shim-q10b.cmd")
        File.write!(shim, "@echo off
echo shim %1
exit /b 4
")

        assert {:ok, %{code: 4, reason: :normal, stdout: stdout}} =
                 Command.run(root, shim, ["arg"])

        assert stdout =~ "shim arg"
      end
    end
  end

  describe "a .cmd shim never turns an argument into cmd syntax" do
    defp echo_shim(root) do
      shim = Path.join(root, "shim-a7b.cmd")
      File.write!(shim, "@echo off\r\necho SHIM %*\r\n")
      shim
    end

    test "& | > < ^ % and quotes are refused before the port opens", %{root: root} do
      if windows?() do
        shim = echo_shim(root)

        assert {:error, {:shell_metacharacters, "&"}} =
                 Command.run(root, shim, ["test", "&", "echo", "INJECTED", ">", "planted.txt"])

        refute File.exists?(Path.join(root, "planted.txt"))

        for bad <- ["|", "<", ">", "^", "%PATH%", "50%", "a\"b", "x\ny"] do
          assert {:error, {:shell_metacharacters, ^bad}} = Command.run(root, shim, ["t", bad])
        end
      end
    end

    test "an argument with spaces still arrives whole", %{root: root} do
      if windows?() do
        assert {:ok, %{code: 0, stdout: stdout}} =
                 Command.run(root, echo_shim(root), ["test", "--", "-t", "retries on x"])

        assert String.trim(stdout) == ~s(SHIM test -- -t "retries on x")
      end
    end

    test "a real executable keeps % in its arguments", %{root: root} do
      System.cmd("git", ["init", "-q"], cd: root)

      System.cmd(
        "git",
        ["-c", "user.name=t", "-c", "user.email=t@t", "commit", "-q", "--allow-empty", "-m", "x"],
        cd: root
      )

      assert {:ok, %{code: 0}} = Command.run(root, "git", ["log", "--format=%H"])
    end

    test "the refusal has a sentence" do
      text = Refusal.message({:shell_metacharacters, "|"}, nil)

      assert text =~ "runs through cmd on Windows"
      assert text =~ "got |"
    end
  end

  describe "the temporary script" do
    test "runs without depending on the file's execute bit", %{root: root} do
      # Proves both halves: the command ran AND the file the shell read was not executable.
      if windows?() do
        # Windows has no execute bit: `cmd /c file.bat` decides by extension.
        assert {:ok, %{code: 0, stdout: stdout}} =
                 Command.run_split_streams(root, echo("no-bit"))

        assert stdout =~ "no-bit"
      else
        line = ~s(if [ -x "$0" ]; then echo with-bit; else echo no-bit; fi)

        assert {:ok, %{code: 0, stdout: "no-bit\n"}} = Command.run_split_streams(root, line)
      end
    end
  end

  # Under a lower-case drive letter vitest 5.1 loads its runner twice and the suite breaks
  # (FAB-503.5): every port opened by `Command` gets the letter in upper case. One test per port.
  describe "the child's working directory on Windows" do
    @describetag skip: not match?({:win32, _}, :os.type())

    defp drive_cased(root, case_fun) do
      <<drive::binary-size(1), rest::binary>> = Path.expand(root)
      case_fun.(drive) <> rest
    end

    defp expected_cwd(root),
      do: root |> drive_cased(&String.upcase/1) |> String.replace("/", "\\")

    test "run/4 through the pipe", %{root: root} do
      # The line break sends the call down the pipe (`run_piped/6`), not the captured route.
      args = ["-e", "console.log(process.cwd())\n"]
      assert :pipe = Command.capture_route(System.find_executable("node"), args, nil)

      for given <- [drive_cased(root, &String.downcase/1), drive_cased(root, &String.upcase/1)] do
        assert {:ok, %{code: 0, stdout: out}} = Command.run(given, "node", args)
        assert String.trim(out) == expected_cwd(root)
      end
    end

    test "start/4", %{root: root} do
      for given <- [drive_cased(root, &String.downcase/1), drive_cased(root, &String.upcase/1)] do
        assert {:ok, handle} = Command.start(given, "cmd", ["/c", "cd"])

        try do
          assert wait_exit(handle, 10_000) == {:exited, 0}
          assert String.trim(File.read!(handle.log)) == expected_cwd(root)
        after
          Command.stop(handle)
        end
      end
    end

    test "run_split_streams/3", %{root: root} do
      for given <- [drive_cased(root, &String.downcase/1), drive_cased(root, &String.upcase/1)] do
        assert {:ok, %{code: 0, stdout: out}} = Command.run_split_streams(given, "cd")
        assert String.trim(out) == expected_cwd(root)
      end
    end
  end

  describe "start/4 writes the log through the file route on Windows (FAB-503.5)" do
    @describetag skip: not match?({:win32, _}, :os.type())

    test "a .cmd and `cmd /c cd` take the file route", %{root: root} do
      File.write!(Path.join(root, "shim-z31.cmd"), "@echo off
echo got %1
")

      for {program, args} <- [{"cmd", ["/c", "cd"]}, {Path.join(root, "shim-z31.cmd"), ["a"]}] do
        assert {:ok, handle} = Command.start(root, program, args)

        try do
          assert is_binary(handle.script), "#{program} took the pipe"
          assert wait_exit(handle, 10_000) == {:exited, 0}
          assert File.read!(handle.log) != ""
        after
          Command.stop(handle)
        end
      end
    end

    test "200 quick starts keep their output at the exit", %{root: root} do
      empty =
        for _ <- 1..200, reduce: 0 do
          acc ->
            {:ok, handle} = Command.start(root, "cmd", ["/c", "echo", "x"])

            try do
              {:exited, 0} = wait_exit(handle, 10_000)
              if String.contains?(File.read!(handle.log), "x"), do: acc, else: acc + 1
            after
              Command.stop(handle)
            end
        end

      assert empty == 0
    end

    test "the log grows while the process runs, and stop leaves nothing", %{root: root} do
      {:ok, handle} =
        Command.start(root, "cmd", ["/c", "echo first & ping -n 30 127.0.0.1 >nul"])

      assert is_binary(handle.script)
      Process.sleep(1_000)
      assert Command.status(handle) == :running
      assert File.read!(handle.log) =~ "first"
      pid = handle.os_pid
      assert :ok = Command.stop(handle)
      assert wait_dead(pid)
      refute File.exists?(handle.log)
      refute File.exists?(handle.script)
    end

    test "stderr of the started process reaches the log", %{root: root} do
      {:ok, handle} = Command.start(root, "node", ["-e", "console.error(\"err-z31\")"])

      try do
        assert is_binary(handle.script)
        assert {:exited, 0} = wait_exit(handle, 10_000)
        assert File.read!(handle.log) =~ "err-z31"
      after
        Command.stop(handle)
      end
    end

    test "a line the file route cannot carry falls back to the pipe", %{root: root} do
      {:ok, handle} = Command.start(root, "cmd", ["/c", "echo", "a
b"])

      try do
        assert handle.script == nil
        assert {:exited, _} = wait_exit(handle, 10_000)
      after
        Command.stop(handle)
      end
    end
  end

  # The grandchild SURVIVED if it still runs — a zombie does not. An orphan adopted by a lazy
  # PID 1 stays `<defunct>` for a while and `kill -0` still finds it, but it holds nothing.
  defp survived?(pid), do: ProcessTree.alive?(pid) and not zombie?(pid)

  defp zombie?(pid) do
    if windows?() do
      false
    else
      case System.cmd("ps", ["-o", "stat=", "-p", to_string(pid)], stderr_to_stdout: true) do
        {state, 0} -> String.starts_with?(String.trim(state), "Z")
        _ -> false
      end
    end
  end

  defp read_pid(path) do
    with {:ok, text} <- File.read(path),
         {pid, _} <- text |> String.trim() |> Integer.parse() do
      pid
    else
      _ -> nil
    end
  end
end
