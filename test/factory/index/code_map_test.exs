defmodule Factory.Index.CodeMapTest do
  @moduledoc """
  Locks the dense index, above all the property the factory's cost depends on: two
  generations over the same tree produce identical bytes, so the prompt prefix stays cached.
  """

  use ExUnit.Case, async: true

  alias Factory.Index.CodeMap
  alias Factory.RawFile

  setup do
    root = Path.join(System.tmp_dir!(), "code-map-#{System.unique_integer([:positive])}")
    # Raw (FAB-503.5): a tree per test, never queued on file_server_2.
    RawFile.mkdir_p!(Path.join(root, "lib"))
    on_exit(fn -> RawFile.rm_rf(root) end)
    {:ok, root: root}
  end

  defp source(root, name, content) do
    path = Path.join([root, "lib", name])
    RawFile.mkdir_p!(Path.dirname(path))
    File.write!(path, content, [:raw])
  end

  describe "determinism — the property the cache relies on" do
    test "two consecutive generations produce IDENTICAL bytes", %{root: root} do
      source(root, "example.ex", """
      defmodule Example do
        @moduledoc "An example."
        @doc "Adds two numbers."
        def add(a, b), do: a + b
      end
      """)

      {:ok, dest, _} = CodeMap.write(root: root)
      first = File.read!(dest)

      {:ok, ^dest, _} = CodeMap.write(root: root)
      second = File.read!(dest)

      assert first == second
    end

    test "the map contains no date, hash or counter", %{root: root} do
      source(root, "example.ex", "defmodule Example do\n  @moduledoc \"x\"\nend\n")

      {:ok, dest, _} = CodeMap.write(root: root)
      content = File.read!(dest)

      today = Date.utc_today() |> Date.to_iso8601()

      refute content =~ today, "a date in the map invalidates the cache of every next dispatch"
      refute content =~ ~r/\b[0-9a-f]{7,40}\b/, "a commit hash has the same effect"
      refute content =~ "generated at"
    end

    test "the order does NOT depend on the file system order", %{root: root} do
      source(root, "zeta.ex", "defmodule Zeta do\n  @moduledoc \"z\"\nend\n")
      source(root, "alpha.ex", "defmodule Alpha do\n  @moduledoc \"a\"\nend\n")

      {:ok, dest, _} = CodeMap.write(root: root)
      content = File.read!(dest)

      assert :binary.match(content, "`Alpha`") < :binary.match(content, "`Zeta`")
    end

    test "a module's symbols come out in a stable order", %{root: root} do
      source(root, "order.ex", """
      defmodule Order do
        @moduledoc "o"
        def zebra, do: :ok
        def apple, do: :ok
        def middle(a), do: a
      end
      """)

      {:ok, dest, _} = CodeMap.write(root: root)
      content = File.read!(dest)

      assert :binary.match(content, "apple/0") < :binary.match(content, "middle/1")
      assert :binary.match(content, "middle/1") < :binary.match(content, "zebra/0")
    end
  end

  describe "what goes in and what stays out" do
    test "a module with @moduledoc false does NOT appear", %{root: root} do
      source(root, "internal.ex", """
      defmodule Internal do
        @moduledoc false
        def hidden, do: :ok
      end
      """)

      source(root, "public.ex", """
      defmodule Public do
        @moduledoc "This one appears."
        def visible, do: :ok
      end
      """)

      {:ok, dest, _} = CodeMap.write(root: root)
      content = File.read!(dest)

      refute content =~ "Internal"
      refute content =~ "hidden"
      assert content =~ "`Public`"
      assert content =~ "visible/0"
    end

    test "a private function does not appear", %{root: root} do
      source(root, "mix.ex", """
      defmodule Mixed do
        @moduledoc "m"
        def exposed, do: secret()
        defp secret, do: :ok
      end
      """)

      {:ok, dest, _} = CodeMap.write(root: root)
      content = File.read!(dest)

      assert content =~ "exposed/0"
      refute content =~ "secret"
    end

    test "@doc false hides the function even though it is a def", %{root: root} do
      source(root, "docfalse.ex", """
      defmodule WithDocFalse do
        @moduledoc "d"
        @doc false
        def inner, do: :ok
        @doc "This one appears."
        def outer, do: :ok
      end
      """)

      {:ok, dest, _} = CodeMap.write(root: root)
      content = File.read!(dest)

      refute content =~ "inner/0"
      assert content =~ "outer/0"
    end
  end

  describe "arity — where a regex would get it wrong" do
    test "arity is correct for several forms", %{root: root} do
      source(root, "arities.ex", """
      defmodule Arities do
        @moduledoc "a"
        def zero, do: :ok
        def one(a), do: a
        def three(a, b, c), do: {a, b, c}
      end
      """)

      module = CodeMap.extract(root: root) |> hd()
      signatures = Enum.map(module.symbols, &"#{&1.name}/#{&1.arity}")

      assert "zero/0" in signatures
      assert "one/1" in signatures
      assert "three/3" in signatures
    end

    test "a function WITH A GUARD does not become arity 2", %{root: root} do
      source(root, "guard.ex", """
      defmodule WithGuard do
        @moduledoc "g"
        def valid(number) when is_integer(number) and number > 0, do: :ok
        def pair(a, b) when is_atom(a), do: {a, b}
      end
      """)

      module = CodeMap.extract(root: root) |> hd()
      signatures = Enum.map(module.symbols, &"#{&1.name}/#{&1.arity}")

      assert "valid/1" in signatures
      assert "pair/2" in signatures
    end

    test "a def inside a string does not become a symbol", %{root: root} do
      source(root, "string.ex", """
      defmodule WithString do
        @moduledoc "s"
        def real, do: "def ghost(x), do: x"
      end
      """)

      module = CodeMap.extract(root: root) |> hd()
      signatures = Enum.map(module.symbols, &to_string(&1.name))

      assert "real" in signatures
      refute "ghost" in signatures
    end

    test "multiple clauses count as ONE symbol", %{root: root} do
      source(root, "clauses.ex", """
      defmodule Clauses do
        @moduledoc "c"
        def handle(:a), do: 1
        def handle(:b), do: 2
        def handle(_), do: 0
      end
      """)

      module = CodeMap.extract(root: root) |> hd()
      assert Enum.count(module.symbols, &(&1.name == :handle)) == 1
    end

    test "defmacro is marked as a macro", %{root: root} do
      source(root, "macro.ex", """
      defmodule WithMacro do
        @moduledoc "m"
        defmacro make(x), do: x
      end
      """)

      {:ok, dest, _} = CodeMap.write(root: root)
      assert File.read!(dest) =~ "make/1` (macro)"
    end
  end

  describe "purpose" do
    test "only the FIRST line of @moduledoc and @doc goes in", %{root: root} do
      source(root, "doc.ex", """
      defmodule WithDoc do
        @moduledoc \"\"\"
        The first line of the module.

        This second line must not go into the map.
        \"\"\"
        @doc \"\"\"
        Adds two numbers.

        And neither does this paragraph.
        \"\"\"
        def add(a, b), do: a + b
      end
      """)

      {:ok, dest, _} = CodeMap.write(root: root)
      content = File.read!(dest)

      assert content =~ "The first line of the module."
      assert content =~ "Adds two numbers."
      refute content =~ "must not go into"
      refute content =~ "neither does this paragraph"
    end

    test "a module without public symbols says so instead of being empty", %{root: root} do
      source(root, "empty.ex", "defmodule Empty do\n  @moduledoc \"v\"\nend\n")

      {:ok, dest, _} = CodeMap.write(root: root)
      assert File.read!(dest) =~ "no public symbols"
    end
  end

  describe "robustness" do
    test "a file that does not parse is skipped without breaking generation", %{root: root} do
      source(root, "broken.ex", "defmodule Broken do\n  def no_end(")
      source(root, "good.ex", "defmodule Good do\n  @moduledoc \"b\"\n  def ok, do: :ok\nend\n")

      {:ok, dest, _} = CodeMap.write(root: root)
      content = File.read!(dest)

      assert content =~ "`Good`"
      refute content =~ "Broken"
    end

    test "a tree with no source produces a valid map, not an error", %{root: root} do
      {:ok, dest, bytes} = CodeMap.write(root: root)

      assert bytes > 0
      assert File.read!(dest) =~ "# MAP"
    end

    test "nested modules appear", %{root: root} do
      source(root, "nested.ex", """
      defmodule Outer do
        @moduledoc "f"
        defmodule Inner do
          @moduledoc "d"
          def util, do: :ok
        end
      end
      """)

      {:ok, dest, _} = CodeMap.write(root: root)
      content = File.read!(dest)

      assert content =~ "`Outer`"
      assert content =~ "`Inner`"
    end
  end

  describe "no repeated information (FAB-303.1)" do
    test "a file with one module does not repeat its path under the module; a shared file does",
         %{root: root} do
      source(root, "solo.ex", "defmodule Solo do
  @moduledoc \"s\"
  def one, do: 1
end
")

      source(root, "pair.ex", """
      defmodule Pair do
        @moduledoc "p"
        def two, do: 2
        defmodule Inner do
          @moduledoc "i"
          def three, do: 3
        end
      end
      """)

      map = [root: root] |> CodeMap.extract() |> CodeMap.render()

      # the tree still lists both files
      assert map =~ "- `lib/solo.ex`"
      assert map =~ "- `lib/pair.ex`"
      # one mention of the single-module file, two of the shared one (tree + each module)
      assert length(String.split(map, "`lib/solo.ex`")) - 1 == 1
      assert length(String.split(map, "`lib/pair.ex`")) - 1 == 3
    end

    test "a nested module's functions are listed under it only, not under the parent",
         %{root: root} do
      source(root, "nested.ex", """
      defmodule Outer do
        def outer_fun, do: 1
        defmodule Inner do
          @moduledoc "inner purpose"
          def inner_fun, do: 2
        end
      end
      """)

      modules = CodeMap.extract(root: root)
      outer = Enum.find(modules, &(&1.name == "Outer"))
      inner = Enum.find(modules, &(&1.name == "Inner"))

      assert Enum.map(outer.symbols, & &1.name) == [:outer_fun]
      assert Enum.map(inner.symbols, & &1.name) == [:inner_fun]
      # the parent has no moduledoc of its own and must not borrow the nested one
      assert outer.doc == nil
      assert inner.doc == "inner purpose"
    end
  end

  describe "byte budget (FAB-303.1)" do
    # 60 modules, 5 documented functions each; `Mod07` also cites `Mod33` by name.
    defp big_project(root) do
      for n <- 1..60 do
        pad = String.pad_leading("#{n}", 2, "0")
        cites = if n == 7, do: "  def link, do: Mod33.f1()\n", else: ""

        funs =
          Enum.map_join(1..5, "\n", fn f ->
            "  @doc \"Function #{f} of module #{pad} does a thing.\"\n  def f#{f}, do: :ok"
          end)

        source(
          root,
          "d#{rem(n, 3)}/mod#{pad}.ex",
          "defmodule Mod#{pad} do\n  @moduledoc \"Module #{pad}.\"\n#{funs}\n#{cites}end\n"
        )
      end
    end

    defp render_with(root, opts) do
      [root: root] |> CodeMap.extract() |> CodeMap.render(Keyword.put_new(opts, :root, root))
    end

    test "above the budget the map fits, keeps the whole tree, the focus and says what it cut",
         %{root: root} do
      big_project(root)
      full = render_with(root, budget: nil)
      assert byte_size(full) > 12_000

      map = render_with(root, budget: 12_000, focus: ["lib/d1/mod01.ex"])

      assert byte_size(map) <= 12_000
      assert map =~ "### `Mod01`"
      assert map =~ "[symbols of "
      assert map =~ " more files omitted; use search/read]"

      for n <- 1..60 do
        assert map =~ "- `lib/d#{rem(n, 3)}/mod#{String.pad_leading("#{n}", 2, "0")}.ex`"
      end
    end

    test "priority: focus, then same directory, then cited, then the rest", %{root: root} do
      big_project(root)
      # room for the header+tree plus a handful of blocks
      map = render_with(root, budget: 10_500, focus: ["lib/d1/mod01.ex"])

      assert map =~ "### `Mod01`"
      # same directory (d1) files come before files of other directories
      assert map =~ "### `Mod04`"
      # cited by the focus file? Mod07 is in d1; Mod33 (d0) is cited only by Mod07, not by focus
      refute map =~ "### `Mod60`"
    end

    test "a file cited by name from a focus file beats the path order", %{root: root} do
      big_project(root)
      map = render_with(root, budget: 9_800, focus: ["lib/d1/mod07.ex"])

      assert map =~ "### `Mod07`"
      assert map =~ "### `Mod33`"
      refute map =~ "### `Mod02`"
    end

    test "an area given as a directory focuses every file under it", %{root: root} do
      big_project(root)
      map = render_with(root, budget: 9_800, focus: ["lib/d2/"])

      assert map =~ "### `Mod02`"
      assert map =~ "### `Mod05`"
    end

    test "below the budget the output is byte for byte the unbudgeted one", %{root: root} do
      source(root, "a.ex", "defmodule A do\n  @moduledoc \"a\"\n  def f, do: 1\nend\n")
      modules = CodeMap.extract(root: root)

      assert CodeMap.render(modules, budget: 24_000, focus: ["lib/a.ex"]) ==
               CodeMap.render(modules)

      refute CodeMap.render(modules, budget: 24_000) =~ "omitted"
    end

    test "same input, same bytes", %{root: root} do
      big_project(root)
      opts = [budget: 9_000, focus: ["lib/d1/mod07.ex", "lib/d0/"]]

      assert render_with(root, opts) == render_with(root, opts)
    end

    test "budget nil never cuts", %{root: root} do
      big_project(root)
      map = render_with(root, budget: nil, focus: ["lib/d1/mod01.ex"])

      refute map =~ "omitted"
      assert map =~ "### `Mod60`"
    end
  end

  describe "a project with no Elixir module (FAB-303.2)" do
    defp touch(root, relative) do
      path = Path.join(root, relative)
      File.mkdir_p!(Path.dirname(path))
      File.write!(path, "x")
    end

    defp node_map(root, opts \\ []) do
      [root: root] |> CodeMap.extract() |> CodeMap.render(Keyword.put_new(opts, :root, root))
    end

    test "without git, the tree is the files minus the ignored directories", %{root: root} do
      File.rm_rf!(Path.join(root, "lib"))
      touch(root, "package.json")
      touch(root, "src/app.js")
      touch(root, "node_modules/x/index.js")
      touch(root, "_management/MAP.md")

      map = node_map(root)

      assert map =~ "- `package.json`\n"
      assert map =~ "- `src/app.js`\n"
      refute map =~ "node_modules"
      refute map =~ "_management"
    end

    test "with git, the tree respects the project's .gitignore", %{root: root} do
      File.rm_rf!(Path.join(root, "lib"))
      System.cmd("git", ["init", "-q"], cd: root)
      touch(root, "src/app.js")
      touch(root, "coverage/a.json")
      touch(root, "secret.txt")
      File.write!(Path.join(root, ".gitignore"), "coverage/\nsecret.txt\n")

      map = node_map(root)

      assert map =~ "- `src/app.js`\n"
      refute map =~ "coverage"
      refute map =~ "secret.txt"
    end

    test "with Elixir modules the bytes are the ones of the module tree", %{root: root} do
      source(root, "a.ex", "defmodule A do\n  @moduledoc \"A.\"\n  def f, do: 1\nend\n")
      touch(root, "package.json")

      modules = CodeMap.extract(root: root)

      assert CodeMap.render(modules, root: root) == CodeMap.render(modules)
      refute CodeMap.render(modules, root: root) =~ "package.json"
    end

    test "over the budget the area comes first, the cut is said, and the bytes repeat", %{
      root: root
    } do
      File.rm_rf!(Path.join(root, "lib"))

      # One `mkdir_p` for the directory, then plain writes: a `touch/2` per file (a `mkdir_p` each)
      # spent ~3.5 s of stat calls on Windows for these 600 files, the writes alone ~0.7 s.
      pkg = Path.join(root, "pkg")
      File.mkdir_p!(pkg)

      for n <- 1..600,
          do: File.write!(Path.join(pkg, "file-#{String.pad_leading("#{n}", 3, "0")}.js"), "x")

      touch(root, "src/routes/users.js")

      opts = [budget: 6_000, focus: ["src/routes/users.js"]]
      map = node_map(root, opts)

      assert byte_size(map) <= 6_000
      assert map =~ "- `src/routes/users.js`\n"
      assert map =~ ~r/\[\d+ more files not listed; use list\]/
      assert map == node_map(root, opts)
    end
  end

  describe "size" do
    test "the map is a small fraction of the source", %{root: root} do
      # Proves the order of magnitude: a map close to the source size is a copy, not an index.
      body =
        Enum.map_join(1..40, "\n", fn n ->
          "  def function_#{n}(a, b) do\n    result = a + b\n    result * #{n}\n  end"
        end)

      source(root, "big.ex", "defmodule Big do\n  @moduledoc \"g\"\n#{body}\nend\n")

      source_size = File.stat!(Path.join([root, "lib", "big.ex"])).size
      {:ok, _, bytes} = CodeMap.write(root: root)

      assert bytes < source_size / 2,
             "a map of #{bytes} bytes for a source of #{source_size} is not a dense index"
    end
  end
end
