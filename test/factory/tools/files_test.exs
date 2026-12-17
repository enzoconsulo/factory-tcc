defmodule Factory.Tools.FilesTest do
  @moduledoc """
  The file tools, with special attention to `edit`: refusing zero or multiple occurrences
  prevents an edit that "almost" matches from silently corrupting the file.
  """

  use ExUnit.Case, async: true

  alias Factory.Tasks.Area
  alias Factory.Tools.Files
  alias Factory.Tools.Refusal

  setup do
    root = Path.join(System.tmp_dir!(), "files-#{System.unique_integer([:positive])}")
    File.mkdir_p!(Path.join(root, "lib"))
    on_exit(fn -> File.rm_rf(root) end)
    {:ok, root: root}
  end

  defp create(root, path, content) do
    full = Path.join(root, path)
    File.mkdir_p!(Path.dirname(full))
    File.write!(full, content)
  end

  describe "read" do
    test "reads a project file", %{root: root} do
      create(root, "lib/x.ex", "content")
      assert {:ok, "content"} = Files.read(root, "lib/x.ex")
    end

    test "a missing file returns a named error", %{root: root} do
      assert {:error, :file_missing} = Files.read(root, "does/not/exist.ex")
    end

    test "a directory is not a file", %{root: root} do
      assert {:error, :not_a_file} = Files.read(root, "lib")
    end

    test "refuses to read outside the confinement", %{root: root} do
      assert {:error, :outside_confinement} = Files.read(root, "../../etc/passwd")
    end

    test "a file that is too large is refused, not read halfway", %{root: root} do
      create(root, "huge.txt", String.duplicate("x", 2_000_001))
      assert {:error, :file_too_large} = Files.read(root, "huge.txt")
    end

    test "a file of 2000 lines comes back as the first window plus the continuation line",
         %{root: root} do
      create(root, "big.txt", Enum.map_join(1..2000, "
", &"line #{&1}"))

      assert {:ok, text} = Files.read(root, "big.txt")
      lines = String.split(text, "
")
      assert length(lines) == 801
      assert Enum.at(lines, 0) == "line 1"
      assert Enum.at(lines, 799) == "line 800"
      assert List.last(lines) == "[lines 1-800 of 2000; call read again with offset: 801]"
    end

    test "offset and limit read any window", %{root: root} do
      create(root, "big.txt", Enum.map_join(1..2000, "
", &"line #{&1}"))

      assert {:ok, text} = Files.read(root, "big.txt", offset: 801, limit: 100)
      lines = String.split(text, "
")
      assert hd(lines) == "line 801"
      assert Enum.at(lines, 99) == "line 900"
      assert List.last(lines) == "[lines 801-900 of 2000; call read again with offset: 901]"
    end

    test "the last window has no continuation line", %{root: root} do
      create(root, "big.txt", Enum.map_join(1..2000, "
", &"line #{&1}"))

      assert {:ok, text} = Files.read(root, "big.txt", offset: 1951, limit: 100)
      assert List.last(String.split(text, "
")) == "line 2000"
    end

    test "a small file comes back whole, with no extra line", %{root: root} do
      create(root, "small.txt", "a
b
c
")
      assert {:ok, "a
b
c
"} = Files.read(root, "small.txt")
    end

    test "a binary file is a readable error, not content", %{root: root} do
      create(root, "img.bin", <<137, 80, 78, 71, 0, 255, 254, 1>>)
      assert {:error, {:binary_file, 8}} = Files.read(root, "img.bin")
    end
  end

  describe "write" do
    test "writes and creates missing directories", %{root: root} do
      assert {:ok, _} = Files.write(root, "new/deep/x.ex", "hi", [])
      assert {:ok, "hi"} = Files.read(root, "new/deep/x.ex")
    end

    test "overwrites an existing file", %{root: root} do
      create(root, "x.ex", "old")
      assert {:ok, _} = Files.write(root, "x.ex", "new", [])
      assert {:ok, "new"} = Files.read(root, "x.ex")
    end

    test "refuses to write outside the confinement", %{root: root} do
      assert {:error, :outside_confinement} =
               Files.write(root, "../outside.txt", "should not", [])

      refute File.exists?(Path.join(Path.dirname(root), "outside.txt"))
    end

    test "refuses to write to a device", %{root: root} do
      assert {:error, :device} = Files.write(root, "NUL", "swallowed", [])
    end

    test "refuses to write outside the task areas and does not create the file", %{root: root} do
      areas = [%Area{path: "lib/allowed.ex"}]

      assert {:error, {:outside_areas, ["lib/allowed.ex"]}} =
               Files.write(root, "lib/forbidden.ex", "should not", areas)

      refute File.exists?(Path.join(root, "lib/forbidden.ex"))
    end

    test "allows writing a path declared in the task areas", %{root: root} do
      areas = [%Area{path: "lib/allowed.ex"}]

      assert {:ok, _} = Files.write(root, "lib/allowed.ex", "content", areas)
      assert {:ok, "content"} = Files.read(root, "lib/allowed.ex")
    end
  end

  describe "edit — EXACT replacement" do
    test "replaces a single occurrence", %{root: root} do
      create(root, "x.ex", "before the target after")

      assert {:ok, _} = Files.edit(root, "x.ex", "target", "replaced", [])
      assert {:ok, "before the replaced after"} = Files.read(root, "x.ex")
    end

    test "refuses when the target appears ZERO times", %{root: root} do
      create(root, "x.ex", "any content")

      assert {:error, :target_missing} = Files.edit(root, "x.ex", "not here", "new", [])
    end

    test "zero occurrences do NOT change the file", %{root: root} do
      create(root, "x.ex", "original")
      Files.edit(root, "x.ex", "missing", "new", [])

      assert {:ok, "original"} = Files.read(root, "x.ex")
    end

    test "refuses when the target appears MORE THAN ONCE", %{root: root} do
      create(root, "x.ex", "repeat repeat")

      assert {:error, {:target_ambiguous, 2}} = Files.edit(root, "x.ex", "repeat", "replaced", [])
    end

    test "an ambiguous target does NOT change the file", %{root: root} do
      create(root, "x.ex", "def add\ndef add")
      Files.edit(root, "x.ex", "def add", "def subtract", [])

      assert {:ok, "def add\ndef add"} = Files.read(root, "x.ex")
    end

    test "counts occurrences that overlap in the text", %{root: root} do
      create(root, "x.ex", "aaa")
      assert {:error, {:target_ambiguous, 3}} = Files.edit(root, "x.ex", "a", "b", [])
    end

    test "a multi-line target works", %{root: root} do
      create(root, "x.ex", "line1\nline2\nline3")

      assert {:ok, _} = Files.edit(root, "x.ex", "line1\nline2", "replaced", [])
      assert {:ok, "replaced\nline3"} = Files.read(root, "x.ex")
    end

    test "editing a missing file returns the file error, not the target error", %{root: root} do
      assert {:error, :file_missing} = Files.edit(root, "does-not-exist.ex", "a", "b", [])
    end

    test "refuses to edit outside the confinement", %{root: root} do
      assert {:error, :outside_confinement} = Files.edit(root, "../x.ex", "a", "b", [])
    end

    test "refuses to edit outside the task areas and leaves the file untouched", %{root: root} do
      create(root, "lib/forbidden.ex", "before the target after")
      areas = [%Area{path: "lib/allowed.ex"}]

      assert {:error, {:outside_areas, ["lib/allowed.ex"]}} =
               Files.edit(root, "lib/forbidden.ex", "target", "replaced", areas)

      assert {:ok, "before the target after"} = Files.read(root, "lib/forbidden.ex")
    end
  end

  describe "list" do
    test "lists the project files in deterministic order", %{root: root} do
      create(root, "lib/zeta.ex", "z")
      create(root, "lib/alpha.ex", "a")
      create(root, "readme.md", "r")

      assert {:ok, files} = Files.list(root)

      assert files == Enum.sort(files)
      assert "lib/alpha.ex" in files
      assert "lib/zeta.ex" in files
      assert "readme.md" in files
    end

    test "two consecutive listings give the same order", %{root: root} do
      for n <- 1..10, do: create(root, "lib/a#{n}.ex", "x")

      {:ok, one} = Files.list(root)
      {:ok, other} = Files.list(root)

      assert one == other
    end

    test "accepts a pattern", %{root: root} do
      create(root, "lib/x.ex", "x")
      create(root, "readme.md", "r")

      assert {:ok, ["lib/x.ex"]} = Files.list(root, "lib/*.ex")
    end

    test "lists files only, not directories", %{root: root} do
      create(root, "lib/sub/x.ex", "x")

      {:ok, files} = Files.list(root)
      refute "lib/sub" in files
    end

    test "skips build and dependency directories", %{root: root} do
      create(root, "lib/a.ex", "x")
      create(root, "_build/x.beam", "x")
      create(root, "deps/d/y.ex", "x")
      create(root, "node_modules/m/z.js", "x")

      assert {:ok, ["lib/a.ex"]} = Files.list(root)
    end

    test "a pattern that names the directory still lists it", %{root: root} do
      create(root, "lib/a.ex", "x")
      create(root, "deps/d/y.ex", "x")

      assert {:ok, ["deps/d/y.ex"]} = Files.list(root, "deps/**")
    end

    test "caps the listing at 400 paths and says how many were left out", %{root: root} do
      # `lib/` already exists (setup): writing straight into it skips the `mkdir_p` per file, which
      # on Windows was most of this test (2.5 s of stat calls for 410 files, 0.5 s without them).
      for n <- 1..410,
          do: File.write!(Path.join(root, "lib/f#{String.pad_leading("#{n}", 3, "0")}.ex"), "x")

      assert {:ok, items} = Files.list(root)
      assert length(items) == 401
      assert List.last(items) =~ "truncated at 400 paths (10 more not shown); narrow the pattern"
    end

    test "refuses a pattern that climbs out of the root", %{root: root} do
      assert {:error, :outside_confinement} = Files.list(root, "../*")
      assert {:error, :outside_confinement} = Files.list(root, "lib/../../*")
      assert {:error, :outside_confinement} = Files.list(root, "C:/Windows/*")
      assert {:error, :outside_confinement} = Files.list(root, "//server/share/*")
    end

    test "a pattern the wildcard engine rejects is a refusal with a sentence, not a raise",
         %{root: root} do
      create(root, "a/b/x.json", "{}")
      pattern = "a/{b,c/d}/x.json"

      assert {:error, {:bad_pattern, ^pattern} = reason} = Files.list(root, pattern)
      assert {:error, ^reason} = Files.search(root, "x", pattern: pattern)
      assert Refusal.message(reason) =~ "braces cannot hold a `/`"
    end

    test "braces without a slash inside still match", %{root: root} do
      create(root, "a/b/x.json", "{}")
      create(root, "a/c/x.json", "{}")

      assert {:ok, ["a/b/x.json", "a/c/x.json"]} = Files.list(root, "a/{b,c}/x.json")
      assert {:ok, [_, _]} = Files.search(root, "{}", pattern: "a/{b,c}/x.json")
    end
  end

  describe "search" do
    test "finds the text with path and line number", %{root: root} do
      create(root, "lib/x.ex", "first\nsecond with target\nthird")

      assert {:ok, [{"lib/x.ex", 2, "second with target"}]} = Files.search(root, "target")
    end

    test "finds in several files", %{root: root} do
      create(root, "lib/a.ex", "has target")
      create(root, "lib/b.ex", "also has target")

      {:ok, matches} = Files.search(root, "target")
      assert length(matches) == 2
    end

    test "missing text returns an empty list, not an error", %{root: root} do
      create(root, "lib/x.ex", "nothing here")
      assert {:ok, []} = Files.search(root, "nonexistent")
    end

    test "search is literal, not a regex", %{root: root} do
      create(root, "lib/x.ex", "cost * 2")

      assert {:ok, [{_, _, "cost * 2"}]} = Files.search(root, "cost * 2")
      assert {:ok, []} = Files.search(root, ".*")
    end

    test "respects the match limit", %{root: root} do
      create(root, "lib/x.ex", Enum.map_join(1..100, "\n", fn _ -> "target" end))

      {:ok, matches} = Files.search(root, "target", limit: 5)
      assert Enum.count(matches, &is_tuple/1) == 5
      assert List.last(matches) =~ "truncated at 5 matches; narrow the pattern or the path"
    end

    test "skips dependency directories", %{root: root} do
      for dir <- ~w(lib _build deps/d node_modules/m), do: create(root, "#{dir}/f.ex", "needle")

      assert {:ok, [{"lib/f.ex", 1, "needle"}]} = Files.search(root, "needle")
    end

    test "skips binary files", %{root: root} do
      create(root, "lib/a.ex", "needle")
      create(root, "lib/b.beam", <<0, 1, 2>> <> "needle")

      assert {:ok, [{"lib/a.ex", 1, "needle"}]} = Files.search(root, "needle")
    end

    test "cuts a very long line", %{root: root} do
      create(root, "lib/a.ex", "needle " <> String.duplicate("x", 5_000))

      assert {:ok, [{_, 1, text}]} = Files.search(root, "needle")
      assert String.length(text) < 300
    end

    test "more than 200 matches ends with the truncation sentence", %{root: root} do
      create(root, "lib/x.ex", Enum.map_join(1..250, "
", fn _ -> "needle" end))

      assert {:ok, items} = Files.search(root, "needle")
      assert length(items) == 201

      assert List.last(items) ==
               "truncated at 200 matches; narrow the pattern or the path"
    end
  end

  describe "CRLF files" do
    test "edit matches a multi-line target written with LF and keeps the CRLF", %{root: root} do
      create(root, "lib/a.ex", "one\r\ntwo\r\nthree\r\n")

      assert {:ok, _} = Files.edit(root, "lib/a.ex", "one\ntwo", "uno\ndos", [])
      assert File.read!(Path.join(root, "lib/a.ex")) == "uno\r\ndos\r\nthree\r\n"
    end

    test "a converted target that appears twice is still ambiguous", %{root: root} do
      create(root, "lib/a.ex", "one\r\ntwo\r\nmid\r\none\r\ntwo\r\n")

      assert {:error, {:target_ambiguous, 2}} =
               Files.edit(root, "lib/a.ex", "one\ntwo", "x\ny", [])
    end

    test "a target that is not there is still missing in a CRLF file", %{root: root} do
      create(root, "lib/a.ex", "one\r\ntwo\r\n")
      assert {:error, :target_missing} = Files.edit(root, "lib/a.ex", "one\nzzz", "x", [])
    end
  end

  describe "UTF-16 and Latin-1 text" do
    test "read and search decode UTF-16LE with a BOM", %{root: root} do
      body = :unicode.characters_to_binary("nome;preço\r\nlápis;3\r\n", :utf8, {:utf16, :little})
      create(root, "dados.csv", <<0xFF, 0xFE>> <> body)

      assert {:ok, text} = Files.read(root, "dados.csv")
      assert text =~ "[decoded from UTF-16; edit refuses this file, use write]"
      assert text =~ "preço"

      assert {:ok, [{"dados.csv", 1, "nome;preço"}]} = Files.search(root, "preço")
    end

    test "Latin-1 bytes are shown as Latin-1; edit refuses the file", %{root: root} do
      create(root, "dados.csv", "nome;pre" <> <<0xE7>> <> "o\n")

      assert {:ok, text} = Files.read(root, "dados.csv")
      assert text =~ "[not UTF-8: shown as Latin-1; edit refuses this file, use write]"
      assert text =~ "preço"

      assert {:error, {:not_utf8, :latin1}} = Files.edit(root, "dados.csv", "nome", "x", [])
      assert File.read!(Path.join(root, "dados.csv")) == "nome;pre" <> <<0xE7>> <> "o\n"
    end

    test "edit refuses a UTF-16 file", %{root: root} do
      create(
        root,
        "u.txt",
        <<0xFF, 0xFE>> <> :unicode.characters_to_binary("abc", :utf8, {:utf16, :little})
      )

      assert {:error, {:not_utf8, :utf16}} = Files.edit(root, "u.txt", "abc", "x", [])
    end

    test "a file with a null byte and no BOM is still binary", %{root: root} do
      create(root, "img.png", <<0x89, "PNG", 0x0D, 0x0A, 0x1A, 0x0A, 0, 0, 0, 13>>)
      assert {:error, {:binary_file, _}} = Files.read(root, "img.png")
    end

    test "the refusal has a sentence" do
      assert Refusal.message({:not_utf8, :latin1}, nil) =~ "not UTF-8"
    end
  end

  describe "read roots: packages linked from the dependency store (FAB-503.5)" do
    # Under `_build` like the confinement tests: the 8.3 form of the temp dir on Windows would
    # be refused by the documented limitation, not by what is under test.
    setup do
      base =
        Path.join([
          File.cwd!(),
          "_build",
          "test",
          "tmp",
          "rr-#{System.unique_integer([:positive])}"
        ])

      root = Path.join(base, "trees/tree")
      store = Path.join(base, "trees/_deps")
      package = Path.join(store, "abc/pkg")
      elsewhere = Path.join(base, "elsewhere/pkg")

      for dir <- [Path.join(root, "node_modules"), package, elsewhere], do: File.mkdir_p!(dir)
      File.write!(Path.join(package, "index.js"), "export const marker = 1\n")
      File.write!(Path.join(elsewhere, "index.js"), "export const marker = 2\n")
      :ok = link(package, Path.join(root, "node_modules/pkg"))
      :ok = link(elsewhere, Path.join(root, "node_modules/other"))

      on_exit(fn -> remove_tree(base) end)
      {:ok, root: root, store: store}
    end

    test "list names the linked package's files only with the store as a read root", ctx do
      assert {:ok, ["node_modules/pkg/index.js"]} =
               Files.list(ctx.root, "node_modules/pkg/*", read_roots: [ctx.store])

      assert {:ok, []} = Files.list(ctx.root, "node_modules/pkg/*")
    end

    test "read through the link: read with the store, refused without", ctx do
      assert {:ok, "export const marker = 1\n"} =
               Files.read(ctx.root, "node_modules/pkg/index.js", read_roots: [ctx.store])

      assert {:error, :outside_confinement} = Files.read(ctx.root, "node_modules/pkg/index.js")
    end

    test "search finds the text under the linked package with the store", ctx do
      assert {:ok, [{"node_modules/pkg/index.js", 1, "export const marker = 1"}]} =
               Files.search(ctx.root, "marker",
                 pattern: "node_modules/pkg/**",
                 read_roots: [ctx.store]
               )

      assert {:ok, []} = Files.search(ctx.root, "marker", pattern: "node_modules/pkg/**")
    end

    test "write and edit through the link stay refused", ctx do
      assert {:error, :outside_confinement} =
               Files.write(ctx.root, "node_modules/pkg/index.js", "x", [])

      assert {:error, :outside_confinement} =
               Files.edit(ctx.root, "node_modules/pkg/index.js", "marker", "x", [])

      assert File.read!(Path.join(ctx.root, "node_modules/pkg/index.js")) =~ "marker = 1"
    end

    test "a path that leaves the root by writing is refused even when it lands in the store",
         ctx do
      assert {:error, :outside_confinement} =
               Files.read(ctx.root, "../_deps/abc/pkg/index.js", read_roots: [ctx.store])
    end

    test "a link to a place that is not a read root stays refused", ctx do
      assert {:error, :outside_confinement} =
               Files.read(ctx.root, "node_modules/other/index.js", read_roots: [ctx.store])

      assert {:ok, []} = Files.list(ctx.root, "node_modules/other/*", read_roots: [ctx.store])
    end

    test "a read root that does not exist is ignored", ctx do
      missing = Path.join(ctx.store, "missing")

      assert {:error, :outside_confinement} =
               Files.read(ctx.root, "node_modules/pkg/index.js", read_roots: [missing])
    end

    test "node_modules stays out of a listing whose pattern does not name it", ctx do
      assert {:ok, []} = Files.list(ctx.root, "**/*", read_roots: [ctx.store])
    end
  end

  # `File.ln_s/2` returns `:eperm` on Windows without admin rights; a junction needs none.
  defp link(target, link) do
    case File.ln_s(target, link) do
      :ok ->
        :ok

      {:error, _} ->
        {_out, 0} =
          System.cmd("cmd", ["/c", "mklink", "/J", windows(link), windows(target)],
            stderr_to_stdout: true
          )

        :ok
    end
  end

  # `File.rm_rf/1` may follow a Windows junction; `rmdir /s /q` removes the junction itself.
  defp remove_tree(path) do
    if match?({:win32, _}, :os.type()),
      do: System.cmd("cmd", ["/c", "rmdir", "/s", "/q", windows(path)], stderr_to_stdout: true),
      else: File.rm_rf(path)
  end

  defp windows(path), do: String.replace(path, "/", "\\")
end
