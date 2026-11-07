defmodule Factory.CatalogSummariesTest do
  @moduledoc """
  `Factory.Catalog.summaries/1`, the source of the dispatch index (FAB-707.18): one line per
  active entry, ordered by id, deterministic.
  """

  use ExUnit.Case, async: true

  alias Factory.Catalog

  setup do
    directory = Path.join(System.tmp_dir!(), "summaries-#{System.unique_integer([:positive])}")
    File.mkdir_p!(directory)
    on_exit(fn -> File.rm_rf(directory) end)
    {:ok, directory: directory}
  end

  defp write_entry(directory, id, extra \\ "") do
    File.write!(
      Path.join(directory, id <> ".md"),
      "---\nid: #{id}\n#{extra}---\n\nbody of #{id}\n"
    )
  end

  defp write_index(directory, rows) do
    table = Enum.map_join(rows, "\n", fn {id, text} -> "| `#{id}` | #{text} | proof |" end)

    File.write!(
      Path.join(directory, "INDEX.md"),
      "| id | when to use | proof |\n|---|---|---|\n" <> table <> "\n"
    )
  end

  test "one line per entry, ordered by id, taken from the INDEX.md row", %{directory: dir} do
    write_entry(dir, "zeta")
    write_entry(dir, "alpha")
    write_index(dir, [{"zeta", "last one"}, {"alpha", "first one"}])

    assert Catalog.summaries(directory: dir) == [{"alpha", "first one"}, {"zeta", "last one"}]
  end

  test "is deterministic: the same catalog gives the same list", %{directory: dir} do
    write_entry(dir, "a")
    write_entry(dir, "b")
    write_index(dir, [{"b", "second"}, {"a", "first"}])

    assert Catalog.summaries(directory: dir) == Catalog.summaries(directory: dir)
  end

  test "a retired entry is not announced; an entry without a row falls back to its labels",
       %{directory: dir} do
    write_entry(dir, "gone", "retired: yes\n")
    write_entry(dir, "bare", "labels: go, rust\n")

    assert Catalog.summaries(directory: dir) == [{"bare", "for: go, rust"}]
  end

  test "the real catalog announces every active entry in at most 30 words each" do
    summaries = Catalog.summaries()
    active = Enum.reject(Catalog.list(), &Catalog.retired?/1)
    assert Enum.map(summaries, &elem(&1, 0)) == Enum.map(active, & &1.id)

    for {id, line} <- summaries do
      assert length(String.split(line)) <= 30, "#{id}: #{line}"
    end
  end
end
