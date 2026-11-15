defmodule Factory.Foundation.P4StoreSealTest do
  @moduledoc """
  P4 of the foundation proof — a dependency store changed from outside. A file of the store's
  `.bin` (then, in the same project, a top entry) is removed directly in the store: the next task
  whose tree asks for that digest (`Factory.Queue.Workspace.for_task/3`, the machine's road)
  sets off the installation again in place and runs with a whole store, and the task that was
  already linked to it sees the binary again through its own links.

  Only for `share: {:link, _}` (a store); the installer is the machine's double.
  """

  use Factory.QueueWorkerCase, async: false

  import Factory.FoundationCase

  alias Factory.Foundation
  alias Factory.Queue.Setup
  alias Factory.Queue.Workspace

  @moduletag :foundation
  @moduletag :capture_log
  @moduletag timeout: 240_000

  defp tree!(project, code, opts) do
    task = wt_task!(project, %{status: :ready, code: code}, "src/", nil)

    {:ok, %{root: tree}} =
      Workspace.for_task(Repo.preload(task, [:project, :areas]), :builder, opts)

    tree
  end

  for sheet <- Foundation.applicable(:p4) do
    @tag foundation: {:p4, sheet.id}
    @tag ecosystem: sheet.id
    test "#{cell(sheet, :p4)} a store written from outside is installed again in place and " <>
           "every linked tree sees it whole" do
      sheet = Foundation.sheet!(unquote(sheet.id))
      {manifest, manifest_text} = sheet.manifest
      {lockfile, lock_text} = sheet.lockfile
      deps = sheet.deps_dir
      base = base!("p4")

      root =
        repo!(Path.join(base, "repo"), %{
          ".gitignore" => deps <> "/\n",
          manifest => manifest_text,
          lockfile => lock_text
        })

      project = project_at!(root)
      {runner, calls} = setup_double(sheet)
      opts = wt_opts(base, setup_runner: runner)

      one = tree!(project, "T-001", opts)
      assert calls.() == 1

      store =
        Path.join([base, "wt", to_string(project.id), "_deps", Setup.lock_digest(one), deps])

      binary = ".bin/pkg-a"
      assert File.regular?(Path.join([one, deps, binary]))

      # A file of the store's .bin removed by hand.
      File.rm!(Path.join(store, binary))
      two = tree!(project, "T-002", opts)
      assert calls.() == 2, "the store was not installed again"
      assert File.regular?(Path.join(store, binary))
      assert File.regular?(Path.join([two, deps, binary]))
      assert File.regular?(Path.join([one, deps, binary])), "the linked tree lost the binary"

      # A top entry of the store removed by hand.
      File.rm_rf!(Path.join(store, "pkg-b"))
      three = tree!(project, "T-003", opts)
      assert calls.() == 3, "the store was not installed again"
      assert File.regular?(Path.join([three, deps, "pkg-b/package.json"]))
      assert File.regular?(Path.join([one, deps, "pkg-b/package.json"]))

      record!(:p4, sheet.id, Foundation.degree(sheet, :p4))
    end
  end
end
