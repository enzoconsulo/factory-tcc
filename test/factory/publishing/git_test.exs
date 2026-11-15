defmodule Factory.Publishing.GitTest do
  @moduledoc """
  No write outside the `areas` disappears silently, and no commit uses `add -A`.
  """

  use ExUnit.Case, async: true

  alias Factory.Publishing.Git
  alias Factory.Tools.Command

  @moduletag :capture_log

  doctest Factory.Publishing.Git

  setup do
    root =
      Path.join([
        File.cwd!(),
        "_build",
        "test",
        "tmp",
        "git-#{System.unique_integer([:positive])}"
      ])

    File.mkdir_p!(root)
    {:ok, _} = git(root, ["init"])
    {:ok, _} = git(root, ["config", "user.email", "factory@test.local"])
    {:ok, _} = git(root, ["config", "user.name", "Test Factory"])

    on_exit(fn -> File.rm_rf(root) end)
    {:ok, root: root}
  end

  defp git(root, args), do: Command.run(root, "git", args)

  defp write(root, path, content) do
    absolute = Path.join(root, path)
    File.mkdir_p!(Path.dirname(absolute))
    File.write!(absolute, content)
  end

  defp log(root) do
    {:ok, %{stdout: output}} = git(root, ["log", "-1", "--pretty=%s"])
    String.trim(output)
  end

  describe "message/2" do
    test "builds the canonical message T-NNN: title" do
      assert Git.message("T-032", "Markdown generation") == "T-032: Markdown generation"
    end
  end

  describe "task_diff/4" do
    defp commit!(root, paths, message) do
      {:ok, %{code: 0}} = git(root, ["add", "--"] ++ paths)
      {:ok, %{code: 0}} = git(root, ["commit", "-m", message])
      :ok
    end

    test "only the task's commits, stat and patch limited to the paths; root commit works",
         %{root: root} do
      write(root, "lib/a.ex", "alpha one
")
      write(root, "lib/b.ex", "bravo one
")
      commit!(root, ["lib/a.ex", "lib/b.ex"], "T-001: first")
      write(root, "lib/b.ex", "bravo two
")
      commit!(root, ["lib/b.ex"], "T-002: other task")
      write(root, "lib/a.ex", "alpha two
")
      commit!(root, ["lib/a.ex"], "T-001: second")

      assert {:ok, diff} = Git.task_diff(root, "T-001", ["lib/a.ex"])

      assert [first, second] = diff.commits
      assert first != second
      assert diff.truncated? == false
      assert diff.stat =~ "lib/a.ex"
      refute diff.stat =~ "lib/b.ex"
      assert diff.patch =~ "+alpha two"
      refute diff.patch =~ "alpha one"
      refute diff.patch =~ "bravo"
    end

    test "another task's commit between the task's own is left out of the patch and reported",
         %{root: root} do
      lines = fn a, b, c -> Enum.join([a, "keep 1", "keep 2", b, "keep 3", c], "\n") <> "\n" end
      write(root, "lib/a.ex", lines.("a0", "b0", "c0"))
      commit!(root, ["lib/a.ex"], "T-001: base")
      write(root, "lib/a.ex", lines.("a1", "b0", "c0"))
      commit!(root, ["lib/a.ex"], "T-001: first change")
      write(root, "lib/a.ex", lines.("a1", "b9-OTHER-TASK", "c0"))
      commit!(root, ["lib/a.ex"], "T-009: someone else, same file")
      {:ok, %{stdout: full}} = git(root, ["rev-parse", "HEAD"])
      write(root, "lib/a.ex", lines.("a1", "b9-OTHER-TASK", "c2"))
      commit!(root, ["lib/a.ex"], "T-001: second change")

      assert {:ok, diff} = Git.task_diff(root, "T-001", ["lib/a.ex"])

      assert length(diff.commits) == 3
      assert diff.patch =~ "+a1"
      assert diff.patch =~ "+c2"
      refute diff.patch =~ "+b9-OTHER-TASK"
      assert [short] = diff.foreign
      assert String.starts_with?(String.trim(full), short)
      assert diff.stat =~ "lib/a.ex"
    end

    test "no other commit in the paths: foreign is empty and the range diff is kept", %{
      root: root
    } do
      write(root, "lib/a.ex", "one\n")
      commit!(root, ["lib/a.ex"], "T-001: first")
      write(root, "lib/b.ex", "other file\n")
      commit!(root, ["lib/b.ex"], "T-009: elsewhere")
      write(root, "lib/a.ex", "two\n")
      commit!(root, ["lib/a.ex"], "T-001: second")

      assert {:ok, diff} = Git.task_diff(root, "T-001", ["lib/a.ex"])
      assert diff.foreign == []
      assert diff.patch =~ "+two"
      assert diff.patch =~ "diff --git"
    end

    test "a patch above max_bytes is cut at a file boundary and the omitted files are listed",
         %{root: root} do
      write(
        root,
        "lib/a.ex",
        String.duplicate(
          "a line
",
          40
        )
      )

      write(
        root,
        "lib/b.ex",
        String.duplicate(
          "b line
",
          40
        )
      )

      commit!(root, ["lib/a.ex", "lib/b.ex"], "T-003: two files")

      assert {:ok, diff} =
               Git.task_diff(root, "T-003", ["lib/a.ex", "lib/b.ex"], max_bytes: 500)

      assert diff.truncated? == true
      assert diff.patch =~ "lib/a.ex"
      refute diff.patch =~ "lib/b.ex"
      assert diff.patch =~ "a line"
      assert byte_size(diff.patch) <= 500
      assert diff.omitted == ["lib/b.ex"]
      assert diff.stat =~ "lib/b.ex"
    end

    test "a task with no commit gives the empty map", %{root: root} do
      write(root, "lib/a.ex", "x
")
      commit!(root, ["lib/a.ex"], "T-009: something")

      assert {:ok, %{stat: "", patch: "", commits: [], truncated?: false, omitted: []}} =
               Git.task_diff(root, "T-004", ["lib/a.ex"])
    end

    test "the code is anchored: T-01 does not match the commits of T-010", %{root: root} do
      write(root, "lib/a.ex", "x
")
      commit!(root, ["lib/a.ex"], "T-010: ten")

      assert {:ok, %{commits: []}} = Git.task_diff(root, "T-01", ["lib/a.ex"])
      assert {:ok, %{commits: [_]}} = Git.task_diff(root, "T-010", ["lib/a.ex"])
    end
  end

  describe "commits_of_log/2 — a cut git log never raises (FAB-403.7)" do
    test "a last line cut before the space is dropped, the whole commits stay" do
      output = "aaa111 T-005: first\nbbb222 T-005: retry\nccc3"

      assert ExUnit.CaptureLog.capture_log(fn ->
               assert Git.commits_of_log(output, "T-005: ") == ["aaa111", "bbb222"]
             end) =~ "ccc3"
    end

    test "other tasks' subjects and CRLF are handled" do
      output = "aaa111 T-005: first\r\nddd444 T-006: other\r\n"
      assert Git.commits_of_log(output, "T-005: ") == ["aaa111"]
    end
  end

  describe "changes_outside/2" do
    test "empty when only the declared areas changed", %{root: root} do
      write(root, "lib/a.ex", "content a")
      write(root, "_management/tasks/T-001-x.md", "task")

      assert {:ok, []} =
               Git.changes_outside(root, ["lib/a.ex", "_management/tasks/T-001-x.md"])
    end

    test "points out the path that changed outside the areas", %{root: root} do
      write(root, "lib/a.ex", "declared")
      write(root, "lib/b.ex", "NOT declared")

      assert {:ok, ["lib/b.ex"]} = Git.changes_outside(root, ["lib/a.ex"])
    end

    test "an UNTRACKED file outside the areas also counts", %{root: root} do
      write(root, "lib/a.ex", "v1")
      {:ok, _} = git(root, ["add", "--", "lib/a.ex"])
      {:ok, _} = git(root, ["commit", "-m", "base"])

      write(root, "lib/a.ex", "v2 declared")
      write(root, "lib/stray.ex", "written by mistake, outside the area")

      assert {:ok, ["lib/stray.ex"]} = Git.changes_outside(root, ["lib/a.ex"])
    end
  end

  describe "a directory area covers what is below it (FAB-407.5)" do
    test "changes_outside/2: files under a directory area are inside, siblings are outside",
         %{root: root} do
      write(root, "lib/deep/a.ex", "a")
      write(root, "libx/b.ex", "b")

      assert {:ok, ["libx/b.ex"]} = Git.changes_outside(root, ["lib/"])
      assert {:ok, ["libx/b.ex"]} = Git.changes_outside(root, ["lib"])
    end

    test "commit/3 commits everything below a directory area and nothing else", %{root: root} do
      write(root, "lib/deep/a.ex", "a")
      write(root, "lib/b.ex", "b")

      assert {:ok, _} = Git.commit(root, ["lib/"], "T-060: dir")
      assert {:ok, %{stdout: files}} = git(root, ["show", "--name-only", "--pretty=", "HEAD"])
      assert files =~ "lib/deep/a.ex"
      assert files =~ "lib/b.ex"
    end

    test "commit/3 still refuses what is outside a directory area", %{root: root} do
      write(root, "lib/a.ex", "a")
      write(root, "other/c.ex", "c")

      assert {:error, {:changes_outside_areas, ["other/c.ex"]}} =
               Git.commit(root, ["lib/"], "T-060: dir")
    end

    test "a file area stays exact", %{root: root} do
      write(root, "lib/a.ex", "a")
      write(root, "lib/a.exs", "b")

      assert {:ok, ["lib/a.exs"]} = Git.changes_outside(root, ["lib/a.ex"])
    end
  end

  describe "commit/3" do
    test "commits the areas plus the task file, with the message T-NNN: title", %{
      root: root
    } do
      write(root, "lib/a.ex", "code")
      write(root, "_management/tasks/T-050-something.md", "task")

      paths = ["lib/a.ex", "_management/tasks/T-050-something.md"]
      message = Git.message("T-050", "Task title")

      assert {:ok, _} = Git.commit(root, paths, message)
      assert log(root) == message

      assert {:ok, %{code: 0, stdout: status}} = git(root, ["status", "--porcelain"])
      assert String.trim(status) == ""
    end

    test "refuses and REPORTS changes outside the areas, committing nothing", %{
      root: root
    } do
      write(root, "lib/a.ex", "declared")
      write(root, "lib/outside.ex", "outside the area, by mistake")

      assert {:error, {:changes_outside_areas, ["lib/outside.ex"]}} =
               Git.commit(root, ["lib/a.ex"], "T-050: title")

      assert {:ok, %{code: 128}} = git(root, ["rev-parse", "HEAD"])

      assert {:ok, %{code: 0, stdout: status}} =
               git(root, ["status", "--porcelain", "--untracked-files=all"])

      assert status =~ "lib/a.ex"
      assert status =~ "lib/outside.ex"
    end

    test "never `git add -A`: a file outside the areas stays out even when the commit passes",
         %{root: root} do
      write(root, "lib/a.ex", "declared")
      {:ok, _} = Git.commit(root, ["lib/a.ex"], "T-050: first commit")

      write(root, "lib/a.ex", "declared again")
      write(root, "lib/undeclared.ex", "should never go along")

      assert {:error, {:changes_outside_areas, ["lib/undeclared.ex"]}} =
               Git.commit(root, ["lib/a.ex"], "T-050: second commit")

      assert log(root) == "T-050: first commit"
    end
  end

  describe "commit/3 — secret scan" do
    # Built at runtime so this test file itself never carries a key-shaped literal.
    defp fake_key, do: "AKIA" <> "ABCDEFGHIJKLMNOP"

    test "refuses a changed file holding a key: file:line and type, never the value", %{
      root: root
    } do
      write(root, "lib/a.ex", "ok\nkey = \"#{fake_key()}\"\n")

      assert {:error, {:secrets, [finding]}} = Git.commit(root, ["lib/a.ex"], "T-060: leak")
      assert finding == %{file: "lib/a.ex", line: 2, pattern: :aws_key}
      refute inspect(finding) =~ fake_key()

      assert {:ok, %{code: 128}} = git(root, ["rev-parse", "HEAD"])
      assert {:ok, %{stdout: staged}} = git(root, ["diff", "--cached", "--name-only"])
      assert String.trim(staged) == ""
    end

    test "commits when no file holds a secret", %{root: root} do
      write(root, "lib/a.ex", "def a, do: 1")
      assert {:ok, _} = Git.commit(root, ["lib/a.ex"], "T-061: clean")
      assert log(root) == "T-061: clean"
    end
  end

  describe "non-ASCII paths are read as git stores them" do
    @accented "docs/relatório.md"

    test "an accented area is not 'outside' and its commit goes through", %{root: root} do
      write(root, @accented, "content")

      assert {:ok, []} = Git.changes_outside(root, [@accented])
      assert {:ok, _} = Git.commit(root, [@accented], "T-070: accent")

      assert {:ok, %{stdout: names}} =
               git(root, ["-c", "core.quotepath=off", "log", "-1", "--name-only", "--format="])

      assert String.trim(names) == @accented
    end

    test "uncommitted/2 sees the accented file inside its area", %{root: root} do
      write(root, @accented, "content")
      assert {:ok, [@accented]} = Git.uncommitted(root, [@accented])
    end

    test "a rename to an accented name counts both ends", %{root: root} do
      write(root, "a.md", "content")
      commit!(root, ["a.md"], "base")
      {:ok, %{code: 0}} = git(root, ["mv", "a.md", "b é.md"])

      assert {:ok, []} = Git.changes_outside(root, ["a.md", "b é.md"])
      assert {:ok, ["a.md"]} = Git.changes_outside(root, ["b é.md"])
    end

    test "a secret in an accented file is found", %{root: root} do
      write(root, @accented, "key = \"AKIA" <> "ABCDEFGHIJKLMNOP\"\n")

      assert {:error, {:secrets, [%{file: @accented}]}} =
               Git.commit(root, [@accented], "T-071: leak")
    end

    test "task_diff lists an accented omitted file by name, not '?'", %{root: root} do
      write(root, "a.md", String.duplicate("a line\n", 40))
      write(root, @accented, String.duplicate("b line\n", 40))
      commit!(root, ["a.md", @accented], "T-072: two files")

      assert {:ok, diff} = Git.task_diff(root, "T-072", ["a.md", @accented], max_bytes: 500)
      assert diff.omitted == [@accented]
    end
  end

  describe "a manifest in the areas brings its lockfile" do
    test "the lockfile is inside the areas and goes into the commit", %{root: root} do
      write(root, "pyproject.toml", "[project]")
      write(root, "uv.lock", "lock")

      assert {:ok, []} = Git.changes_outside(root, ["pyproject.toml"])
      assert {:ok, _} = Git.commit(root, ["pyproject.toml"], "T-070: manifest")

      assert {:ok, %{stdout: files}} = git(root, ["show", "--name-only", "--format=", "HEAD"])
      assert files |> String.split() |> Enum.sort() == ["pyproject.toml", "uv.lock"]
    end

    test "works in a subdirectory and for the other ecosystems", %{root: root} do
      write(root, "web/package.json", "{}")
      write(root, "web/pnpm-lock.yaml", "lock")
      write(root, "mix.exs", "x")
      write(root, "mix.lock", "x")

      assert {:ok, []} = Git.changes_outside(root, ["web/package.json", "mix.exs"])
      assert {:ok, _} = Git.commit(root, ["web/package.json", "mix.exs"], "T-071: manifests")
      assert {:ok, %{stdout: status}} = git(root, ["status", "--porcelain"])
      assert String.trim(status) == ""
    end

    test "the lockfile WITHOUT its manifest in the areas stays outside", %{root: root} do
      write(root, "lib/a.ex", "code")
      write(root, "uv.lock", "lock")

      assert {:ok, ["uv.lock"]} = Git.changes_outside(root, ["lib/a.ex"])

      assert {:error, {:changes_outside_areas, ["uv.lock"]}} =
               Git.commit(root, ["lib/a.ex"], "T-072: no manifest")
    end

    test "a lockfile in another directory than the manifest stays outside", %{root: root} do
      write(root, "app/pyproject.toml", "[project]")
      write(root, "uv.lock", "lock")

      assert {:ok, ["uv.lock"]} = Git.changes_outside(root, ["app/pyproject.toml"])
    end

    test "an absent lockfile does not break the commit", %{root: root} do
      write(root, "Cargo.toml", "[package]")
      assert {:ok, _} = Git.commit(root, ["Cargo.toml"], "T-073: no lock yet")
    end

    test "the secret scan covers the companion too", %{root: root} do
      write(root, "package.json", "{}")
      write(root, "yarn.lock", "token \"#{"AKIA" <> "ABCDEFGHIJKLMNOP"}\"
")

      assert {:error, {:secrets, [%{file: "yarn.lock", pattern: :aws_key}]}} =
               Git.commit(root, ["package.json"], "T-074: leak in lock")

      assert {:ok, %{code: 128}} = git(root, ["rev-parse", "HEAD"])
    end
  end

  describe "commit/4 — an area that holds no file (R-N7, FAB-407.7)" do
    defp head_files(root) do
      {:ok, %{code: 0, stdout: names}} =
        git(root, ["-c", "core.quotepath=off", "ls-tree", "-r", "--name-only", "HEAD"])

      String.split(names, "\n", trim: true)
    end

    defp clean?(root) do
      {:ok, %{code: 0, stdout: status}} =
        git(root, ["status", "--porcelain", "--untracked-files=all"])

      String.trim(status) == ""
    end

    test "a file area never written does not make git refuse the others", %{root: root} do
      write(root, "lib/a.ex", "code")

      assert {:ok, _} =
               Git.commit(root, ["lib/a.ex", "package-lock.json"], "T-080: lockfile absent")

      assert log(root) == "T-080: lockfile absent"
      assert head_files(root) == ["lib/a.ex"]
      assert clean?(root)
    end

    test "a directory area that does not exist does not make git refuse the others", %{
      root: root
    } do
      write(root, "lib/a.ex", "code")

      assert {:ok, _} = Git.commit(root, ["lib/", "e2e/"], "T-081: e2e absent")
      assert head_files(root) == ["lib/a.ex"]
      assert clean?(root)
    end

    test "an ignored area does not make git refuse the others", %{root: root} do
      write(root, ".gitignore", "dist/\n")
      {:ok, %{code: 0}} = git(root, ["add", "--", ".gitignore"])
      {:ok, %{code: 0}} = git(root, ["commit", "-m", "ignore dist"])

      write(root, "lib/a.ex", "code")
      write(root, "dist/app.js", "built")

      assert {:ok, _} = Git.commit(root, ["lib/a.ex", "dist/app.js"], "T-082: dist ignored")
      assert head_files(root) == [".gitignore", "lib/a.ex"]
    end

    test "nothing changed in the areas: git's own 'nothing to commit', as before", %{root: root} do
      write(root, "lib/a.ex", "code")
      {:ok, _} = Git.commit(root, ["lib/a.ex"], "T-083: base")

      assert {:error, {:git_failed, %{stdout: output}}} =
               Git.commit(root, ["lib/a.ex"], "T-083: again")

      assert output =~ "nothing to commit"
      assert log(root) == "T-083: base"
    end

    test "removing a tracked file in the areas still enters the commit", %{root: root} do
      write(root, "lib/a.ex", "code")
      write(root, "lib/b.ex", "to remove")
      {:ok, _} = Git.commit(root, ["lib/a.ex", "lib/b.ex"], "T-084: base")

      File.rm!(Path.join(root, "lib/b.ex"))

      assert {:ok, _} = Git.commit(root, ["lib/b.ex"], "T-084: remove b")
      assert head_files(root) == ["lib/a.ex"]
      assert clean?(root)
    end

    test "a change outside the areas still refuses everything first", %{root: root} do
      write(root, "lib/a.ex", "code")
      write(root, "lib/outside.ex", "by mistake")

      assert {:error, {:changes_outside_areas, ["lib/outside.ex"]}} =
               Git.commit(root, ["lib/a.ex", "package-lock.json"], "T-085: leak")

      assert {:ok, %{code: 128}} = git(root, ["rev-parse", "HEAD"])
    end
  end

  describe "absent/2" do
    test "the paths with no file in HEAD, in the order and spelling given", %{root: root} do
      write(root, ".gitignore", "dist/\n")
      write(root, "lib/a.ex", "code")
      write(root, "docs/guide/intro.md", "intro")
      write(root, "docs/relatório.md", "accented")
      commit!(root, [".gitignore", "lib/a.ex", "docs"], "base")
      write(root, "dist/app.js", "only on disk, ignored")

      paths = ["lib/a.ex", "docs/", "docs/relatório.md", "never.ex", "e2e", "dist/app.js"]

      assert {:ok, ["never.ex", "e2e", "dist/app.js"]} = Git.absent(root, paths)
    end

    test "a directory asked together with a file below it: both present", %{root: root} do
      write(root, "e2e/x.ts", "spec")
      write(root, "e2e/y.ts", "spec")
      commit!(root, ["e2e"], "base")

      assert {:ok, []} = Git.absent(root, ["e2e", "e2e/x.ts"])
      assert {:ok, ["e2e/z.ts"]} = Git.absent(root, ["e2e/z.ts", "e2e"])
    end

    test "no path asked: nothing absent", %{root: root} do
      write(root, "lib/a.ex", "code")
      commit!(root, ["lib/a.ex"], "base")

      assert {:ok, []} = Git.absent(root, [])
    end
  end

  describe "hash/1" do
    test "returns the short hash of the latest commit", %{root: root} do
      write(root, "lib/a.ex", "code")
      {:ok, _} = Git.commit(root, ["lib/a.ex"], "T-050: title")

      assert {:ok, hash} = Git.hash(root)
      assert String.match?(hash, ~r/^[0-9a-f]{7,}$/)
    end
  end
end
