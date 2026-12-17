defmodule Factory.Foundation.P9NewTreeTest do
  @moduledoc """
  P9 of the foundation proof — the project's suite runs in a new tree. After the foundation (the
  lockfile on the main) and a task whose tree installed the dependencies (and, where there is a
  store, after that store was damaged from outside), a new task that touches no manifest is born
  with the dependencies the machine gives it (linked to the store, copied or installed), and the
  verifier gate runs the project's suite — a command that uses a binary of the dependencies — in
  that tree, and it passes.

  Node runs the REAL `npm --offline` (store, `npx`); the others use the machine's double.
  """

  use Factory.QueueWorkerCase, async: false

  import Factory.FoundationCase

  alias Factory.Foundation
  alias Factory.Queue.Setup
  alias Factory.Queue.Worker
  alias Factory.Queue.Workspace
  alias Factory.Tasks.Task, as: TaskSchema
  alias Factory.Tools.Command

  @moduletag :foundation
  @moduletag :capture_log
  @moduletag timeout: 400_000

  setup do
    test_provider!()
  end

  defp ci(suite),
    do: Jason.encode!(%{"stages" => [%{"name" => "tests", "command" => suite}]}) <> "\n"

  defp tree!(task, opts) do
    {:ok, %{root: tree}} =
      Workspace.for_task(Repo.preload(task, [:project, :areas]), :builder, opts)

    tree
  end

  for sheet <- Foundation.applicable(:p9) do
    if sheet.id == :node and is_nil(System.find_executable("npm")) do
      @tag skip: "npm is not in the PATH: P9 of Node runs the real installer"
    end

    @tag foundation: {:p9, sheet.id}

    @tag ecosystem: sheet.id
    test "#{cell(sheet, :p9)} a new task's tree runs the suite with a binary of the " <>
           "dependencies" do
      sheet = Foundation.sheet!(unquote(sheet.id))
      base = base!("p9")
      {root, opts, suite} = project!(sheet, base)
      project = project_at!(root)
      if sheet.id == :node, do: npm_beside!(base, project)

      first = wt_task!(project, %{status: :ready, code: "T-001"}, "src/", nil)
      one = tree!(first, opts)
      damage!(sheet, one, base, project)

      task = wt_task!(project, %{status: :ready, code: "T-002"}, "src/", "node --version")
      tree = tree!(task, opts)
      write!(tree, "src/b.txt", "b\n")
      git!(tree, ["add", "-A"])
      git!(tree, ["commit", "-m", "T-002: a slice"])
      task = task |> Ecto.Changeset.change(status: :in_testing, attempts: 1) |> Repo.update!()

      quiet_verifier()
      assert :ok = Worker.execute(task.id, :verifier, opts)

      assert Repo.get!(TaskSchema, task.id).status == :in_review,
             "the suite `#{suite}` did not pass in the new tree"

      record!(:p9, sheet.id, Foundation.degree(sheet, :p9))
    end
  end

  # Node: the real lockfile of two packed packages, the store installed for real.
  defp project!(%{id: :node} = sheet, base) do
    _pkgs = npm_packages!(base, ["pkg-a", "pkg-b"])
    {manifest, manifest_text} = sheet.manifest
    # `npm test` runs `pkg-a` from `node_modules/.bin`, as a real suite runs vitest.
    scripted = manifest_text |> Jason.decode!() |> Map.put("scripts", %{"test" => "pkg-a"})
    root = Path.join(base, "repo")
    File.mkdir_p!(root)
    write!(root, manifest, Jason.encode!(scripted) <> "
")
    {:ok, %{code: 0}} = Command.run(root, "npm", ["install", "--offline"], timeout: 120_000)
    File.rm_rf!(Path.join(root, "node_modules"))
    suite = "npm test"
    repo!(root, %{".gitignore" => "node_modules/\n", "_management/ci.json" => ci(suite)})
    {root, wt_opts(base), suite}
  end

  defp project!(sheet, base) do
    {manifest, manifest_text} = sheet.manifest
    {lockfile, lock_text} = sheet.lockfile
    suite = "node #{sheet.tool}"
    {runner, _calls} = setup_double(sheet)

    root =
      repo!(Path.join(base, "repo"), %{
        ".gitignore" => "#{sheet.deps_dir}/\n_build/\n",
        manifest => manifest_text,
        lockfile => lock_text,
        "_management/ci.json" => ci(suite)
      })

    {root, wt_opts(base, setup_runner: runner), suite}
  end

  defp npm_beside!(base, project) do
    project_wt = Path.join([base, "wt", to_string(project.id)])
    beside!(Path.join(base, "pkgs"), project_wt)
    beside!(Path.join(base, "pkgs"), Path.join(project_wt, "_deps"))
  end

  # Where there is a store, a binary of it removed from outside (P4's state).
  defp damage!(%{id: :node}, tree, base, project) do
    store =
      Path.join([base, "wt", to_string(project.id), "_deps", Setup.lock_digest(tree)])

    bin = Path.join(store, "node_modules/.bin")
    assert {:ok, [_ | _] = names} = File.ls(bin)
    Enum.each(names, &File.rm!(Path.join(bin, &1)))
  end

  defp damage!(_sheet, _tree, _base, _project), do: :ok
end
