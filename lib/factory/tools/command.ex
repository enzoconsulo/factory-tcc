defmodule Factory.Tools.Command do
  @moduledoc """
  Runs an external command in the project directory, with a timeout that kills the whole
  process TREE.

  Guarantees:

  1. The timeout kills the tree, not only the launched process (`Factory.Tools.ProcessTree`).
  2. `run_split_streams/3` returns `stdout` and `stderr` SEPARATELY, so failure
     classification can tell "the command is broken" from "the delivery failed".
  3. The stop reason is explicit: `:normal`, `:timeout` or `:cancelled`. A timeout is not a
     failed test, and an exit status alone does not say that.
  4. `start/4` is the only call that leaves a process up on purpose, and it comes with the same
     guardian: the tree dies with its owner, or at `stop/1`.

  It uses `Port` with `:spawn_executable` rather than `System.cmd/3`, because only a port
  exposes the OS pid needed to kill the tree.
  """

  require Logger

  alias Factory.Tools.Confinement
  alias Factory.Tools.ProcessTree

  @default_timeout 120_000

  # A command that prints without stopping would fill the VM's memory long before the timeout.
  # Past this many bytes it is killed; only its head and tail are kept.
  @default_max_output 16 * 1024 * 1024
  @keep_bytes 1024 * 1024
  # How often the output files of a captured command are measured against the cap.
  @poll_ms 250
  # How long `status/1` and `stop/1` wait for the pump of `start/4` to answer.
  @status_answer_ms 2_000
  @stop_answer_ms 5_000

  @typedoc "Why the command ended."
  @type reason :: :normal | :timeout | :cancelled | :output_cap

  @typedoc """
  What a command left. A command the machine killed at its limit (`reason: :timeout`) also
  carries `limit_ms`, the limit applied (the time it RAN is `duration_ms`); a dependency command
  run by `Factory.Queue.ManagedInstall` adds `installer: true` to that result.
  """
  @type result :: %{
          optional(:limit_ms) => pos_integer(),
          optional(:installer) => true,
          code: integer() | nil,
          stdout: String.t(),
          stderr: String.t(),
          duration_ms: non_neg_integer(),
          reason: reason()
        }

  @doc "The default timeout, in milliseconds (two minutes)."
  @spec default_timeout() :: pos_integer()
  def default_timeout, do: @default_timeout

  @doc "The default output cap, in bytes (16 MiB)."
  @spec default_max_output() :: pos_integer()
  def default_max_output, do: @default_max_output

  @doc """
  A path in the temporary directory that no other VM sharing it can pick: it carries the OS pid
  of this VM and an integer unique inside it. (The integer alone starts small and almost equal
  in every fresh VM, so two VMs with the same `TEMP` collided.)
  """
  @spec temp_path(String.t(), String.t()) :: Path.t()
  def temp_path(prefix, extension) do
    Path.join(
      tmp_dir!(),
      "#{prefix}-#{System.pid()}-#{System.unique_integer([:positive])}#{extension}"
    )
  end

  # `System.tmp_dir!/0` stats its candidates (TMPDIR, TEMP, TMP...) through `file_server_2`, and
  # every command builds two or three temporary paths: the second caller of the server in the
  # whole suite, 27k calls (FAB-503.5). Its answer is kept for the VM and checked again with a raw
  # stat on each use; only a directory that stopped being writable asks `System.tmp_dir!/0` again.
  # The variables are not read here: the environment belongs to the network adapter alone.
  defp tmp_dir! do
    key = {__MODULE__, :tmp_dir}
    kept = :persistent_term.get(key, nil)

    if is_binary(kept) and writable_dir?(kept) do
      kept
    else
      dir = System.tmp_dir!()
      :persistent_term.put(key, dir)
      dir
    end
  end

  defp writable_dir?(dir) do
    case :file.read_file_info(dir, [:raw]) do
      {:ok, info} ->
        match?(
          %{type: :directory, access: access} when access in [:read_write, :write],
          File.Stat.from_record(info)
        )

      {:error, _reason} ->
        false
    end
  end

  defp max_output(opts), do: Keyword.get(opts, :max_output, @default_max_output)

  @doc """
  Runs `program` with `args` inside `root`.

  The working directory is ALWAYS the project root resolved by the confinement, never the
  factory root. `:env` (a list of `{name, value}`) adds variables to the child, as in
  `start/4`.
  """
  @spec run(Path.t(), String.t(), [String.t()], keyword()) ::
          {:ok, result()} | {:error, term()}
  def run(root, program, args \\ [], opts \\ []) do
    timeout = Keyword.get(opts, :timeout, @default_timeout)

    with {:ok, dir} <- Confinement.resolve(root, Keyword.get(opts, :dir, ".")),
         path = activated_path(root, opts),
         {:ok, executable} <- locate(program, path),
         :ok <- check_batch_arguments(executable, args) do
      case capture_route(executable, args, path) do
        {:file, line} -> run_captured(root, line, opts, timeout)
        :pipe -> run_piped(executable, args, dir, path, timeout, opts)
      end
    end
  end

  @typedoc """
  A process left running by `start/4`. The port belongs to a pump process that writes the
  output to `log`; `guardian` kills the tree if the caller dies before `stop/1`.
  """
  @type handle :: %{
          os_pid: integer() | nil,
          port: port(),
          log: Path.t(),
          guardian: pid(),
          pump: pid(),
          script: Path.t() | nil
        }

  @doc """
  Starts `program` with `args` inside `root` and returns WITHOUT waiting for it to end: the one
  API in the factory that leaves a process up on purpose (the milestone's app server).

  Same confinement and executable resolution as `run/4` (`:dir`, `:activate`; a `.cmd`/`.bat`
  goes through `cmd /c` with the same argument check). `:env` (a list of `{name, value}`) adds
  variables to the child. The output goes to a temporary log file (`handle.log`), NEVER to the
  caller's mailbox: the port is owned by a pump process, so no `{port, {:data, _}}` reaches the
  caller.

  The guardian of `run/4` stays armed while the process lives: if the caller dies, the tree
  dies and the log is removed. `stop/1` is the normal end.
  """
  @spec start(Path.t(), String.t(), [String.t()], keyword()) ::
          {:ok, handle()} | {:error, term()}
  def start(root, program, args \\ [], opts \\ []) do
    with {:ok, dir} <- Confinement.resolve(root, Keyword.get(opts, :dir, ".")),
         path = activated_path(root, opts),
         {:ok, executable} <- locate(program, path),
         :ok <- check_batch_arguments(executable, args) do
      log = temp_path("factory-serve", ".log")
      route = capture_route(executable, args, path)
      {executable, args, script} = start_command(route, executable, args, log)

      port_opts = [
        :binary,
        :exit_status,
        :hide,
        :stderr_to_stdout,
        args: args,
        cd: child_dir(dir),
        env: port_env(Keyword.get(opts, :env, [])) ++ env_for(path)
      ]

      ref = make_ref()
      pump = spawn(__MODULE__, :pump, [self(), ref, executable, port_opts, log, script])
      monitor = Process.monitor(pump)

      receive do
        {^ref, {:ok, port, os_pid}} ->
          Process.demonitor(monitor, [:flush])
          guardian = spawn(__MODULE__, :guard, [self(), os_pid, [log | List.wrap(script)]])

          {:ok,
           %{os_pid: os_pid, port: port, log: log, guardian: guardian, pump: pump, script: script}}

        {^ref, {:error, reason}} ->
          Process.demonitor(monitor, [:flush])
          Enum.each([log | List.wrap(script)], &remove/1)
          {:error, reason}

        {:DOWN, ^monitor, :process, _pump, reason} ->
          Enum.each([log | List.wrap(script)], &remove/1)
          {:error, {:pump_died, reason}}
      end
    end
  end

  # On the file route the child's output goes straight to `log` from a temporary script (the
  # one `run/4` uses): the pipe may lose the last bytes of a process that exits (FAB-503.5).
  defp start_command({:file, line}, _executable, _args, log) do
    File.write!(log, "", [:raw])
    script = write_script(line, log, "nul", :empty, not ascii?(line))
    {program, prefix} = shell()
    {:ok, shell_path} = locate(program)
    {shell_path, prefix ++ [for_shell(script)], script}
  end

  defp start_command(:pipe, executable, args, _log) do
    {executable, args} = batch_through_cmd(executable, args)
    {executable, args, nil}
  end

  @doc """
  Whether the process of `start/4` is still running, or the exit status it ended with.
  A stopped handle reads as `{:exited, nil}`.

  `{:exited, _}` only with the exit status in hand or with the pump gone. A pump that does not
  answer within #{@status_answer_ms} ms is busy (it copies the output to a disk that stalled), so
  the process reads as `:running`: the caller's own deadline stays the limit (FAB-503.8).
  """
  @spec status(handle()) :: :running | {:exited, integer() | nil}
  def status(%{pump: pump}) do
    case ask_pump(pump, :status, @status_answer_ms) do
      {:ok, nil} -> :running
      {:ok, code} -> {:exited, code}
      :no_answer -> :running
      :gone -> {:exited, nil}
    end
  end

  @doc """
  Kills the tree of `start/4` (`Factory.Tools.ProcessTree.kill/1`), closes the port, releases
  the guardian and removes the log. Idempotent: a second call is `:ok` and kills nothing.

  The tree is killed only while the process still runs: after it ended on its own its OS pid
  may already belong to someone else, and a process the factory did not launch is never killed.

  The pump decides, not this call: it is the one that holds the exit status, and it reads the
  stop request after every port message that came before it. A pump that does not answer in
  time still has the request queued, and kills the tree (and removes the log) when it gets to
  it: a request without an answer is never read as "it already ended" (FAB-503.8).
  """
  @spec stop(handle()) :: :ok
  def stop(%{pump: pump, guardian: guardian, log: log} = handle) do
    _ = ask_pump(pump, :stop, @stop_answer_ms)
    send(guardian, :release)
    Enum.each([log | List.wrap(Map.get(handle, :script))], &remove_after_kill/1)
  end

  # The port owner of `start/4`: copies the output to the log, keeps the exit status, and closes
  # the port (by ending) on `:stop` or when the caller dies.
  @doc false
  @spec pump(pid(), reference(), Path.t(), list(), Path.t(), Path.t() | nil) :: :ok
  def pump(caller, ref, executable, port_opts, log, script) do
    owner = Process.monitor(caller)

    with {:ok, file} <- open_log(log, script),
         {:ok, port} <- open_port(executable, port_opts) do
      os_pid = os_pid(port)
      send(caller, {ref, {:ok, port, os_pid}})
      pump_loop(%{port: port, file: file, owner: owner, code: nil, os_pid: os_pid, log: log})
    else
      {:error, reason} ->
        send(caller, {ref, {:error, reason}})
        :ok
    end
  end

  # File route (`script`): the child writes the log itself, the pump keeps no file.
  defp open_log(_log, script) when is_binary(script), do: {:ok, nil}
  defp open_log(log, nil), do: File.open(log, [:write, :binary, :raw])

  defp open_port(executable, port_opts) do
    {:ok, Port.open({:spawn_executable, executable}, port_opts)}
  rescue
    error -> {:error, {:spawn_failed, Exception.message(error)}}
  end

  defp pump_loop(%{port: port, file: file, owner: owner} = state) do
    receive do
      {^port, {:data, data}} ->
        _ = :file.write(file, data)
        pump_loop(state)

      {^port, {:exit_status, code}} ->
        pump_loop(%{state | code: code})

      {:pump, reply_to, :status} ->
        send(reply_to, {reply_to, state.code})
        pump_loop(state)

      # No exit status yet: the process still runs (its port is open), so its OS pid is still
      # the one the factory launched.
      {:pump, reply_to, :stop} ->
        _ = if is_nil(state.code) and is_integer(state.os_pid), do: ProcessTree.kill(state.os_pid)
        end_pump(state)
        remove(state.log)
        send(reply_to, {reply_to, :ok})

      {:DOWN, ^owner, :process, _caller, _reason} ->
        end_pump(state)
    end
  end

  defp end_pump(%{port: port, file: file}) do
    close(port)
    _ = if file, do: :file.close(file)
    :ok
  end

  # `:gone` only on the pump's `:DOWN`; a pump alive past `timeout` is `:no_answer`. The request
  # carries an alias of the monitor and the demonitor turns it off: an answer sent after that is
  # dropped by the runtime and never lands in the caller's mailbox.
  defp ask_pump(pump, request, timeout) do
    reply_to = Process.monitor(pump, alias: :demonitor)
    send(pump, {:pump, reply_to, request})

    receive do
      {^reply_to, answer} ->
        Process.demonitor(reply_to, [:flush])
        {:ok, answer}

      {:DOWN, ^reply_to, :process, _pump, _reason} ->
        :gone
    after
      timeout ->
        Process.demonitor(reply_to, [:flush])

        # An answer sent before the alias went off.
        receive do
          {^reply_to, answer} -> {:ok, answer}
        after
          0 -> :no_answer
        end
    end
  end

  defp run_piped(executable, args, dir, path, timeout, opts) do
    start = System.monotonic_time(:millisecond)
    max = max_output(opts)
    {executable, args} = batch_through_cmd(executable, args)

    port =
      Port.open({:spawn_executable, executable}, [
        :binary,
        :exit_status,
        :eof,
        :hide,
        :stderr_to_stdout,
        args: args,
        cd: child_dir(dir),
        env: port_env(Keyword.get(opts, :env, [])) ++ env_for(path)
      ])

    pid = os_pid(port)
    guarded(pid, [], fn -> collect(port, pid, timeout, start, [], max) end)
  end

  # On Windows the OTP port driver can close the pipe on process exit BEFORE it has read the
  # last bytes: the output is lost for good (measured: ~1 in 100 `cmd /c echo` under load, with
  # `exit_status`, `eof` and the port monitor all agreeing the command ended). No wait can
  # recover bytes that never arrive, so the output goes to a FILE, which is complete the moment
  # the process ends (the same mechanism as `run_split_streams/3`). Unix pipes are reliable.
  #
  # The command line is built only from text a batch file can carry: line breaks and NUL cannot
  # be written into one (a line break ends the command, a NUL ends the line), so those still
  # fall back to the pipe, which still loses (FAB-503.5 measured ~9% of `git log` outputs empty
  # with exit code 0 there, 4 VMs under load). A bare argument with a cmd metacharacter (`HEAD^`,
  # the parent the reviewer's diff asks for) is written caret-escaped (`HEAD^^`), so the child
  # gets the same command line the port would build; only for a `.cmd`/`.bat`, where `call`
  # would read the carets again, does it still take the pipe.
  #
  # An argument with a `"` (`node -e "..."`, `git commit -m "..."` in the `run` tool) is written
  # in the form `CommandLineToArgvW` reads back as the original text, and then with EVERY `"` and
  # metacharacter of it caret-escaped (see `quoted_arg/1`): an escaped `"` never toggles cmd's
  # quote state, so the state the rest of the line is read in stays the one the earlier,
  # balanced arguments left. The port's own line is lossy here (measured: `a\"b` reaches the
  # child as `a\b`, `x y\` as `x y"`: it does not double the backslashes before a quote), so
  # this route gives the child the original argument, which the pipe does not. Not for a
  # `.cmd`/`.bat`: `check_batch_arguments/2` refuses a `"` there.
  #
  # A `%` is written doubled (`%%`), which the batch reads back as one `%`: `git log
  # --format=%H %s`, the reviewer's commit list, is the case (FAB-403.7). Not for a
  # `.cmd`/`.bat`: `call` expands the line a second time, so a `%` there still takes the pipe
  # (and `check_batch_arguments/2` already refuses it in the arguments).
  # Non-ASCII is written as UTF-8 and the script switches to code page 65001 first (see
  # `run_captured/4`).
  #
  # Public (but `@doc false`) only so the route can be tested without a load to lose bytes under.
  @doc false
  @spec capture_route(Path.t(), [String.t()], String.t() | nil) :: {:file, String.t()} | :pipe
  def capture_route(executable, args, path) do
    batch = String.downcase(Path.extname(executable)) in [".cmd", ".bat"]
    texts = [executable, path || "" | args]

    if windows?() and Enum.all?(texts, &in_batch?/1) and batch_safe?(batch, texts, args) and
         not Enum.any?([executable, path || ""], &String.contains?(&1, "\"")) do
      quoted = Enum.map_join(args, " ", &(&1 |> percent_doubled() |> batch_arg()))
      call = if batch, do: "call ", else: ""
      env = if path, do: "set \"PATH=#{percent_doubled(native(path))}\" & ", else: ""
      {:file, "#{env}#{call}\"#{percent_doubled(native(executable))}\" #{quoted} 2>&1"}
    else
      :pipe
    end
  end

  # Only a `.cmd`/`.bat` restricts more: `call` reads the line twice, so neither a `%`, a `"` nor
  # a metacharacter in a bare argument survives it.
  defp batch_safe?(false, _texts, _args), do: true

  defp batch_safe?(true, texts, args),
    do:
      not Enum.any?(texts, &String.contains?(&1, ["%", "\""])) and Enum.all?(args, &bare_safe?/1)

  defp windows?, do: match?({:win32, _}, :os.type())

  @doc """
  The directory a child process is started in: on Windows, the drive letter in upper case.

  `Path.expand/1` gives the drive letter in lower case, and a child started under `c:` is not
  the same tree to Node: vitest 5.1 loads its runner twice and the suite breaks with "failed to
  find the current suite" (FAB-503.5). Only a port's `cd:` changes; the VM keeps `c:`. Every
  other directory comes back as given.
  """
  @spec child_dir(Path.t()) :: Path.t()
  def child_dir(<<drive, ?:, rest::binary>>) when drive in ?a..?z do
    if windows?(), do: <<drive - 32, ?:, rest::binary>>, else: <<drive, ?:, rest::binary>>
  end

  def child_dir(dir), do: dir

  # Text a batch file can carry (a `%` once doubled; non-ASCII once the script is in code page
  # 65001; a `"` only in an argument, through `quoted_arg/1`). A line break or a NUL cannot.
  defp in_batch?(text), do: not String.contains?(text, ["\n", "\r", <<0>>])

  defp percent_doubled(text), do: String.replace(text, "%", "%%")

  defp ascii?(text), do: text |> :binary.bin_to_list() |> Enum.all?(&(&1 < 128))

  # An argument with no whitespace is written bare, so cmd metacharacters would act.
  defp bare_safe?(text),
    do: text =~ ~r/\s/ or not String.contains?(text, ["&", "|", "<", ">", "(", ")", "^"])

  # Quoted only when needed, exactly like the port driver does (`cmd /c "echo hi"` and
  # `cmd "/c" "echo hi"` are different commands to cmd). A trailing backslash would escape the
  # closing quote, so it is doubled. A bare argument keeps its metacharacters literal by a caret
  # before each one: cmd drops the caret, so the child reads exactly the text the port driver
  # would have passed (a `.cmd`/`.bat` never gets here with one: `bare_safe?/1`).
  defp batch_arg(arg) do
    cond do
      String.contains?(arg, "\"") -> quoted_arg(arg)
      arg != "" and not (arg =~ ~r/\s/) -> String.replace(arg, ~r/[\^&|<>()]/, "^\\0")
      true -> "\"#{arg}#{trailing_backslashes(arg)}\""
    end
  end

  defp trailing_backslashes(arg),
    do:
      arg |> String.graphemes() |> Enum.reverse() |> Enum.take_while(&(&1 == "\\")) |> Enum.join()

  # An argument with a `"`, in two layers. First the text `CommandLineToArgvW` (the C runtime of
  # git, node, python) reads back as the original: wrapped in quotes when it has whitespace, each
  # `"` as `\"`, and the backslashes right before a `"` (or before the closing quote) doubled.
  # Then that text for cmd: every `"` and metacharacter (`^&|<>()`) caret-escaped, so cmd drops
  # the carets, never enters its quote state, and hands the child exactly the first layer.
  # Measured with `git rev-parse --sq-quote` (FAB-503.5): `a"b`, `"`, `a\"b`, `a\\"`, `x y"z`,
  # `x y\`, `a"&"b` arrive intact.
  defp quoted_arg(arg) do
    wrap = arg =~ ~r/\s/

    {body, pending} =
      arg
      |> String.codepoints()
      |> Enum.reduce({"", 0}, fn
        "\\", {acc, n} -> {acc, n + 1}
        "\"", {acc, n} -> {acc <> String.duplicate("\\", 2 * n + 1) <> "\"", 0}
        char, {acc, n} -> {acc <> String.duplicate("\\", n) <> char, 0}
      end)

    argv =
      if wrap,
        do: "\"" <> body <> String.duplicate("\\", 2 * pending) <> "\"",
        else: body <> String.duplicate("\\", pending)

    String.replace(argv, ~r/[\^&|<>()"]/, "^\\0")
  end

  # A batch is read in the console's OEM code page, so a UTF-8 "relatório" would reach the
  # program as other bytes (git then found no such pathspec). Only a line that HAS non-ASCII
  # switches the script to UTF-8; every other command keeps the code page it always had.
  defp run_captured(root, line, opts, timeout) do
    case run_split_streams(root, line,
           dir: Keyword.get(opts, :dir, "."),
           timeout: timeout,
           max_output: max_output(opts),
           utf8_line: not ascii?(line),
           env: Keyword.get(opts, :env, [])
         ) do
      {:ok, result} -> {:ok, %{result | stdout: result.stdout <> result.stderr, stderr: ""}}
      other -> other
    end
  end

  @doc """
  The directories that hold the project's own tools: `.venv/Scripts` (Windows) or `.venv/bin`,
  and `node_modules/.bin`, each only when it exists under `root`.
  """
  @spec project_tool_dirs(Path.t()) :: [Path.t()]
  def project_tool_dirs(root) do
    venv = if match?({:win32, _}, :os.type()), do: ".venv/Scripts", else: ".venv/bin"

    [venv, "node_modules/.bin"]
    |> Enum.map(&Path.join(root, &1))
    |> Enum.filter(&File.dir?(&1, [:raw]))
  end

  # `activate: true` prefixes the project tool dirs to the PATH of the CHILD only (the command
  # itself is never rewritten); `nil` keeps the inherited PATH untouched.
  defp activated_path(root, opts) do
    case Keyword.get(opts, :activate, false) && project_tool_dirs(root) do
      dirs when dirs in [false, []] ->
        nil

      dirs ->
        Enum.join(Enum.map(dirs, &native/1) ++ [inherited_path()], path_separator())
    end
  end

  # PATH only (never a credential): read through `:os` because the E2 invariant reserves
  # `System.get_env` to the network adapter.
  defp inherited_path do
    case :os.getenv(~c"PATH") do
      false -> ""
      value -> List.to_string(value)
    end
  end

  defp native(dir),
    do: if(match?({:win32, _}, :os.type()), do: String.replace(dir, "/", "\\"), else: dir)

  # Extra variables for the child (`env:` of `run_split_streams/3`), as the port wants them.
  # Every child gets `PIP_REQUIRE_VIRTUALENV=1` (FAB-503.5): `pip install` outside a virtual
  # environment refuses instead of installing into the system Python. A caller's key wins.
  defp port_env(env) do
    env =
      if List.keymember?(env, "PIP_REQUIRE_VIRTUALENV", 0),
        do: env,
        else: [{"PIP_REQUIRE_VIRTUALENV", "1"} | env]

    for {name, value} <- env, do: {String.to_charlist(name), String.to_charlist(value)}
  end

  defp env_for(nil), do: []
  defp env_for(path), do: [{~c"PATH", String.to_charlist(path)}]

  @typedoc """
  Where the command's `stdin` comes from. `:empty` (the default) keeps `< nul` /
  `< /dev/null`. `{:file, path}` redirects from that file, so text with newlines, quotes,
  `&`, `|`, backticks or `%VAR%` arrives intact without ever being interpolated.
  """
  @type stdin :: :empty | {:file, Path.t()}

  @doc """
  Runs a command line capturing `stdout` and `stderr` in SEPARATE streams.

  OTP ports do not expose `stderr` separately, so the line runs through a temporary shell
  script that redirects each stream to its own temporary file. The `stdin:` option feeds
  `stdin` from a file (`{:file, path}`); the content is never interpolated into a command line.
  `utf8_line: true` makes the Windows script read the line as UTF-8 (code page 65001).
  """
  @spec run_split_streams(Path.t(), String.t(), keyword()) ::
          {:ok, result()} | {:error, term()}
  def run_split_streams(root, line, opts \\ []) do
    stdin = Keyword.get(opts, :stdin, :empty)

    with {:ok, dir} <- Confinement.resolve(root, Keyword.get(opts, :dir, ".")),
         :ok <- validate_stdin(stdin) do
      max = max_output(opts)
      out = temp_path("cmd-out", "")
      err = temp_path("cmd-err", "")
      script = write_script(line, out, err, stdin, Keyword.get(opts, :utf8_line, false))

      {program, prefix} = shell()

      response =
        run_raw(dir, program, prefix ++ [for_shell(script)], [
          {:cleanup, [script, out, err | Keyword.get(opts, :cleanup, [])]},
          {:watch, [out, err]},
          {:max_output, max} | opts
        ])

      remove(script)

      case response do
        {:ok, partial} ->
          {:ok, %{partial | stdout: read_and_remove(out, max), stderr: read_and_remove(err, max)}}

        other ->
          remove(out)
          remove(err)
          other
      end
    end
  end

  defp validate_stdin(:empty), do: :ok

  defp validate_stdin({:file, path}) do
    if File.regular?(path, [:raw]) do
      :ok
    else
      {:error, {:input_file_missing, path}}
    end
  end

  # A temporary script rather than the line passed straight to the shell: `Port.open` with
  # `args:` quotes any argument containing a space, and `cmd` chokes on nested quotes. In a
  # script file the quotes belong to the file and nobody re-quotes them.
  #
  # The grouping (`( ... )` in cmd, `{ ... ; }` in sh) makes the redirections apply to the
  # whole compound line, not only to its last command. `stdin` comes from the null device by
  # default: the factory is not interactive, and a process waiting for input would stall
  # (and pollute `stderr` with warnings).
  #
  # `utf8_line: true` puts `chcp 65001` on a line of its own BEFORE the command: cmd decodes a
  # whole line before running any of it, so a `chcp` on the same line would come too late.
  defp write_script(line, out, err, stdin, utf8_line) do
    {extension, content} =
      case :os.type() do
        {:win32, _} ->
          source = stdin_source(stdin, "nul")
          code_page = if utf8_line, do: "chcp 65001 >nul\r\n", else: ""

          {".bat",
           "@echo off\r\n#{code_page}(#{line}) < #{source} > \"#{for_shell(out)}\" " <>
             "2> \"#{for_shell(err)}\"\r\n"}

        _ ->
          source = stdin_source(stdin, "/dev/null")
          {".sh", "#!/bin/sh\n{ #{line} ; } < #{source} > \"#{out}\" 2> \"#{err}\"\n"}
      end

    path = temp_path("factory-cmd", extension)
    File.write!(path, content, [:raw])
    path
  end

  defp stdin_source(:empty, null_device), do: null_device
  defp stdin_source({:file, path}, _null_device), do: "\"#{for_shell(path)}\""

  defp run_raw(dir, program, args, opts) do
    timeout = Keyword.get(opts, :timeout, @default_timeout)

    with {:ok, executable} <- locate(program) do
      start = System.monotonic_time(:millisecond)

      port =
        Port.open({:spawn_executable, executable}, [
          :binary,
          :exit_status,
          :eof,
          :hide,
          args: args,
          cd: child_dir(dir),
          env: port_env(Keyword.get(opts, :env, []))
        ])

      pid = os_pid(port)

      guarded(pid, Keyword.get(opts, :cleanup, []), fn ->
        collect(port, pid, timeout, start, [], max_output(opts), Keyword.get(opts, :watch, []))
      end)
    end
  end

  # The owner of a command is the process that called `run`. If it dies (the Stop button kills
  # the loop, the agent crashes) the port closes but the OS tree does not die with it, and the
  # temporary files stay. A guardian per command holds the OS pid and the files, monitors the
  # owner, and on `:DOWN` kills the tree and removes the files. A normal end releases it.
  defp guarded(os_pid, files, fun) do
    guardian = spawn(__MODULE__, :guard, [self(), os_pid, files])

    try do
      fun.()
    after
      send(guardian, :release)
    end
  end

  @doc false
  @spec guard(pid(), integer() | nil, [Path.t()]) :: :ok
  def guard(owner, os_pid, files) do
    # Visible to tests (no leaked guardians) without registering a name.
    Process.put(:guarded_owner, owner)
    ref = Process.monitor(owner)

    receive do
      :release ->
        :ok

      {:DOWN, ^ref, :process, _owner, _reason} ->
        _ = if os_pid, do: ProcessTree.kill(os_pid)
        Enum.each(files, &remove_after_kill/1)
    end
  end

  # The killed tree may hold the file for a moment on Windows.
  defp remove_after_kill(path, attempts \\ 20) do
    case :file.delete(path, [:raw]) do
      {:error, reason} when reason not in [:enoent] and attempts > 0 ->
        Process.sleep(100)
        remove_after_kill(path, attempts - 1)

      _ ->
        :ok
    end
  end

  # The collection loop. The `after` makes the timeout belong to the system, not the command:
  # a stuck command never sends `exit_status`.
  #
  # The command is finished when BOTH `exit_status` and `eof` have arrived, in either order.
  # The port driver may deliver the last data chunk after `exit_status` (on Windows, under
  # load); `eof` is the driver saying the pipe is closed and nothing else will come, so the
  # output is complete without guessing a time window. The overall timeout still bounds the
  # wait (a background process that inherited the pipe delays `eof` until it ends).
  #
  # Public (but `@doc false`) only so the message-ordering behaviour can be tested by building
  # the mailbox by hand.
  @doc false
  @spec collect(
          port() | reference(),
          integer() | nil,
          non_neg_integer(),
          integer(),
          [binary()],
          pos_integer(),
          [Path.t()]
        ) :: {:ok, result()}
  def collect(port, pid, timeout, start, chunks, max \\ @default_max_output, watch \\ []) do
    deadline = System.monotonic_time(:millisecond) + timeout

    ctx = %{
      port: port,
      pid: pid,
      deadline: deadline,
      start: start,
      max: max,
      watch: watch,
      timeout: timeout
    }

    gather(ctx, %{chunks: chunks, size: iodata_size(chunks), code: nil, eof?: false})
  end

  defp iodata_size(chunks), do: chunks |> Enum.map(&byte_size/1) |> Enum.sum()

  defp gather(%{port: port} = ctx, acc) do
    receive do
      {^port, {:data, data}} ->
        size = acc.size + byte_size(data)
        acc = %{acc | chunks: [data | acc.chunks], size: size}
        if size > ctx.max, do: capped(ctx, acc), else: gather(ctx, acc)

      {^port, {:exit_status, status}} ->
        finish_or_wait(ctx, %{acc | code: status})

      {^port, :eof} ->
        finish_or_wait(ctx, %{acc | eof?: true})
    after
      wait_ms(ctx) ->
        expired(ctx, acc)
    end
  end

  # With output files to watch (the captured mode) the wait is cut into short slices, because
  # nothing arrives in the mailbox while the command floods a file.
  defp wait_ms(%{deadline: deadline, watch: watch}) do
    remaining = max(deadline - System.monotonic_time(:millisecond), 0)
    if watch == [], do: remaining, else: min(remaining, @poll_ms)
  end

  defp expired(ctx, acc) do
    cond do
      System.monotonic_time(:millisecond) >= ctx.deadline ->
        chunks = drain(ctx.port, acc.chunks)
        kill(ctx.port, ctx.pid)
        {:ok, Map.put(build(nil, chunks, ctx.start, :timeout), :limit_ms, ctx.timeout)}

      watched_size(ctx.watch) > ctx.max ->
        capped(ctx, acc)

      true ->
        gather(ctx, acc)
    end
  end

  defp watched_size(files) do
    Enum.sum_by(files, fn file ->
      case size_of(file) do
        {:ok, size} -> size
        _ -> 0
      end
    end)
  end

  # Past the cap: kill the tree (as the timeout does) and keep only the head and the tail.
  defp capped(ctx, acc) do
    kill(ctx.port, ctx.pid)
    text = acc.chunks |> Enum.reverse() |> IO.iodata_to_binary() |> head_and_tail(ctx.max)
    {:ok, build(nil, [text], ctx.start, :output_cap)}
  end

  defp finish_or_wait(ctx, %{code: code, eof?: true} = acc) when code != nil do
    close(ctx.port)
    {:ok, build(code, acc.chunks, ctx.start, :normal)}
  end

  defp finish_or_wait(ctx, acc), do: gather(ctx, acc)

  defp head_and_tail(text, max) when byte_size(text) <= max, do: text

  defp head_and_tail(text, max) do
    keep = min(@keep_bytes, div(max, 2))

    binary_part(text, 0, keep) <>
      cap_marker(max) <> binary_part(text, byte_size(text) - keep, keep)
  end

  defp cap_marker(max) do
    amount =
      if rem(max, 1024 * 1024) == 0, do: "#{div(max, 1024 * 1024)} MiB", else: "#{max} bytes"

    "\n[... the command printed more than #{amount} and was stopped; the middle was dropped ...]\n"
  end

  # What is already in the mailbox, with no waiting: used only when the timeout cuts the
  # command, so what was written before the kill is not lost.
  defp drain(port, chunks) do
    receive do
      {^port, {:data, data}} -> drain(port, [data | chunks])
    after
      0 -> chunks
    end
  end

  # With the `eof` option the port stays open after the command ends.
  defp close(port) do
    if is_port(port) and Port.info(port), do: Port.close(port)
    :ok
  rescue
    ArgumentError -> :ok
  end

  defp kill(port, pid) do
    # `ProcessTree.kill/1` already logs its own failure; the port closes either way.
    _ = if pid, do: ProcessTree.kill(pid)

    # Close the port only AFTER killing the tree, or the OS pid would be lost.
    if Port.info(port), do: Port.close(port)

    :ok
  rescue
    ArgumentError -> :ok
  end

  defp build(code, chunks, start, reason) do
    %{
      code: code,
      stdout: chunks |> Enum.reverse() |> IO.iodata_to_binary(),
      stderr: "",
      duration_ms: System.monotonic_time(:millisecond) - start,
      reason: reason
    }
  end

  defp os_pid(port) do
    case Port.info(port, :os_pid) do
      {:os_pid, pid} -> pid
      _ -> nil
    end
  end

  # Since the BatBadBut fix, OTP refuses `:spawn_executable` of a `.cmd`/`.bat` with `:eacces`,
  # and on Windows `npm`, `npx`, `pnpm` and `yarn` resolve to `.cmd` shims: every Node
  # criterion and suite failed in the verifier before the command ran (Q10b, p1). The shim
  # goes through `cmd /c` instead.
  defp batch_through_cmd(executable, args) do
    if batch?(executable) do
      cmd =
        case locate("cmd") do
          {:ok, cmd} -> cmd
          {:error, _} -> "cmd.exe"
        end

      {cmd, ["/c", executable | args]}
    else
      {executable, args}
    end
  end

  defp batch?(executable),
    do: windows?() and String.downcase(Path.extname(executable)) in [".cmd", ".bat"]

  # `cmd` re-reads the line the port builds, so an argument is syntax there (`&`, `|`, `>`
  # chain, pipe or redirect; `%VAR%` expands). The tool server promises "no shell": a
  # `.cmd`/`.bat` keeps that promise by refusing, before the port opens, any argument `cmd`
  # would interpret. Real executables get their arguments literally and are not checked.
  defp check_batch_arguments(executable, args) do
    if batch?(executable) do
      case Enum.find(
             args,
             &String.contains?(&1, ["&", "|", "<", ">", "^", "%", "\"", "\r", "\n"])
           ) do
        nil -> :ok
        arg -> {:error, {:shell_metacharacters, arg}}
      end
    else
      :ok
    end
  end

  @doc """
  The absolute path of `program` on the inherited PATH, searched once and kept as `run/4`
  keeps it (FAB-503.5): `System.cmd/3` given a bare name searches the PATH again on every
  call, through `file_server_2`.
  """
  @spec executable(String.t()) :: {:ok, Path.t()} | {:error, {:executable_missing, String.t()}}
  def executable(program), do: locate(program)

  # The search walks the PATH asking the disk for each entry and extension (measured: 14 stats
  # for `git` on the bash PATH, past 70 on cmd's; a missing program, all of them). The stats are
  # raw (`find_executable/2`), and the search on the INHERITED PATH is kept (`cached_find/2`).
  # An activated PATH is the project's tool dirs followed by the inherited one: the dirs (one or
  # two, different for every root) are searched each time, and only a miss there falls to the
  # kept search.
  defp locate(program, path \\ nil)

  defp locate(program, nil), do: cached_find(program, inherited_path())

  defp locate(program, path) do
    inherited = inherited_path()

    case String.replace_suffix(path, inherited, "") do
      # Not built over the PATH of now (it changed in between): searched whole, not kept.
      ^path ->
        find(program, path)

      dirs ->
        with {:error, _} <- find(program, String.trim_trailing(dirs, path_separator())),
             do: cached_find(program, inherited)
    end
  end

  # One entry per bare program name, holding the PATH it was found on: a changed PATH misses
  # and overwrites it, so the cache is bounded by the programs the factory runs, never by the
  # roots or the PATHs it saw. A path (`./x`, `C:/t/x.bat`, temporary in the tests) is not kept.
  # The kept executable is checked to still exist with a `raw` stat, which skips the server. A
  # miss is not kept: a tool installed later must be found.
  defp cached_find(program, search_path) do
    if Path.basename(program) == program and not String.contains?(program, "\\") do
      key = {__MODULE__, :executable, program}

      kept(:persistent_term.get(key, nil), search_path) ||
        find_and_keep(key, program, search_path)
    else
      find(program, search_path)
    end
  end

  defp kept({search_path, executable}, search_path) do
    if File.regular?(executable, [:raw]), do: {:ok, executable}
  end

  defp kept(_missing_or_other_path, _search_path), do: nil

  defp find_and_keep(key, program, search_path) do
    with {:ok, executable} <- find(program, search_path) do
      :persistent_term.put(key, {search_path, executable})
      {:ok, executable}
    end
  end

  defp find(program, search_path) do
    case find_executable(program, search_path) do
      false -> {:error, {:executable_missing, program}}
      executable -> {:ok, executable}
    end
  end

  # `:os.find_executable/2` asks `file_server_2` for every PATH entry times every extension (and
  # for the current directory): a program that does not exist made ~150 calls, each one queued
  # behind every other caller of the server, and with the disk stalled `start/4` outlived a 60 s
  # test (FAB-503.8). This is the same search (same order, same answer) with raw stats.
  #
  # Public (but `@doc false`) only so it can be held against `:os.find_executable/2`.
  @doc false
  @spec find_executable(String.t(), String.t()) :: Path.t() | false
  def find_executable(program, search_path) do
    name = String.to_charlist(program)
    extensions = executable_extensions()

    found =
      case :filename.pathtype(name) do
        :relative ->
          search_path
          |> String.to_charlist()
          |> search_dirs()
          |> Enum.find_value(&verify_executable(:filename.join(&1, name), extensions))

        _absolute_or_volume ->
          verify_executable(name, extensions)
      end

    if found, do: List.to_string(found), else: false
  end

  defp executable_extensions,
    do: if(windows?(), do: [~c".exe", ~c".com", ~c".cmd", ~c".bat"], else: [~c""])

  defp verify_executable(name, extensions) do
    case Enum.find(extensions, &executable_file?(name ++ &1)) do
      nil -> as_named(name, extensions)
      extension -> name ++ extension
    end
  end

  # Windows only: a name that already ends in one of the extensions (`git.exe`) is tried as is.
  defp as_named(_name, [~c""]), do: nil

  defp as_named(name, extensions) do
    lower = :string.lowercase(name)
    if Enum.any?(extensions, &:lists.suffix(&1, lower)) and executable_file?(name), do: name
  end

  defp executable_file?(name) do
    case :file.read_file_info(name, [:raw]) do
      {:ok, info} ->
        stat = File.Stat.from_record(info)
        stat.type == :regular and Bitwise.band(stat.mode, 0o111) != 0

      {:error, _reason} ->
        false
    end
  end

  # As `:os` splits it: on Windows the current directory comes first; an empty entry is `.`; an
  # entry wrapped in quotes loses them.
  defp search_dirs(path) do
    if windows?() do
      {:ok, cwd} = :prim_file.get_cwd()
      [cwd | path |> :string.split(~c";", :all) |> Enum.map(&search_dir/1)]
    else
      path |> :string.split(~c":", :all) |> Enum.map(&search_dir/1)
    end
  end

  defp search_dir([]), do: ~c"."

  defp search_dir(entry) do
    with [?" | rest] <- Enum.reverse(entry),
         [?" | inner] <- Enum.reverse(rest) do
      inner
    else
      _unquoted -> entry
    end
  end

  defp path_separator, do: if(windows?(), do: ";", else: ":")

  # On Unix the script is passed as a FILE for `sh` to read (`sh <file>`), not run via `-c`:
  # the temporary file has no execute bit, and `sh -c <file>` would exit with 126.
  defp shell do
    case :os.type() do
      {:win32, _} -> {"cmd", ["/c"]}
      _ -> {"sh", []}
    end
  end

  # Windows `cmd` rejects `>` to a path with forward slashes, and `Path.join` produces mixed
  # separators.
  defp for_shell(path) do
    case :os.type() do
      {:win32, _} -> String.replace(path, "/", "\\")
      _ -> path
    end
  end

  # Best effort, but never silent: a leaked temporary file shows up only when the disk fills.
  # The single `:ok` return lets callers discard it without a Dialyzer warning.
  @spec remove(Path.t()) :: :ok
  defp remove(path) do
    case :file.delete(path, [:raw]) do
      :ok ->
        :ok

      {:error, :enoent} ->
        :ok

      {:error, reason} ->
        Logger.warning("could not remove temporary file #{path}: #{inspect(reason)}")
    end
  end

  # A file larger than the cap (the command flooded it before being killed) is read by its head
  # and its tail, never whole.
  defp read_and_remove(path, max) do
    content =
      case size_of(path) do
        {:ok, size} when size > max -> read_head_and_tail(path, size, max)
        _ -> read_whole(path)
      end

    remove(path)
    content
  end

  defp read_whole(path) do
    case :file.read_file(path, [:raw]) do
      {:ok, text} -> text
      _ -> ""
    end
  end

  # The size of a file without going through `file_server_2`.
  defp size_of(path) do
    case :file.read_file_info(path, [:raw]) do
      {:ok, info} -> {:ok, File.Stat.from_record(info).size}
      error -> error
    end
  end

  defp read_head_and_tail(path, size, max) do
    keep = min(@keep_bytes, div(max, 2))

    case File.open(path, [:read, :binary, :raw]) do
      {:ok, device} ->
        try do
          with {:ok, head} <- :file.pread(device, 0, keep),
               {:ok, tail} <- :file.pread(device, size - keep, keep) do
            head <> cap_marker(max) <> tail
          else
            _ -> ""
          end
        after
          File.close(device)
        end

      _ ->
        ""
    end
  end
end
