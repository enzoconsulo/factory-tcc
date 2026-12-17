defmodule Factory.Tools.CatalogEntryTest do
  @moduledoc """
  The read-only `catalog(id)` tool (FAB-707.18): right body, unknown or retired id refused,
  the request log, and its presence in the tool set of EVERY role (the gates included) without
  opening any write power.
  """

  use ExUnit.Case, async: true

  alias Factory.Agents.Tools
  alias Factory.Catalog
  alias Factory.Tools.Catalog, as: ToolCatalog
  alias Factory.Tools.CatalogEntry
  alias Factory.Tools.ReportResult

  describe "fetch/3" do
    test "returns the body of the entry, exactly as the catalog has it" do
      assert {:ok, body} = CatalogEntry.fetch("node-core", nil)
      assert body == Catalog.get("node-core").body
      assert body != ""
    end

    test "refuses an id that does not exist and lists the valid ones" do
      assert {:error, message} = CatalogEntry.fetch("no-such-entry", nil)
      assert message =~ "no-such-entry"
      assert message =~ "node-core"
    end

    test "refuses a non-string id without raising" do
      assert {:error, _} = CatalogEntry.fetch(nil, nil)
      assert {:error, _} = CatalogEntry.fetch(%{"x" => 1}, nil)
    end

    test "refuses a retired entry" do
      directory =
        Path.join(System.tmp_dir!(), "catalog-entry-#{System.unique_integer([:positive])}")

      File.mkdir_p!(directory)
      on_exit(fn -> File.rm_rf(directory) end)

      File.write!(
        Path.join(directory, "old.md"),
        "---\nid: old\nretired: yes\n---\n\nbody of a retired entry\n"
      )

      assert {:error, _} = CatalogEntry.fetch("old", nil, directory: directory)
    end

    test "records the served ids in order, once each; refusals are not recorded" do
      {:ok, log} = CatalogEntry.start_log()

      CatalogEntry.fetch("node-core", log)
      CatalogEntry.fetch("nope", log)
      CatalogEntry.fetch("interface", log)
      CatalogEntry.fetch("node-core", log)

      assert CatalogEntry.requested(log) == ["node-core", "interface"]
      CatalogEntry.stop_log(log)
    end
  end

  describe "the tool in the role catalog" do
    test "every role gets it, and its power is :read" do
      for role <- ToolCatalog.roles() do
        {:ok, tools} = ToolCatalog.for_role(role)
        assert %{power: :read} = tools["catalog"], "#{role} lacks the catalog tool"
      end
    end

    test "the gates still cannot write" do
      refute ToolCatalog.can_write?("verifier")
      refute ToolCatalog.can_write?("reviewer")
    end

    test "Agents.Tools binds it for every role and it serves the entry body" do
      {:ok, collector} = ReportResult.start_collector()
      {:ok, log} = CatalogEntry.start_log()

      for role <- ToolCatalog.roles() do
        assert {:ok, tools} = Tools.build(role, ".", [], collector, catalog_log: log)
        assert is_function(tools["catalog"], 2)
      end

      {:ok, tools} = Tools.build("reviewer", ".", [], collector, catalog_log: log)
      assert {:ok, body} = tools["catalog"].(%{"id" => "interface"}, ".")
      assert body == Catalog.get("interface").body
      assert {:error, _} = tools["catalog"].(%{"id" => "nope"}, ".")
      assert CatalogEntry.requested(log) == ["interface"]
    end
  end
end
