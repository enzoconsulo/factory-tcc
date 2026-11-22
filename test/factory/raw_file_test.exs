defmodule Factory.RawFileTest do
  @moduledoc """
  `Factory.RawFile` answers what the `File` function of the same name answers, errors
  included (FAB-503.5): each case runs both and compares.
  """

  use ExUnit.Case, async: true

  alias Factory.RawFile

  setup do
    root = Path.join(System.tmp_dir!(), "rawfile-#{System.unique_integer([:positive])}")
    File.mkdir_p!(root)
    File.write!(Path.join(root, "file"), "x")
    on_exit(fn -> File.rm_rf(root) end)
    {:ok, root: root}
  end

  test "mkdir_p makes every level and answers like File.mkdir_p", %{root: root} do
    for relative <- ["a/b/c", "a/b/c", "file", "file/below", "a/b/c/../d"] do
      path = Path.join(root, relative)
      raw = RawFile.mkdir_p(path)
      assert raw == File.mkdir_p(path), "different answer for #{relative}"
    end

    assert File.dir?(Path.join(root, "a/b/c"))
    assert File.dir?(Path.join(root, "a/b/d"))
    assert RawFile.mkdir_p(Path.join(root, "file")) == {:error, :enotdir}
  end

  test "mkdir_p! raises the File.Error of File.mkdir_p!", %{root: root} do
    path = Path.join(root, "file/below")
    assert RawFile.mkdir_p!(Path.join(root, "x/y")) == :ok
    assert error(fn -> RawFile.mkdir_p!(path) end) == error(fn -> File.mkdir_p!(path) end)
  end

  test "ls lists hidden entries too, and ls! raises the File.Error of File.ls!", %{root: root} do
    File.write!(Path.join(root, ".hidden"), "h")
    File.mkdir_p!(Path.join(root, "dir"))

    assert {:ok, names} = RawFile.ls(root)
    assert Enum.sort(names) == Enum.sort(File.ls!(root))
    assert ".hidden" in names
    assert RawFile.ls!(root) == names

    missing = Path.join(root, "missing")
    assert RawFile.ls(missing) == File.ls(missing)
    assert error(fn -> RawFile.ls!(missing) end) == error(fn -> File.ls!(missing) end)
  end

  test "cp! copies, overwrites, carries the mode, and raises the File.CopyError of File.cp!",
       %{root: root} do
    source = Path.join(root, "file")
    File.chmod!(source, 0o444)
    destination = Path.join(root, "copy")
    File.write!(destination, "old and longer")

    assert RawFile.cp!(source, destination) == :ok
    assert File.read!(destination) == "x"
    assert File.stat!(destination).mode == File.stat!(source).mode

    File.chmod!(destination, 0o644)
    into_missing = Path.join(root, "missing/copy")
    raw = error(fn -> RawFile.cp!(source, into_missing) end)
    assert raw == error(fn -> File.cp!(source, into_missing) end)
    assert elem(raw, 1) =~ "could not copy"
    File.chmod!(source, 0o644)
  end

  test "rm_rf removes what File.rm_rf removes, read-only files included, with the same answer",
       %{root: root} do
    # Two twin trees: one goes raw, the other through File; the removed lists must match.
    [raw, file] =
      for side <- ["raw-tree", "file-tree"] do
        tree = Path.join(root, side)
        File.mkdir_p!(Path.join(tree, "a/b/empty"))
        File.write!(Path.join(tree, "a/b/c.txt"), "c")
        File.write!(Path.join(tree, ".hidden"), "h")
        File.write!(Path.join(tree, "a/locked"), "l")
        File.chmod!(Path.join(tree, "a/locked"), 0o444)
        tree
      end

    relative = fn {:ok, paths}, tree ->
      paths |> Enum.map(&Path.relative_to(&1, tree)) |> Enum.sort()
    end

    assert {:ok, removed} = RawFile.rm_rf(raw)
    assert relative.({:ok, removed}, raw) == relative.(File.rm_rf(file), file)
    assert length(removed) == 7
    refute File.exists?(raw)

    assert RawFile.rm_rf(raw) == File.rm_rf(raw)
    single = Path.join(root, "file")
    assert RawFile.rm_rf(single) == {:ok, [single]}
  end

  defp error(fun) do
    fun.()
    flunk("expected an exception")
  rescue
    exception in [File.Error, File.CopyError] ->
      {exception.__struct__, Exception.message(exception)}
  end
end
