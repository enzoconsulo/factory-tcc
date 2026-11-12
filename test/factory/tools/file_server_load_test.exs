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
