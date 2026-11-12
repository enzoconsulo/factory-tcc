defmodule Factory.Index.FileServerCallsTest do
  @moduledoc """
  The catalog and the code map are read in every dispatch, and must not queue on
  `file_server_2`: in the whole suite their non-raw calls (a stat per catalog file, the wildcard
  walk and a `File.regular?/1` per path of the map) left three tests waiting 60 s in the server's
  queue (FAB-503.5).

  Counted like `Factory.Tools.FileServerLoadTest`: only calls made by THIS process count.
  Synchronous on purpose: a trace on a shared process belongs to one test at a time.
  """

  use ExUnit.Case, async: false

  alias Factory.Catalog
  alias Factory.Index.CodeMap

  setup do
    root =
      Path.join([
        File.cwd!(),
        "_build",
        "test",
        "tmp",
        "fscalls-#{System.unique_integer([:positive])}"
      ])

    File.mkdir_p!(root)
    on_exit(fn -> File.rm_rf(root) end)
    {:ok, root: root}
  end

  # Measured before FAB-503.5: 38 calls for 12 entries, a cold list and a cached one (a stat per
  # file each time, a read per file the first). A non-raw `file_stamp` alone puts back 24.
  test "listing the catalog, cold and cached, makes no file_server call", %{root: root} do
    for n <- 1..12 do
      File.write!(Path.join(root, "entry-#{n}.md"), "---\nid: entry-#{n}\n---\nbody #{n}\n")
    end

    File.write!(Path.join(root, "INDEX.md"), "| `entry-1` | x |\n")

    {calls, {cold, cached}} =
      file_server_calls(fn -> {Catalog.list(directory: root), Catalog.list(directory: root)} end)

    assert length(cold) == 12
    assert cached == cold
    assert calls <= 2, "Catalog.list made #{calls} file_server calls"
  end

  # Measured before FAB-503.5: 118 calls for 24 modules in 4 directories plus a module-less map.
  # The non-raw wildcard of `extract` alone puts back 30; a non-raw `File.regular?`, 31.
  test "extracting the map of a small project makes no file_server call", %{root: root} do
    for dir <- 1..4, n <- 1..6 do
      path = Path.join(root, "lib/d#{dir}/m#{n}.ex")
      File.mkdir_p!(Path.dirname(path))
      File.write!(path, "defmodule D#{dir}.M#{n} do\n  @moduledoc \"m\"\n  def f, do: 1\nend\n")
    end

    File.mkdir_p!(Path.join(root, "src"))
    File.write!(Path.join(root, "src/app.js"), "x")

    {calls, {modules, files_map}} =
      file_server_calls(fn ->
        {CodeMap.extract(root: root),
         [root: root, patterns: ["nothing/*.ex"]]
         |> CodeMap.extract()
         |> CodeMap.render(root: root)}
      end)

    assert length(modules) == 24
    assert files_map =~ "- `src/app.js`\n"
    assert calls <= 2, "CodeMap.extract made #{calls} file_server calls"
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
