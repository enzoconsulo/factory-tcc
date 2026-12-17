defmodule Factory.Bench.SetupShareTest do
  @moduledoc """
  Bench (FAB-503.5): what a new worktree pays for its `node_modules`, linked from the store of
  its lockfile (`Factory.Queue.Setup`) or installed. As in a real round, the main has NO
  `node_modules`; the "install" is a double that copies a fake one of 3 000 files (300 packages
  of 10 files, kept outside the repository) where it is called, the floor of a real `npm ci` from
  a warm cache (no network, no resolution). The first tree pays the install in the store and the
  links; the second, the links only.

  Excluded from `mix test` and from `mix factory.ci`. Run it with

      mix test --only bench test/factory/bench/setup_share_test.exs
  """

  use ExUnit.Case, async: false

  @moduletag :bench
  @moduletag :capture_log
  @moduletag timeout: 600_000

  alias Factory.Queue.Workspace
  alias Factory.Tools.Command

  @packages 300
  @files_per_package 10

  defp git!(dir, args) do
    {:ok, %{code: 0, stdout: out}} = Command.run(dir, "git", args)
    String.trim(out)
  end

  defp write(root, path, content) do
    absolute = Path.join(root, path)
    File.mkdir_p!(Path.dirname(absolute))
    File.write!(absolute, content)
  end

  setup do
    base = Path.join(System.tmp_dir!(), "bench-setup-#{System.unique_integer([:positive])}")
    root = Path.join(base, "repo")
    File.mkdir_p!(root)
    on_exit(fn -> File.rm_rf(base) end)

    git!(root, ["init", "-b", "main"])
    git!(root, ["config", "user.email", "factory@test.local"])
    git!(root, ["config", "user.name", "Factory Test"])
    write(root, ".gitignore", "node_modules/\n")
    write(root, "package.json", ~s({"name": "bench"}\n))
    write(root, "package-lock.json", ~s({"lockfileVersion": 3}\n))
    git!(root, ["add", "-A"])
    git!(root, ["commit", "-m", "initial"])

    fixture = Path.join(base, "fixture")

    for p <- 1..@packages, f <- 1..@files_per_package do
      write(fixture, "node_modules/pkg-#{p}/lib/f#{f}.js", "module.exports = #{f}\n")
    end

    %{base: base, root: root, fixture: fixture}
  end

  defp dispatch(ctx, code, extra) do
    task = %{
      code: code,
      project: %{id: 1, path: ctx.root},
      areas: [%{path: "src/a.js"}]
    }

    opts =
      [
        isolation: :worktree,
        worktree_base: Path.join(ctx.base, "wt"),
        free_mb: fn _ -> {:ok, 100_000} end
      ] ++ extra

    {micros, {:ok, %{root: tree}}} =
      :timer.tc(fn -> Workspace.for_task(task, :builder, opts) end)

    {div(micros, 1000), tree}
  end

  test "a new worktree: node_modules linked from the store x installed", ctx do
    {:ok, installs} = Agent.start_link(fn -> 0 end)

    copy = fn dir, _program, _args ->
      Agent.update(installs, &(&1 + 1))
      {:ok, _} = File.cp_r(Path.join(ctx.fixture, "node_modules"), Path.join(dir, "node_modules"))
      {:ok, %{code: 0, stdout: ""}}
    end

    {first_ms, first} = dispatch(ctx, "T-001", setup_runner: copy)
    {linked_ms, linked} = dispatch(ctx, "T-002", setup_runner: copy)
    {installed_ms, installed} = dispatch(ctx, "T-003", setup_runner: copy, share_deps: false)

    refute File.exists?(Path.join(ctx.root, "node_modules"))
    assert Agent.get(installs, & &1) == 2

    for tree <- [first, linked] do
      assert {:ok, %File.Stat{type: :symlink}} =
               File.lstat(Path.join(tree, "node_modules/pkg-1"))
    end

    assert {:ok, %File.Stat{type: :directory}} =
             File.lstat(Path.join(installed, "node_modules/pkg-1"))

    IO.puts("""

    worktree with #{@packages * @files_per_package} files in node_modules
      first of a lockfile: #{first_ms} ms (install in the store + links)
      linked:              #{linked_ms} ms
      installed:           #{installed_ms} ms (copy, the floor of a warm npm ci)
    """)
  end
end
