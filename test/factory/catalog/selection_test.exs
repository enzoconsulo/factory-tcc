defmodule Factory.Catalog.SelectionTest do
  @moduledoc """
  Selection is pure: it decides which entries go into a dispatch by stack label and by task
  area, never more than 2+1, never a retired one, retired filtered BEFORE the cut.
  """

  use ExUnit.Case, async: true

  import ExUnit.CaptureLog

  alias Factory.Catalog.Selection

  setup do
    directory = Path.join(System.tmp_dir!(), "selection-#{System.unique_integer([:positive])}")
    File.mkdir_p!(directory)
    on_exit(fn -> File.rm_rf(directory) end)
    {:ok, opts: [directory: directory], directory: directory}
  end

  defp put(directory, id, labels, extra \\ "") do
    File.write!(Path.join(directory, "#{id}.md"), """
    ---
    id: #{id}
    labels: #{labels}
    #{extra}
    ---

    body of #{id}
    """)
  end

  describe "for_project/2" do
    test "an empty stack selects nothing", %{opts: opts, directory: directory} do
      put(directory, "a", "react")
      assert Selection.for_project([], opts) == []
    end

    test "picks by label, ordered by id, at most 2", %{opts: opts, directory: directory} do
      put(directory, "c", "react")
      put(directory, "a", "react")
      put(directory, "b", "react")
      put(directory, "z", "elixir")

      assert Selection.for_project(["react"], opts) == ["a", "b"]
    end

    test "a retired entry is filtered BEFORE the cut to 2", %{opts: opts, directory: directory} do
      put(directory, "a", "react", "retired: yes")
      put(directory, "b", "react")
      put(directory, "c", "react")
      put(directory, "d", "react")

      assert Selection.for_project(["react"], opts) == ["b", "c"]
    end

    test "a stack label with no entry logs a warning naming it", %{
      opts: opts,
      directory: directory
    } do
      put(directory, "a", "react")

      log = capture_log(fn -> assert Selection.for_project(["react", "go"], opts) == ["a"] end)

      assert log =~ ~s("go")
      refute log =~ ~s("react")
    end
  end

  describe "for_task/3" do
    test "an interface area selects `interface`, accepting maps and strings", %{
      opts: opts,
      directory: directory
    } do
      put(directory, "interface", "interface")

      assert Selection.for_task([%{path: "assets/App.tsx"}], [], opts) == "interface"
      assert Selection.for_task(["priv/static/app.css"], [], opts) == "interface"
    end

    test "a migration area selects `sql-ecto`", %{opts: opts, directory: directory} do
      put(directory, "sql-ecto", "ecto")
      assert Selection.for_task(["priv/repo/migrations/1_x.exs"], [], opts) == "sql-ecto"
    end

    test "no matching area, an entry already used, a missing or retired entry: nil", %{
      opts: opts,
      directory: directory
    } do
      put(directory, "interface", "interface")
      put(directory, "sql-ecto", "ecto", "retired: yes")

      assert Selection.for_task(["lib/a.ex"], [], opts) == nil
      assert Selection.for_task(["a.tsx"], ["interface"], opts) == nil
      assert Selection.for_task(["priv/repo/migrations/1_x.exs"], [], opts) == nil
      assert Selection.for_task(["a.tsx"], [], directory: directory <> "-missing") == nil
    end
  end
end
