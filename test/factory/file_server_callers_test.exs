defmodule Factory.FileServerCallersTest do
  @moduledoc """
  What was left in the census of `file_server_2` after the catalog, the code map and the
  temporary paths (FAB-503.5): the process-tree kill and liveness, the project profile, the
  worktree creation, the roadmap state, the canary's kept tree and the file listing. Each makes
  at most 2 calls through the server (measured: 0); before, a bare `System.cmd/3` searched the
  PATH on every call and the others stat'ed, listed and made directories through the server.

  Counted like `Factory.Index.FileServerCallsTest`: only calls made by THIS process count.
  Synchronous on purpose: a trace on a shared process belongs to one test at a time.
  """

  use ExUnit.Case, async: false

  alias Factory.Canary
  alias Factory.Conception
  alias Factory.Conception.Phases
  alias Factory.Profile
  alias Factory.Projects.Project
  alias Factory.Publishing.Worktree
  alias Factory.Queue.Setup
  alias Factory.QueueWorkerCase
  alias Factory.RawFile
  alias Factory.Tools.Command
  alias Factory.Tools.Files
  alias Factory.Tools.ProcessTree

  @moduletag :capture_log

  # A pid no process can have: on Windows they are multiples of 4.
  @no_such_pid 4_194_301

  setup do
    root =
      Path.join([
        File.cwd!(),
        "_build",
        "test",
        "tmp",
        "fscallers-#{System.unique_integer([:positive])}"
      ])

    File.mkdir_p!(root)
    on_exit(fn -> File.rm_rf(root) end)
    {:ok, root: root}
  end

  # Before: `System.cmd/3` with the bare name, a PATH search through the server per call (a
  # read per directory and extension of PATH, tens of calls per program).
  test "killing a gone process and asking for a live one searches no PATH" do
    # The first kill finds the three programs (taskkill, tasklist, powershell; kill on Unix).
    assert :ok = ProcessTree.kill(@no_such_pid)
    own = String.to_integer(System.pid())

    {calls, {killed, alive}} =
      file_server_calls(fn -> {ProcessTree.kill(@no_such_pid), ProcessTree.alive?(own)} end)

    assert killed == :ok
    assert alive
    assert calls <= 2, "ProcessTree made #{calls} file_server calls"
  end

  test "deriving the profile of a project with every source makes no file_server call",
       %{root: root} do
    write(root, "mix.exs", "defp deps, do: [{:phoenix, \"~> 1.8\"}]")
    write(root, "package.json", ~s({"dependencies": {"react": "1"}}))
    write(root, "pyproject.toml", "dependencies = [\"fastapi\", \"pytest\"]")
    write(root, "requirements.txt", "pandas\n")

    write(
      root,
      "_management/ci.json",
      ~s({"stages": [{"name": "tests", "command": "mix test"}]})
    )

    write(root, "_management/GUIDE.md", "# Guide\n## Already exists\n")
    write(root, "_management/MAP.md", "### `A`\n### `B`\n")

    {calls, profile} = file_server_calls(fn -> Profile.derive(root) end)

    assert "fastapi" in profile.stack and "react" in profile.stack and "phoenix" in profile.stack
    assert profile.proof == "mix test"
    assert "MAP.md indexes 2 modules" in profile.conventions
    assert calls <= 2, "Profile.derive made #{calls} file_server calls"
  end

  # Three of each, so a single stat put back through the server (once per call) breaks the cap.
  test "creating worktrees and reusing them makes no file_server call", %{root: root} do
    repo = Path.join(root, "repo")
    write(repo, "a.txt", "a\n")
    git!(repo, ["init", "-b", "main"])

    File.write!(
      Path.join([repo, ".git", "config"]),
      "[user]\n\temail = factory@test.local\n\tname = Test Factory\n",
      [:append]
    )

    git!(repo, ["add", "-A"])
    git!(repo, ["commit", "-m", "init"])
    opts = [base: Path.join(root, "wt/deep/er"), free_mb: fn _ -> :unknown end, report: true]

    codes = ~w(T-001 T-002 T-003)

    {calls, {created, reused}} =
      file_server_calls(fn ->
        {Enum.map(codes, &Worktree.ensure(repo, 7, &1, opts)),
         Enum.map(codes, &Worktree.ensure(repo, 7, &1, opts))}
      end)

    for {{:ok, tree, :created}, {:ok, again, :reused}} <- Enum.zip(created, reused) do
      assert again == tree
      assert File.read!(Path.join(tree, "a.txt")) =~ "a"
    end

    assert length(created) == 3 and Enum.all?(created, &match?({:ok, _, :created}, &1))
    assert calls <= 2, "Worktree.ensure made #{calls} file_server calls"
  end

  # Three times, so a single read, write or stat put back through the server breaks the cap.
  test "reading and saving the roadmap state makes no file_server call", %{root: root} do
    project = %Project{id: 0, path: root}

    {calls, results} =
      file_server_calls(fn ->
        for _ <- 1..3, do: {Phases.confirm_scope(project), Phases.state(project)}
      end)

    assert results == List.duplicate({:ok, %{"phases" => %{}}}, 3)
    assert File.exists?(Path.join(Conception.directory(project), "roadmap-state.json"))
    assert calls <= 2, "Phases.confirm_scope made #{calls} file_server calls"
  end

  test "keeping a canary tree makes no file_server call", %{root: root} do
    from = Path.join(root, "run")
    write(from, "a.txt", "a")
    write(from, "lib/b/c.ex", "c")
    write(from, ".hidden/d", "d")
    write(from, "node_modules/x/e.js", "e")
    to = Path.join(root, "kept/deep/er")

    {calls, :ok} = file_server_calls(fn -> Canary.copy_tree(from, to) end)

    assert File.read!(Path.join(to, "lib/b/c.ex")) == "c"
    assert File.read!(Path.join(to, ".hidden/d")) == "d"
    refute File.exists?(Path.join(to, "node_modules"))
    assert calls <= 2, "Canary.copy_tree made #{calls} file_server calls"
  end

  test "listing the files of a project makes no file_server call", %{root: root} do
    for dir <- 1..3, n <- 1..4, do: write(root, "lib/d#{dir}/m#{n}.ex", "x")
    write(root, "lib/.hidden.ex", "x")

    {calls, listed} = file_server_calls(fn -> Files.list(root, "**/*.ex") end)

    assert {:ok, files} = listed
    assert length(files) == 12
    assert "lib/d2/m3.ex" in files
    assert calls <= 2, "Files.list made #{calls} file_server calls"
  end

  # R-CI20: the next three were the top of the census at 8258a17 (the dispatch's lockfile digest;
  # the write and cleanup helpers of the queue, batch, code-map and dev-build tests).
  test "the lockfile digest makes no file_server call", %{root: root} do
    write(root, "lf/package-lock.json", ~s({"a": 1}\n))
    write(root, "lf/mix.lock", "%{}\n")
    write(root, "crlf/package-lock.json", ~s({"a": 1}\r\n))
    write(root, "crlf/mix.lock", "%{}\r\n")
    [lf, crlf] = [Path.join(root, "lf"), Path.join(root, "crlf")]

    {calls, digests} = file_server_calls(fn -> for _ <- 1..3, do: Setup.lock_digest(lf) end)

    assert digests == List.duplicate(Setup.lock_digest(crlf), 3)
    refute hd(digests) == Setup.lock_digest(root)
    assert calls <= 2, "Setup.lock_digest made #{calls} file_server calls"
  end

  test "the queue tests' write helper makes no file_server call", %{root: root} do
    {calls, _} =
      file_server_calls(fn ->
        for n <- 1..3, do: QueueWorkerCase.write(root, "d#{n}/deep/f.txt", "#{n}")
      end)

    assert File.read!(Path.join(root, "d3/deep/f.txt")) == "3"
    assert calls <= 2, "QueueWorkerCase.write made #{calls} file_server calls"
  end

  test "removing a git tree raw makes no file_server call and answers like File.rm_rf",
       %{root: root} do
    # A commit leaves read-only objects, the case `File.rm/1` makes writable on Windows.
    [raw, twin] =
      for side <- ["raw", "twin"] do
        repo = Path.join(root, side)
        write(repo, "a/b.txt", "b\n")
        git!(repo, ["init", "-b", "main"])
        git!(repo, ["-c", "user.email=f@t.local", "-c", "user.name=F", "add", "-A"])
        git!(repo, ["-c", "user.email=f@t.local", "-c", "user.name=F", "commit", "-m", "init"])
        repo
      end

    {calls, {:ok, removed}} = file_server_calls(fn -> RawFile.rm_rf(raw) end)
    {:ok, expected} = File.rm_rf(twin)

    # Same count, not same names: two commits a second apart get different object names.
    assert length(removed) == length(expected)
    assert Path.join(raw, ".git/HEAD") in removed and Path.join(raw, "a/b.txt") in removed
    refute File.exists?(raw)
    assert calls <= 2, "RawFile.rm_rf made #{calls} file_server calls"
  end

  defp write(root, path, content) do
    absolute = Path.join(root, path)
    File.mkdir_p!(Path.dirname(absolute))
    File.write!(absolute, content)
  end

  defp git!(root, args) do
    {:ok, %{code: 0}} = Command.run(root, "git", args)
  end

  defp file_server_calls(fun) do
    server = Process.whereis(:file_server_2)
    1 = :erlang.trace(server, true, [:receive])

    result =
      try do
        fun.()
      after
        :erlang.trace(server, false, [:receive])
      end

    ref = :erlang.trace_delivered(server)

    receive do
      {:trace_delivered, ^server, ^ref} -> :ok
    end

    {count(server, 0), result}
  end

  defp count(server, n) do
    me = self()

    receive do
      {:trace, ^server, :receive, {:"$gen_call", {^me, _tag}, _request}} -> count(server, n + 1)
      {:trace, ^server, :receive, _other} -> count(server, n)
    after
      0 -> n
    end
  end
end
