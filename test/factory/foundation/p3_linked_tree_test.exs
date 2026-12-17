defmodule Factory.Foundation.P3LinkedTreeTest do
  @moduledoc """
  P3 of the foundation proof — an installer in a tree that shares its dependencies. The tree of
  a task whose areas touch no manifest takes them from the main's road (`Factory.Queue.Setup`:
  a link to the store of the lockfile for `share: {:link, _}`, a copy of the main's for
  `share: {:copy, _}`); the scripted builder then asks, through its `run` tool, for (a) the
  installer with a manifest that has one package LESS, (b) the installer of a new package with a
  binary, (c) the frozen installer. Afterwards the shared side is as it was: the store (every
  file and `.bin`), or the main tree's dependency directory.

  Node runs the REAL `npm --offline` on packages packed inside the test; the others use doubles.
  """

  use Factory.QueueWorkerCase, async: false

  import Factory.FoundationCase

  alias Factory.Foundation
  alias Factory.Queue.Setup
  alias Factory.Queue.Worker
  alias Factory.Queue.Workspace
  alias Factory.Tools.Command

  @moduletag :foundation
  @moduletag :capture_log
  @moduletag timeout: 400_000

  setup do
    test_provider!()
  end

  defp builder_session!(task, sheet, opts, extra_blocks) do
    [program | args] = sheet.installer

    script!(
      builder_script(
        [
          run_block("1", sheet.installer),
          run_block("2", [program | Enum.take(args, 1)] ++ extra_blocks ++ Enum.drop(args, 1)),
          run_block("3", sheet.frozen),
          write_block("4", "src/a.txt", "built\n"),
          report("installed three ways")
        ]
        |> Enum.reject(&is_nil/1)
      )
    )

    assert :ok = Worker.execute(task.id, :builder, opts)
  end

  for sheet <- Foundation.applicable(:p3) do
    if sheet.id == :node and is_nil(System.find_executable("npm")) do
      @tag skip: "npm is not in the PATH: P3 of Node runs the real installer"
    end

    @tag foundation: {:p3, sheet.id}

    @tag ecosystem: sheet.id
    test "#{cell(sheet, :p3)} three installers asked in a shared tree leave the shared side " <>
           "as it was" do
      sheet = Foundation.sheet!(unquote(sheet.id))
      base = base!("p3")
      prove(sheet, base)
      record!(:p3, sheet.id, Foundation.degree(sheet, :p3))
    end
  end

  # --- Node: a junction to the store, the real npm ------------------------------------------

  defp prove(%{id: :node} = sheet, base) do
    pkgs = npm_packages!(base, ["pkg-a", "pkg-b", "pkg-c"])
    {manifest, manifest_text} = sheet.manifest
    root = Path.join(base, "repo")
    File.mkdir_p!(root)
    write!(root, manifest, manifest_text)
    {:ok, %{code: 0}} = Command.run(root, "npm", ["install", "--offline"], timeout: 120_000)
    File.rm_rf!(Path.join(root, "node_modules"))
    repo!(root, %{".gitignore" => "node_modules/\n"})

    project = project_at!(root)
    project_wt = Path.join([base, "wt", to_string(project.id)])
    beside!(pkgs, project_wt)
    beside!(pkgs, Path.join(project_wt, "_deps"))
    opts = wt_opts(base)

    first = wt_task!(project, %{status: :ready, code: "T-001"}, "src/", nil)

    {:ok, %{root: _}} =
      Workspace.for_task(Repo.preload(first, [:project, :areas]), :builder, opts)

    task = wt_task!(project, %{status: :ready, code: "T-002"}, "src/", nil)

    {:ok, %{root: tree}} =
      Workspace.for_task(Repo.preload(task, [:project, :areas]), :builder, opts)

    store = Path.join([project_wt, "_deps", Setup.lock_digest(tree), "node_modules"])
    before = census(store)
    assert "pkg-b" in before.bin

    # (a) a manifest with one package less than the store.
    write!(tree, manifest, sheet.smaller_manifest)
    builder_session!(task, sheet, opts, [Path.join(pkgs, "pkg-c-1.0.0.tgz")])

    assert census(store) == before, "the store changed under a tree linked to it"
  end

  # --- a copy of the main's dependency directory (Elixir), doubles ------------------------

  defp prove(%{deps_dir: deps_dir} = sheet, base) do
    {manifest, manifest_text} = sheet.manifest
    {lockfile, lock_text} = sheet.lockfile

    root =
      repo!(Path.join(base, "repo"), %{
        ".gitignore" => "#{deps_dir}/\n_build/\n",
        manifest => manifest_text,
        lockfile => lock_text
      })

    Enum.each(sheet.double, fn {path, content} -> write!(root, path, content) end)
    main_deps = Path.join(root, deps_dir)
    before = census(main_deps)
    {setup_runner, _calls} = setup_double(sheet)

    run_runner = fn tree, _program, _args, _opts ->
      File.rm_rf!(Path.join([tree, deps_dir, "dep_b"]))
      write!(tree, Path.join([deps_dir, "dep_c", "mix.exs"]), "new\n")
      {:ok, %{code: 0, stdout: "", stderr: "", duration_ms: 1, reason: :normal}}
    end

    project = project_at!(root)
    opts = wt_opts(base, setup_runner: setup_runner, run_runner: run_runner)
    task = wt_task!(project, %{status: :ready, code: "T-002"}, "src/", nil)

    {:ok, %{root: tree}} =
      Workspace.for_task(Repo.preload(task, [:project, :areas]), :builder, opts)

    write!(tree, manifest, sheet.smaller_manifest)
    builder_session!(task, sheet, opts, ["dep_c"])

    assert census(main_deps) == before, "the main tree's #{deps_dir} changed"
  end
end
