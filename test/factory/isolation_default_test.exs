defmodule Factory.IsolationDefaultTest do
  @moduledoc """
  The isolation a dispatch gets when nobody names one (R-W10): a task in its own worktree. The
  shared tree is the reserve, and only the exact value `:shared` of `config :factory, :isolation`
  picks it. The suite itself pins `:shared` (`config/test.exs`), so every test here sets the key
  and puts it back as it found it.
  """

  use ExUnit.Case, async: false

  alias Factory.Publishing.Worktree
  alias Factory.Queue.Workspace
  alias Factory.Tools.Command

  setup do
    found = Application.fetch_env(:factory, :isolation)

    on_exit(fn ->
      case found do
        {:ok, value} -> Application.put_env(:factory, :isolation, value)
        :error -> Application.delete_env(:factory, :isolation)
      end
    end)

    :ok
  end

  defp configured(value) do
    Application.put_env(:factory, :isolation, value)
    Worktree.isolation()
  end

  describe "Worktree.isolation/0" do
    test "answers the mode the configuration names" do
      assert configured(:shared) == :shared
      assert configured(:worktree) == :worktree
    end

    test "is :worktree when the key is absent" do
      Application.delete_env(:factory, :isolation)

      assert Worktree.isolation() == :worktree
    end

    test "is :worktree for any value that is not exactly :shared" do
      assert configured(:shard) == :worktree
      assert configured("shared") == :worktree
      assert configured(nil) == :worktree
    end
  end

  describe "a dispatch with no isolation option" do
    setup do
      base = Path.join(System.tmp_dir!(), "iso-#{System.unique_integer([:positive])}")
      root = Path.join(base, "repo")
      wt = Path.join(base, "wt")
      File.mkdir_p!(root)
      File.mkdir_p!(wt)
      on_exit(fn -> File.rm_rf(base) end)

      git!(root, ["init", "-b", "main"])
      git!(root, ["config", "user.email", "factory@test.local"])
      git!(root, ["config", "user.name", "Factory Test"])
      File.write!(Path.join(root, "README.md"), "hello\n")
      git!(root, ["add", "-A"])
      git!(root, ["commit", "-m", "initial"])

      task = %{code: "T-001", project: %{id: System.unique_integer([:positive]), path: root}}

      opts = [
        worktree_base: wt,
        free_mb: fn _ -> {:ok, 100_000} end,
        gate_attempts: 2,
        gate_sleep_ms: 5
      ]

      %{root: root, wt: wt, task: task, opts: opts}
    end

    defp git!(dir, args) do
      {:ok, %{code: 0, stdout: out}} = Command.run(dir, "git", args)
      String.trim(out)
    end

    test "works in the task's own tree when the key is absent",
         %{root: root, wt: wt, task: task, opts: opts} do
      Application.delete_env(:factory, :isolation)

      assert {:ok, %{mode: :worktree, root: tree}} = Workspace.for_task(task, :builder, opts)
      assert tree != root
      assert String.starts_with?(Path.expand(tree), Path.expand(wt))
      assert git!(tree, ["rev-parse", "--abbrev-ref", "HEAD"]) == "task/T-001"
    end

    test "works in the project's tree when the configuration names the reserve",
         %{root: root, task: task, opts: opts} do
      Application.put_env(:factory, :isolation, :shared)

      assert {:ok, %{mode: :shared, root: ^root}} = Workspace.for_task(task, :builder, opts)
    end
  end
end
