defmodule Factory.CatalogTest do
  @moduledoc """
  Locks the curated specialist catalog: the 4 real entries pass, and each format defect
  (missing field, wrong id, body outside the range, absence from the INDEX) yields the
  matching problem — never a silent rewrite of the curated content.
  """

  use ExUnit.Case, async: true

  alias Factory.Catalog

  setup do
    directory = Path.join(System.tmp_dir!(), "catalog-#{System.unique_integer([:positive])}")
    File.mkdir_p!(directory)
    on_exit(fn -> File.rm_rf(directory) end)
    {:ok, directory: directory}
  end

  defp words(n) when n > 0, do: Enum.map_join(1..n, " ", fn i -> "word#{i}" end)

  defp entry(fields, body_words \\ 250) do
    frontmatter = Enum.map_join(fields, "\n", fn {key, value} -> "#{key}: #{value}" end)

    "---\n#{frontmatter}\n---\n\n## Section\n\n#{words(body_words)}\n"
  end

  defp write(directory, name, content) do
    File.write!(Path.join(directory, name), content)
  end

  @valid_fields %{
    id: "example",
    version: 1,
    origin: "\"test\"",
    license: "\"own\"",
    reviewed: "2026-10-26",
    "remove-when": "\"never\"",
    proof: "\"mix test\""
  }

  defp index_with(ids) do
    rows = Enum.map(ids, &"| `#{&1}` | use | proof |")
    "# Catalog\n\n| id | when to use | proof |\n|---|---|---|\n" <> Enum.join(rows, "\n")
  end

  describe "the project's real catalog" do
    test "the 38 real entries pass without problems" do
      entries = Catalog.list()

      assert Enum.map(entries, & &1.id) ==
               ~w[a11y-wcag api-design ci-github-actions cli-design data-analysis deck-design design-system docker-compose document elixir-phoenix expo-react-native go-core interface interface-desktop interface-mobile interface-terminal legacy-change-safety market-feasibility motion-ui node-core
                  observability-logs playwright-e2e postgres-performance product-capability python-fastapi python-pptx python-pytest react-typescript
                  requirements-stories rust-core security-audit seo-conversion smallest-change sql-ecto user-personas visual-craft web-performance web-security-owasp]

      for entry <- entries do
        assert Catalog.validate(entry) == [],
               "#{entry.id}: #{inspect(Catalog.validate(entry))}"
      end
    end

    test "expo-react-native tells the builder the jest timeout a cold checkout needs" do
      assert Catalog.get("expo-react-native").body =~ "## Tests"
      assert Catalog.get("expo-react-native").body =~ "testTimeout: 30000"
    end

    test "expo-react-native says how a test uses the exported app" do
      body = Catalog.get("expo-react-native").body
      assert body =~ "globalSetup"
      assert body =~ "--output-dir"
    end

    test "mix factory.catalog would find zero problems" do
      assert Catalog.validate_catalog() == []
    end
  end

  describe "list/1 and get/2 in a configurable directory" do
    test "list ignores INDEX.md and orders by id", %{directory: directory} do
      write(directory, "zebra.md", entry(Map.put(@valid_fields, :id, "zebra")))
      write(directory, "bee.md", entry(Map.put(@valid_fields, :id, "bee")))
      write(directory, "INDEX.md", index_with(["zebra", "bee"]))

      ids = [directory: directory] |> Catalog.list() |> Enum.map(& &1.id)
      assert ids == ["bee", "zebra"]
    end

    test "get returns the entry by id, or nil", %{directory: directory} do
      write(directory, "example.md", entry(@valid_fields))
      write(directory, "INDEX.md", index_with(["example"]))

      assert %{id: "example"} = Catalog.get("example", directory: directory)
      assert Catalog.get("does-not-exist", directory: directory) == nil
    end
  end

  describe "list/1 is cached per directory and follows the files" do
    test "an unchanged directory is not read again; a touched file, a new file or a removed one is",
         %{directory: directory} do
      path = Path.join(directory, "example.md")
      write(directory, "example.md", entry(@valid_fields))
      %{mtime: mtime} = File.stat!(path, time: :posix)

      [first] = Catalog.list(directory: directory)
      assert first.body =~ "word1"

      # same size, same mtime: only a cache hit can still show the old body
      File.write!(path, String.replace(File.read!(path), "word1 ", "WORD1 "))
      File.touch!(path, mtime)
      assert [%{body: body}] = Catalog.list(directory: directory)
      assert body =~ "word1 "
      refute body =~ "WORD1 "

      # a new mtime invalidates it
      File.touch!(path, mtime + 5)
      assert [%{body: changed}] = Catalog.list(directory: directory)
      assert changed =~ "WORD1 "

      write(directory, "other.md", entry(Map.put(@valid_fields, :id, "other")))

      assert ["example", "other"] ==
               directory |> then(&Catalog.list(directory: &1)) |> Enum.map(& &1.id)

      File.rm!(Path.join(directory, "other.md"))
      assert ["example"] == Enum.map(Catalog.list(directory: directory), & &1.id)
    end
  end

  describe "validate/2 — format defects" do
    test "a correct entry yields no problem", %{directory: directory} do
      write(directory, "example.md", entry(@valid_fields))
      write(directory, "INDEX.md", index_with(["example"]))

      [entry] = Catalog.list(directory: directory)
      assert Catalog.validate(entry, directory: directory) == []
    end

    test "a missing origin field yields the matching problem", %{directory: directory} do
      write(directory, "example.md", entry(Map.delete(@valid_fields, :origin)))
      write(directory, "INDEX.md", index_with(["example"]))

      [entry] = Catalog.list(directory: directory)
      problems = Catalog.validate(entry, directory: directory)

      assert Enum.any?(problems, &(&1 =~ "origin"))
    end

    test "an id different from the file name yields the matching problem", %{
      directory: directory
    } do
      write(directory, "example.md", entry(Map.put(@valid_fields, :id, "other-id")))
      write(directory, "INDEX.md", index_with(["example"]))

      [entry] = Catalog.list(directory: directory)
      problems = Catalog.validate(entry, directory: directory)

      assert Enum.any?(problems, &(&1 =~ "does not match the file name"))
    end

    test "a body under 200 words yields the matching problem", %{directory: directory} do
      write(directory, "example.md", entry(@valid_fields, 50))
      write(directory, "INDEX.md", index_with(["example"]))

      [entry] = Catalog.list(directory: directory)
      problems = Catalog.validate(entry, directory: directory)

      assert Enum.any?(problems, &(&1 =~ "below the minimum"))
    end

    test "a body over 450 words yields the matching problem", %{directory: directory} do
      write(directory, "example.md", entry(@valid_fields, 500))
      write(directory, "INDEX.md", index_with(["example"]))

      [entry] = Catalog.list(directory: directory)
      problems = Catalog.validate(entry, directory: directory)

      assert Enum.any?(problems, &(&1 =~ "above the maximum"))
    end

    test "an entry missing from the INDEX.md table yields the matching problem", %{
      directory: directory
    } do
      write(directory, "example.md", entry(@valid_fields))
      write(directory, "INDEX.md", index_with(["another-entry"]))

      [entry] = Catalog.list(directory: directory)
      problems = Catalog.validate(entry, directory: directory)

      assert Enum.any?(problems, &(&1 =~ "is not listed in the INDEX.md table"))
    end
  end

  describe "validate_catalog/1 — the INDEX side that has no file" do
    test "an id in the INDEX without a matching file yields a problem", %{directory: directory} do
      write(directory, "example.md", entry(@valid_fields))
      write(directory, "INDEX.md", index_with(["example", "ghost"]))

      problems = Catalog.validate_catalog(directory: directory)

      assert Enum.any?(problems, fn {_file, problem} ->
               problem =~ "`ghost`" and problem =~ "does not exist"
             end)
    end

    test "a correct catalog yields no problems", %{directory: directory} do
      write(directory, "example.md", entry(@valid_fields))
      write(directory, "INDEX.md", index_with(["example"]))

      assert Catalog.validate_catalog(directory: directory) == []
    end
  end

  describe "labels" do
    test "labels/1 splits the comma-separated field, trimmed; absent means empty", %{
      directory: directory
    } do
      write(
        directory,
        "a.md",
        entry(Map.merge(@valid_fields, %{id: "a", labels: "react, typescript"}))
      )

      write(directory, "b.md", entry(Map.put(@valid_fields, :id, "b")))

      assert Catalog.labels(Catalog.get("a", directory: directory)) == ~w(react typescript)
      assert Catalog.labels(Catalog.get("b", directory: directory)) == []
    end

    test "an empty labels field or an item outside [a-z0-9-]+ is a format problem", %{
      directory: directory
    } do
      write(directory, "INDEX.md", index_with(["a", "b"]))
      write(directory, "a.md", entry(Map.merge(@valid_fields, %{id: "a", labels: ","})))
      write(directory, "b.md", entry(Map.merge(@valid_fields, %{id: "b", labels: "React, ok"})))

      problems = Catalog.validate_catalog(directory: directory)

      assert Enum.any?(problems, fn {file, p} -> file == "a.md" and p =~ "present but empty" end)
      assert Enum.any?(problems, fn {file, p} -> file == "b.md" and p =~ "outside [a-z0-9-]+" end)
    end

    test "retired?/1 reads `retired: yes`", %{directory: directory} do
      write(directory, "a.md", entry(Map.merge(@valid_fields, %{id: "a", retired: "yes"})))
      assert Catalog.retired?(Catalog.get("a", directory: directory))
      refute Catalog.retired?(%{fields: %{}})
    end

    # INVARIANT for whoever adds an entry: every real entry declares `labels`, in the format
    # above. An entry without labels is never selected by stack, so it would be dead weight.
    test "every real catalog entry declares at least one label" do
      for entry <- Catalog.list() do
        assert Catalog.labels(entry) != [], "#{entry.id} has no `labels` field"
      end
    end
  end
end
