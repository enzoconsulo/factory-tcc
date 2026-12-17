defmodule Factory.Queue.ManagedScaffoldTest do
  @moduledoc """
  `Factory.Queue.ManagedScaffold` (R-U15): a scaffold asked by a builder runs in an empty
  directory of its own, next to the tree, and only the files inside the task's areas that the
  tree does not have yet are copied into it. The scaffold is a double that writes files in the
  directory it receives.
  """

  use ExUnit.Case, async: true

  alias Factory.Queue.ManagedScaffold
  alias Factory.Tasks.Area

  # Not valid UTF-8: a binary asset must arrive byte for byte.
  @png <<137, 80, 78, 71, 13, 10, 26, 10, 0, 255, 254, 128>>

  setup do
    base =
      Path.join(System.tmp_dir!(), "mscaf-#{System.pid()}-#{System.unique_integer([:positive])}")

    tree = Path.join(base, "tree")
    File.mkdir_p!(tree)
    on_exit(fn -> File.rm_rf(base) end)
    %{tree: tree, own: Path.join([base, "_scaffold", "tree"])}
  end

  defp areas(paths), do: Enum.map(paths, &%Area{path: &1})

  # Writes `files` (`{path, content}`) under the directory it receives and answers `code`.
  defp scaffold(files, code \\ 0) do
    test = self()

    fn dir, program, argv, opts ->
      send(test, {:ran, dir, File.ls!(dir), program, argv, opts})

      for {path, content} <- files do
        File.mkdir_p!(Path.dirname(Path.join(dir, path)))
        File.write!(Path.join(dir, path), content)
      end

      {:ok,
       %{code: code, stdout: "scaffold output\n", stderr: "", duration_ms: 1, reason: :normal}}
    end
  end

  @expo [
    {"app/package.json", ~s({"name": "app"})},
    {"app/assets/icon.png", @png},
    {"app/tsconfig.json", "{}"},
    {"app/node_modules/x/i.js", "module.exports = 1"}
  ]

  test "a. only the files inside the areas reach the tree, byte for byte", %{tree: tree, own: own} do
    assert {:ok, %{code: 0, stdout: out}} =
             ManagedScaffold.run(
               tree,
               "npx",
               ["create-expo-app", "app"],
               areas(["package.json", "assets/icon.png"]),
               runner: scaffold(@expo)
             )

    assert File.read!(Path.join(tree, "package.json")) == ~s({"name": "app"})
    assert File.read!(Path.join(tree, "assets/icon.png")) == @png
    refute File.exists?(Path.join(tree, "tsconfig.json"))
    refute File.exists?(Path.join(tree, "node_modules"))

    assert out =~ "scaffold output"
    assert out =~ "copied into the tree (2):"
    assert out =~ "outside your areas, not copied (1):\n- tsconfig.json"
    refute out =~ "node_modules"

    assert out =~
             "run the installer now; a file you need outside your areas is asked as a scope blocker"

    refute File.exists?(own)
  end

  test "b. a file the tree already has stays the tree's, listed as kept", %{tree: tree} do
    File.write!(Path.join(tree, "package.json"), "mine")

    assert {:ok, %{stdout: out}} =
             ManagedScaffold.run(
               tree,
               "npx",
               ["create-expo-app", "app"],
               areas(["package.json", "assets/icon.png"]),
               runner: scaffold(@expo)
             )

    assert File.read!(Path.join(tree, "package.json")) == "mine"
    assert out =~ "kept, already in the tree (1):\n- package.json"
    assert out =~ "copied into the tree (1):\n- assets/icon.png"
  end

  test "c. a failed scaffold copies nothing and its result comes back", %{tree: tree, own: own} do
    assert {:ok, %{code: 1, stdout: "scaffold output\n"}} =
             ManagedScaffold.run(tree, "npx", ["create-expo-app", "app"], areas(["package.json"]),
               runner: scaffold(@expo, 1)
             )

    assert File.ls!(tree) == []
    refute File.exists?(own)
  end

  test "d. the scaffold gets an EMPTY directory and CI=1, even over a leftover", %{
    tree: tree,
    own: own
  } do
    File.mkdir_p!(own)
    File.write!(Path.join(own, "stale.txt"), "from before")

    assert {:ok, _} =
             ManagedScaffold.run(tree, "npm", ["create", "vite@latest", "app"], [],
               runner: scaffold([])
             )

    assert_received {:ran, dir, [], "npm", ["create", "vite@latest", "app"], opts}
    assert Path.expand(dir) == Path.expand(own)
    assert {"CI", "1"} in opts[:env]
    assert opts[:timeout] > 0
    refute File.exists?(Path.join(tree, "stale.txt"))
  end

  test "e. files written straight at the root are copied from the root", %{tree: tree} do
    files = [{"mix.exs", "defmodule X.MixProject do end"}, {"lib/x.ex", "defmodule X do end"}]

    assert {:ok, %{stdout: out}} =
             ManagedScaffold.run(tree, "mix", ["new", "."], areas(["mix.exs", "lib"]),
               runner: scaffold(files)
             )

    assert File.exists?(Path.join(tree, "mix.exs"))
    assert File.exists?(Path.join(tree, "lib/x.ex"))
    assert out =~ "copied into the tree (2):"
  end

  test "f. a scaffold that cannot get the tree within its limit answers busy, never running", %{
    tree: tree
  } do
    test = self()

    holder = fn _dir, _program, _argv, _opts ->
      send(test, :holding)
      Process.sleep(3_000)
      {:ok, %{code: 1, stdout: "", stderr: "", duration_ms: 1, reason: :normal}}
    end

    run = fn runner, limit ->
      ManagedScaffold.run(tree, "npx", ["create-expo-app", "app"], areas(["package.json"]),
        runner: runner,
        limit_ms: limit,
        floor_ms: 100
      )
    end

    first = Task.async(fn -> run.(holder, 10_000) end)
    assert_receive :holding, 10_000, "the first scaffold never got the tree"
    started = System.monotonic_time(:millisecond)
    assert {:error, :install_busy} = run.(fn _, _, _, _ -> send(test, :second_ran) end, 1_000)
    took = System.monotonic_time(:millisecond) - started
    assert took < 2_000, "busy after #{took} ms: the second one waited for the holder"
    refute_received :second_ran
    assert {:ok, %{code: 1}} = Task.await(first, 10_000)
  end
end
