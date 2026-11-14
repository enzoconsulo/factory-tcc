defmodule Factory.Queue.Worker.LotsTest do
  @moduledoc """
  The verification lot seen from the worker (`Factory.Queue.Worker.Lots`); the lot itself is
  covered in `Factory.Queue.VerifyBatchTest`.
  """

  # async: false: the sandboxed connection is shared with the processes the dispatch starts
  # (and, in `Factory.Queue.WorkerTest`, with a REAL Oban), which is global to the Repo.
  use Factory.QueueWorkerCase, async: false

  alias Factory.Queue.Worker
  alias Factory.Tasks.Task, as: TaskSchema

  describe "execute/3 — isolation: :worktree" do
    setup do
      provider_before = Application.get_env(:factory, :provider)
      Application.put_env(:factory, :provider, TestProvider)
      Application.put_env(:factory, :test_controller, self())

      on_exit(fn ->
        case provider_before do
          nil -> Application.delete_env(:factory, :provider)
          module -> Application.put_env(:factory, :provider, module)
        end

        Application.delete_env(:factory, :test_controller)
        Application.delete_env(:factory, :test_needle)
      end)

      base = Path.join(System.tmp_dir!(), "worker-wt-#{System.unique_integer([:positive])}")
      File.mkdir_p!(base)
      on_exit(fn -> File.rm_rf(base) end)

      root = git_root!()
      write(root, "lib/config.txt", "fine")
      write(root, "tools/touch.js", "")
      {:ok, _} = git(root, ["add", "-A"])
      {:ok, %{code: 0}} = git(root, ["commit", "-m", "initial"])
      project = project_at!(root)

      opts = [
        isolation: :worktree,
        worktree_base: base,
        free_mb: fn _ -> {:ok, 100_000} end,
        gate_attempts: 1,
        gate_sleep_ms: 1
      ]

      %{root: root, project: project, opts: opts, base: base}
    end

    # Three builds, a lot and a review: slow on Windows, not stuck.
    @tag timeout: 240_000
    test "in a lot, the refused task leaves the main and the task chained after it stays",
         %{root: root, project: project, opts: opts} do
      a =
        wt_task!(
          project,
          %{status: :in_testing, code: "T-542", title: "add a"},
          "lib/a.ex",
          "ls lib/a.ex"
        )

      b =
        wt_task!(
          project,
          %{status: :in_testing, code: "T-543", title: "add b"},
          "lib/b.ex",
          "ls lib/b.ex"
        )

      c =
        wt_task!(
          project,
          %{status: :in_testing, code: "T-544", title: "add c"},
          "lib/c.ex",
          "ls lib/c.ex"
        )

      for {task, path} <- [{a, "lib/a.ex"}, {b, "lib/b.ex"}, {c, "lib/c.ex"}],
          do: built!(project, task, opts, path, "code")

      lot = Keyword.put(opts, :verify_batch, 8)
      assert :ok = Worker.execute(a.id, :verifier, lot)

      assert Enum.map([a, b, c], &Repo.get!(TaskSchema, &1.id).status) ==
               List.duplicate(:in_review, 3)

      refuse!(b, lot)

      assert tracked?(root, "HEAD", "lib/a.ex")
      refute tracked?(root, "HEAD", "lib/b.ex")
      assert tracked?(root, "HEAD", "lib/c.ex")
      assert tracked?(root, "task/T-543", "lib/b.ex")
    end
  end
end
