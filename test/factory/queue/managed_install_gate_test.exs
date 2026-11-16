defmodule Factory.Queue.ManagedInstallGateTest do
  @moduledoc """
  `Factory.Queue.ManagedInstall` through the machine's gate of heavy commands (FAB-503.7): with
  the memory tight, an agent's installer waits for the slot held by another heavy command.

  `async: false`, apart from `Factory.Queue.ManagedInstallTest`: the test sets the GLOBAL
  `config :factory, :machine_free_memory` (every heavy command of the VM reads it), and the slots
  of `Factory.Capacity.heavy/2` are `:global` locks of the VM. Run beside the asynchronous
  modules, a suite or an install of another test would hold the only slot and the `holder` here
  would wait past its ceiling, while the tight memory leaked into those neighbours. ExUnit runs
  the synchronous modules after all the asynchronous ones: nobody else holds a slot (R-CI19).
  """

  use ExUnit.Case, async: false

  alias Factory.Publishing.Worktree
  alias Factory.Queue.ManagedInstall
  alias Factory.Tools.Command

  setup do
    base =
      Path.join(
        System.tmp_dir!(),
        "minst-gate-#{System.pid()}-#{System.unique_integer([:positive])}"
      )

    root = Path.join(base, "repo")
    wt = Path.join(base, "wt")
    File.mkdir_p!(root)
    File.mkdir_p!(wt)
    on_exit(fn -> File.rm_rf(base) end)

    git!(root, ["init", "-b", "main"])
    git!(root, ["config", "user.email", "factory@test.local"])
    git!(root, ["config", "user.name", "Factory Test"])
    write(root, ".gitignore", "node_modules/\n")
    write(root, "package.json", ~s({"name": "x"}\n))
    write(root, "package-lock.json", ~s({"lockfileVersion": 3}\n))
    git!(root, ["add", "-A"])
    git!(root, ["commit", "-m", "node project"])

    previous = Application.get_env(:factory, :machine_free_memory)
    Application.put_env(:factory, :machine_free_memory, fn -> 500 end)
    on_exit(fn -> Application.put_env(:factory, :machine_free_memory, previous) end)

    %{root: root, wt: wt, id: System.unique_integer([:positive])}
  end

  defp git!(dir, args) do
    {:ok, %{code: 0, stdout: out}} = Command.run(dir, "git", args)
    String.trim(out)
  end

  defp write(root, path, content) do
    absolute = Path.join(root, path)
    File.mkdir_p!(Path.dirname(absolute))
    File.write!(absolute, content)
  end

  defp tree!(ctx, code) do
    {:ok, tree} =
      Worktree.ensure(ctx.root, ctx.id, code, base: ctx.wt, free_mb: fn _ -> {:ok, 100_000} end)

    tree
  end

  test "with the memory tight it waits for the slot held by another heavy command", ctx do
    tree = tree!(ctx, "T-002")
    test = self()

    holder =
      Task.async(fn ->
        Factory.Capacity.heavy(fn ->
          send(test, :held)

          receive do
            :release -> :ok
          end
        end)
      end)

    assert_receive :held, 2_000

    runner = fn _tree, _program, _args, _opts ->
      send(test, :installing)
      {:ok, %{code: 0, stdout: "", stderr: "", duration_ms: 1, reason: :normal}}
    end

    install = Task.async(fn -> ManagedInstall.run(tree, "npm", ["install"], runner: runner) end)
    refute_receive :installing, 700

    send(holder.pid, :release)
    assert_receive :installing, 3_000
    assert {:ok, %{code: 0}} = Task.await(install, 5_000)
    Task.await(holder)
  end
end
