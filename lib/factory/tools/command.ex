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

  It uses `Port` with `:spawn_executable` rather than `System.cmd/3`, because only a port
  exposes the OS pid needed to kill the tree.
  """

  require Logger

  alias Factory.Tools.Confinement
  alias Factory.Tools.ProcessTree

  @default_timeout 120_000

  @typedoc "Why the command ended."
  @type reason :: :normal | :timeout | :cancelled

  @type result :: %{
          code: integer() | nil,
          stdout: String.t(),
          stderr: String.t(),
          duration_ms: non_neg_integer(),
          reason: reason()
        }

  @doc "The default timeout, in milliseconds (two minutes)."
  @spec default_timeout() :: pos_integer()
  def default_timeout, do: @default_timeout

  @doc """
  Runs `program` with `args` inside `root`.

  The working directory is ALWAYS the project root resolved by the confinement, never the
  factory root.
  """
  @spec run(Path.t(), String.t(), [String.t()], keyword()) ::
          {:ok, result()} | {:error, term()}
  def run(root, program, args \\ [], opts \\ []) do
    timeout = Keyword.get(opts, :timeout, @default_timeout)

    with {:ok, dir} <- Confinement.resolve(root, Keyword.get(opts, :dir, ".")),
         path = activated_path(root, opts),
         {:ok, executable} <- locate(program, path) do
      start = System.monotonic_time(:millisecond)
      {executable, args} = batch_through_cmd(executable, args)

      port =
        Port.open({:spawn_executable, executable}, [
          :binary,
          :exit_status,
          :hide,
          :stderr_to_stdout,
          args: args,
          cd: dir,
          env: env_for(path)
        ])

      pid = os_pid(port)
      guarded(pid, [], fn -> collect(port, pid, timeout, start, []) end)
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
    |> Enum.filter(&File.dir?/1)
  end

  # `activate: true` prefixes the project tool dirs to the PATH of the CHILD only (the command
  # itself is never rewritten); `nil` keeps the inherited PATH untouched.
  defp activated_path(root, opts) do
    case Keyword.get(opts, :activate, false) && project_tool_dirs(root) do
      dirs when dirs in [false, []] ->
        nil

      dirs ->
        separator = if match?({:win32, _}, :os.type()), do: ";", else: ":"
        Enum.join(Enum.map(dirs, &native/1) ++ [inherited_path()], separator)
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
  """
  @spec run_split_streams(Path.t(), String.t(), keyword()) ::
          {:ok, result()} | {:error, term()}
  def run_split_streams(root, line, opts \\ []) do
    stdin = Keyword.get(opts, :stdin, :empty)

    with {:ok, dir} <- Confinement.resolve(root, Keyword.get(opts, :dir, ".")),
         :ok <- validate_stdin(stdin) do
      mark = System.unique_integer([:positive])
      out = Path.join(System.tmp_dir!(), "cmd-out-#{mark}")
      err = Path.join(System.tmp_dir!(), "cmd-err-#{mark}")
      script = write_script(mark, line, out, err, stdin)

      {program, prefix} = shell()

      response =
        run_raw(dir, program, prefix ++ [for_shell(script)], [
          {:cleanup, [script, out, err | Keyword.get(opts, :cleanup, [])]} | opts
        ])

      remove(script)

      case response do
        {:ok, partial} ->
          {:ok, %{partial | stdout: read_and_remove(out), stderr: read_and_remove(err)}}

        other ->
          remove(out)
          remove(err)
          other
      end
    end
  end

  defp validate_stdin(:empty), do: :ok

  defp validate_stdin({:file, path}) do
    if File.regular?(path) do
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
  defp write_script(mark, line, out, err, stdin) do
    {extension, content} =
      case :os.type() do
        {:win32, _} ->
          source = stdin_source(stdin, "nul")

          {".bat",
           "@echo off\r\n(#{line}) < #{source} > \"#{for_shell(out)}\" " <>
             "2> \"#{for_shell(err)}\"\r\n"}

        _ ->
          source = stdin_source(stdin, "/dev/null")
          {".sh", "#!/bin/sh\n{ #{line} ; } < #{source} > \"#{out}\" 2> \"#{err}\"\n"}
      end

    path = Path.join(System.tmp_dir!(), "factory-cmd-#{mark}#{extension}")
    File.write!(path, content)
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
          :hide,
          args: args,
          cd: dir
        ])

      pid = os_pid(port)

      guarded(pid, Keyword.get(opts, :cleanup, []), fn ->
        collect(port, pid, timeout, start, [])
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
    case File.rm(path) do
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
  # Public (but `@doc false`) only so the message-ordering behaviour can be tested by building
  # the mailbox by hand.
  @doc false
  @spec collect(port() | reference(), integer() | nil, non_neg_integer(), integer(), [binary()]) ::
          {:ok, result()}
  def collect(port, pid, timeout, start, chunks) do
    receive do
      {^port, {:data, data}} ->
        collect(port, pid, timeout, start, [data | chunks])

      {^port, {:exit_status, code}} ->
        {:ok, build(code, drain(port, chunks), start, :normal)}
    after
      timeout ->
        chunks = drain(port, chunks)
        kill(port, pid)
        {:ok, build(nil, chunks, start, :timeout)}
    end
  end

  # On Windows the port driver does not guarantee that the last data chunk arrives before
  # `exit_status`; under load stdout came back empty. This short window always ends.
  @drain_window_ms 50

  defp drain(port, chunks) do
    receive do
      {^port, {:data, data}} ->
        drain(port, [data | chunks])
    after
      @drain_window_ms -> chunks
    end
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
    if match?({:win32, _}, :os.type()) and
         String.downcase(Path.extname(executable)) in [".cmd", ".bat"] do
      {System.find_executable("cmd") || "cmd.exe", ["/c", executable | args]}
    else
      {executable, args}
    end
  end

  defp locate(program, path \\ nil) do
    found =
      if path do
        case :os.find_executable(String.to_charlist(program), String.to_charlist(path)) do
          false -> nil
          charlist -> List.to_string(charlist)
        end
      else
        System.find_executable(program)
      end

    case found do
      nil -> {:error, {:executable_missing, program}}
      executable -> {:ok, executable}
    end
  end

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
    case File.rm(path) do
      :ok ->
        :ok

      {:error, :enoent} ->
        :ok

      {:error, reason} ->
        Logger.warning("could not remove temporary file #{path}: #{inspect(reason)}")
    end
  end

  defp read_and_remove(path) do
    content =
      case File.read(path) do
        {:ok, text} -> text
        _ -> ""
      end

    remove(path)
    content
  end
end
