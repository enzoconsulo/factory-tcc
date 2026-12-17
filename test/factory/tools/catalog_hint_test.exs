defmodule Factory.Tools.CatalogHintTest do
  @moduledoc """
  Lever L3 (FAB-707.23): the contextual hint on read/write/edit results, once per entry per
  dispatch, in the agent loop's bound tools and in the CLI's `ToolServer`.
  """

  use ExUnit.Case, async: true

  alias Factory.Agents.Tools
  alias Factory.Provider.ClaudeCLI.ToolServer
  alias Factory.Tasks.Area
  alias Factory.Tools.CatalogEntry
  alias Factory.Tools.ReportResult

  setup do
    root = Path.join(System.tmp_dir!(), "catalog-hint-#{System.unique_integer([:positive])}")
    File.mkdir_p!(Path.join(root, "src"))
    File.write!(Path.join(root, "src/a.js"), "let a = 1")
    File.write!(Path.join(root, "src/b.js"), "let b = 2")
    File.write!(Path.join(root, "src/App.tsx"), "export {}")
    {:ok, collector} = ReportResult.start_collector()
    {:ok, log} = CatalogEntry.start_log()
    on_exit(fn -> File.rm_rf(root) end)
    {:ok, root: root, collector: collector, log: log}
  end

  defp tools(ctx, opts \\ []) do
    base = [catalog_log: ctx.log, levers: [:l3], hints: %{injected: [], stack: ["node"]}]
    areas = Enum.map(["src/a.js", "src/b.js", "src/App.tsx"], &%Area{path: &1})

    {:ok, tools} =
      Tools.build("builder", ctx.root, areas, ctx.collector, Keyword.merge(base, opts))

    tools
  end

  @hint "Catalog entry `node-core` applies to this file: call catalog(\"node-core\") before changing it."

  test "a read of a file in the stack carries the hint, once per entry per dispatch", ctx do
    tools = tools(ctx)

    assert {:ok, "let a = 1\n\n" <> @hint} = tools["read"].(%{"path" => "src/a.js"}, ctx.root)
    # a second touch, of ANY file, says nothing more about the same entry
    assert {:ok, "let b = 2"} = tools["read"].(%{"path" => "src/b.js"}, ctx.root)
    assert {:ok, "let a = 1"} = tools["read"].(%{"path" => "src/a.js"}, ctx.root)
  end

  test "write and edit carry the hint too; the area-glob entry hints on its own file", ctx do
    tools = tools(ctx)

    assert {:ok, result} = tools["write"].(%{"path" => "src/b.js", "content" => "x"}, ctx.root)
    assert result =~ @hint

    assert {:ok, result} =
             tools["edit"].(
               %{"path" => "src/App.tsx", "target" => "{}", "new" => "{ }"},
               ctx.root
             )

    assert result =~ "Catalog entry `interface` applies"
    refute result =~ "node-core"
  end

  # FAB-707.37 (R-U3b): the hint asks `Selection.for_path/3` with the project's surface.
  test "on the none surface an .html file gives no interface hint; without a surface it does",
       ctx do
    File.write!(Path.join(ctx.root, "index.html"), "<p>hi</p>")

    none = tools(ctx, hints: %{injected: [], stack: [], surface: :none})
    assert {:ok, "<p>hi</p>"} = none["read"].(%{"path" => "index.html"}, ctx.root)

    {:ok, log} = CatalogEntry.start_log()
    web = tools(%{ctx | log: log}, hints: %{injected: [], stack: []})
    assert {:ok, result} = web["read"].(%{"path" => "index.html"}, ctx.root)
    assert result =~ "Catalog entry `interface` applies"
  end

  test "no hint for an entry already injected", ctx do
    tools = tools(ctx, hints: %{injected: ["node-core"], stack: ["node"]})
    assert {:ok, "let a = 1"} = tools["read"].(%{"path" => "src/a.js"}, ctx.root)
  end

  test "no hint for an entry the agent already requested", ctx do
    tools = tools(ctx)
    assert {:ok, _body} = tools["catalog"].(%{"id" => "node-core"}, ctx.root)
    assert {:ok, "let a = 1"} = tools["read"].(%{"path" => "src/a.js"}, ctx.root)
  end

  test "the lever off, or no hints context, leaves every result byte-for-byte", ctx do
    off = tools(ctx, levers: [:l1, :l2])
    assert {:ok, "let a = 1"} = off["read"].(%{"path" => "src/a.js"}, ctx.root)

    none = tools(ctx, hints: nil)
    assert {:ok, "let a = 1"} = none["read"].(%{"path" => "src/a.js"}, ctx.root)
  end

  test "an error passes through; search and list are not hinted", ctx do
    tools = tools(ctx)
    assert {:error, :file_missing} = tools["read"].(%{"path" => "src/none.js"}, ctx.root)

    assert {:ok, [{"src/a.js", 1, "let a = 1"}]} =
             tools["search"].(%{"text" => "a = 1"}, ctx.root)

    assert {:ok, _files} = tools["list"].(%{}, ctx.root)
    # none of those used up the hint
    assert {:ok, "let a = 1\n\n" <> _} = tools["read"].(%{"path" => "src/a.js"}, ctx.root)
  end

  test "the hint is recorded in the log, apart from the requests", ctx do
    tools = tools(ctx)
    tools["read"].(%{"path" => "src/a.js"}, ctx.root)
    assert CatalogEntry.hinted(ctx.log) == ["node-core"]
    assert CatalogEntry.requested(ctx.log) == []
  end

  test "the same bound tools reach the CLI through the ToolServer", ctx do
    {:ok, session} = ToolServer.open(root: ctx.root, tools: tools(ctx), max_actions: 5)
    on_exit(fn -> ToolServer.close(session) end)

    call = fn id, path ->
      ToolServer.handle(session.agent, %{
        "jsonrpc" => "2.0",
        "id" => id,
        "method" => "tools/call",
        "params" => %{"name" => "read", "arguments" => %{"path" => path}}
      })
    end

    first = inspect(call.(1, "src/a.js"))
    assert first =~ "let a = 1"
    assert first =~ "Catalog entry `node-core` applies"
    refute inspect(call.(2, "src/b.js")) =~ "Catalog entry"
  end
end
