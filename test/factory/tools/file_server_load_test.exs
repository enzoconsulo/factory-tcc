defmodule Factory.Tools.FileServerLoadTest do
  @moduledoc """
  The file tools must not queue on `file_server_2`, the single process every non-`raw` `:file.*`
  call goes through: agents listing files and running commands share it in the same VM, and
  under load its queue held 81 messages, with one operation occupying it for ~3.4 s (FAB-503.5).

  The calls are counted by tracing what the server receives. Only calls made by THIS process
  count, so a background process of the application touching the disk does not move the number.
  Synchronous on purpose: a trace on a shared process belongs to one test at a time.
  """

  use ExUnit.Case, async: false

  alias Factory.Tools.Command
  alias Factory.Tools.Files

  @moduletag :capture_log

  setup do
    root =
      Path.join([
        File.cwd!(),
        "_build",
        "test",
        "tmp",
        "fsload-#{System.unique_integer([:positive])}"
      ])

    File.mkdir_p!(root)
    on_exit(fn -> File.rm_rf(root) end)
    {:ok, root: root}
  end

  # Measured before FAB-503.5: 5633 calls for 410 files (~14 per path), because the confinement
  # resolved the root again for every path and asked the server for each link component. What is
  # left (~420) is the wildcard walking the directories.
  test "listing ~400 files stays far below one server call per path component", %{root: root} do
    for dir <- 1..20 do
      File.mkdir_p!(Path.join(root, "lib/d#{dir}"))

      for n <- 1..20,
          do: File.write!(Path.join(root, "lib/d#{dir}/f#{n}.ex"), "x")
    end

    {calls, {:ok, items}} = file_server_calls(fn -> Files.list(root) end)

    assert length(items) == 400
    assert calls <= 600, "Files.list of 400 files made #{calls} file_server calls"
  end

  # Measured before FAB-503.5: 95 calls for one `git stash list` (14 of them only to find `git`
  # on the bash PATH, past 70 on cmd's). The first run fills the executable cache.
  test "a git command makes only a handful of server calls", %{root: root} do
    assert {:ok, %{reason: :normal}} = Command.run(root, "git", ["stash", "list"])

    {calls, result} = file_server_calls(fn -> Command.run(root, "git", ["stash", "list"]) end)

    assert {:ok, %{reason: :normal}} = result
    assert calls <= 20, "Command.run of git made #{calls} file_server calls"
  end

  # Measured before FAB-503.5: `System.tmp_dir!/0` stat'd TMPDIR, TEMP and TMP through the server
  # for every temporary path, and a command builds two or three; 27k calls in the whole suite.
  # The first path of the VM keeps the directory; the next ones only check it, raw.
  test "a temporary path makes no server call" do
    Command.temp_path("fsload", ".txt")
    {calls, path} = file_server_calls(fn -> Command.temp_path("fsload", ".txt") end)

    assert path == Path.join(System.tmp_dir!(), Path.basename(path))
    assert calls == 0, "Command.temp_path made #{calls} file_server calls"
  end

  # FAB-503.8: a program that does not exist walks the whole PATH (every entry times every
  # PATHEXT extension), and through `file_server_2` that was one call per try, so a stalled disk
  # held `Command.start/4` past the test's 60 s. The search reads the disk raw.
  test "a missing program costs at most 2 server calls in start/4 and run/4", %{root: root} do
    program = "no-such-binary-#{System.unique_integer([:positive])}"

    {calls, result} = file_server_calls(fn -> Command.start(root, program, []) end)
    assert {:error, {:executable_missing, ^program}} = result
    assert calls <= 2, "Command.start of a missing program made #{calls} file_server calls"

    {calls, result} = file_server_calls(fn -> Command.run(root, program, []) end)
    assert {:error, {:executable_missing, ^program}} = result
    assert calls <= 2, "Command.run of a missing program made #{calls} file_server calls"
  end

  test "the raw search answers what :os.find_executable/2 answers", %{root: root} do
    bin = Path.join(root, "node_modules/.bin")
    File.mkdir_p!(bin)
    tool = "fsloadraw#{System.unique_integer([:positive])}"
    write_tool!(bin, tool, "raw")
    inherited = List.to_string(:os.getenv(~c"PATH", ~c""))
    separator = if match?({:win32, _}, :os.type()), do: ";", else: ":"
    activated = String.replace(bin, "/", if(separator == ";", do: "\\", else: "/"))
    activated = activated <> separator <> inherited
    extension = if separator == ";", do: ".exe", else: ""

    cases = [
      {"git", inherited},
      {"node", inherited},
      {"git" <> extension, inherited},
      {tool, activated},
      {"no-such-binary-xyz", inherited},
      {Path.join(bin, tool), ""}
    ]

    for {program, search_path} <- cases do
      expected =
        case :os.find_executable(String.to_charlist(program), String.to_charlist(search_path)) do
          false -> false
          found -> List.to_string(found)
        end

      assert Command.find_executable(program, search_path) == expected, program
    end

    assert Command.find_executable(tool, activated) != false
  end

  # The executable cache is one entry per program name: a root with its own tool dirs
  # (`activate: true`) searches them each time and never adds an entry of its own, so a run over
  # many temporary roots (tests, worktrees) does not grow it.
  test "activated roots find their own tool and do not grow the executable cache", %{root: root} do
    tool = "fsloadtool#{System.unique_integer([:positive])}"

    results =
      for n <- 1..5 do
        project = Path.join(root, "p#{n}")
        bin = Path.join(project, "node_modules/.bin")
        File.mkdir_p!(bin)
        write_tool!(bin, tool, "marker#{n}")

        {:ok, tool_run} = Command.run(project, tool, [], activate: true)
        {:ok, git_run} = Command.run(project, "git", ["--version"], activate: true)
        {String.trim(tool_run.stdout), git_run.code, cache_entries()}
      end

    assert Enum.map(results, &elem(&1, 0)) == Enum.map(1..5, &"marker#{&1}")
    assert Enum.all?(results, &(elem(&1, 1) == 0))
    assert results |> Enum.map(&elem(&1, 2)) |> Enum.uniq() |> length() == 1
  end

  # Measured in the final pass on a project with a small node_modules (14 618 paths, 13 745 of
  # them under ignored directories): `search` with its default pattern took 10.6 s and
  # `list("**/*.tsx")` 3.7 s, against 0.1 s for a pattern that stays out of them. The walk entered
  # every ignored directory only for its paths to be dropped afterwards.
  test "listing and searching never enter an ignored directory the pattern does not name",
       %{root: root} do
    File.mkdir_p!(Path.join(root, "src"))
    File.write!(Path.join(root, "src/app.js"), "useState")
    # A FILE named like an ignored directory is still the project's own.
    File.write!(Path.join(root, "build"), "useState")

    for n <- 1..30 do
      File.mkdir_p!(Path.join(root, "node_modules/pkg#{n}/lib"))
      File.write!(Path.join(root, "node_modules/pkg#{n}/lib/index.js"), "useState")
    end

    {visits, {:ok, listed}} = directory_visits(fn -> Files.list(root, "**/*") end)
    assert listed == ["build", "src/app.js"]
    assert inside(visits, "node_modules") == []

    {visits, {:ok, hits}} = directory_visits(fn -> Files.search(root, "useState") end)
    assert Enum.map(hits, &elem(&1, 0)) == ["build", "src/app.js"]
    assert inside(visits, "node_modules") == []

    # A pattern that names the directory walks it, as before.
    assert {:ok, ["node_modules/pkg1/lib/index.js"]} =
             Files.list(root, "node_modules/pkg1/**/*.js")
  end

  defp inside(visits, name), do: Enum.filter(visits, &(name in Path.split(&1)))

  # The directories the walk listed (`RawWildcard.list_dir/1`, called by `:filelib`), in order.
  # A process does not receive the trace of its own calls: the walk runs in another one.
  defp directory_visits(fun) do
    pattern = {Factory.Index.RawWildcard, :list_dir, 1}
    # A pattern only takes hold on a loaded module.
    Code.ensure_loaded!(Factory.Index.RawWildcard)
    1 = :erlang.trace_pattern(pattern, true, [:global])
    me = self()

    walker =
      spawn_link(fn ->
        receive do
          :go -> send(me, {:walked, self(), fun.()})
        end

        receive do
          :done -> :ok
        end
      end)

    1 = :erlang.trace(walker, true, [:call])
    send(walker, :go)

    result =
      receive do
        {:walked, ^walker, result} -> result
      after
        30_000 -> flunk("the walk did not end")
      end

    ref = :erlang.trace_delivered(walker)

    receive do
      {:trace_delivered, ^walker, ^ref} -> :ok
    end

    send(walker, :done)
    :erlang.trace_pattern(pattern, false, [:global])
    {visited([]), result}
  end

  defp visited(acc) do
    receive do
      {:trace, _pid, :call, {Factory.Index.RawWildcard, :list_dir, [dir]}} ->
        visited([IO.chardata_to_string(dir) | acc])
    after
      0 -> Enum.reverse(acc)
    end
  end

  defp write_tool!(bin, tool, marker) do
    if match?({:win32, _}, :os.type()) do
      File.write!(Path.join(bin, tool <> ".cmd"), "@echo #{marker}\r\n")
    else
      file = Path.join(bin, tool)
      File.write!(file, "#!/bin/sh\necho #{marker}\n")
      File.chmod!(file, 0o755)
    end
  end

  defp cache_entries do
    Enum.count(:persistent_term.get(), &match?({{Command, :executable, _}, _}, &1))
  end

  defp file_server_calls(fun) do
    server = Process.whereis(:file_server_2)
    1 = :erlang.trace(server, true, [:receive])

    result =
      try do
        fun.()
      after
        :erlang.trace(server, false, [:receive])
      end

    ref = :erlang.trace_delivered(server)

    receive do
      {:trace_delivered, ^server, ^ref} -> :ok
    end

    {count(server, 0), result}
  end

  defp count(server, n) do
    me = self()

    receive do
      {:trace, ^server, :receive, {:"$gen_call", {^me, _tag}, _request}} -> count(server, n + 1)
      {:trace, ^server, :receive, _other} -> count(server, n)
    after
      0 -> n
    end
  end
end
