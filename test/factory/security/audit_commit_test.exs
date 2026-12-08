defmodule Factory.Security.AuditCommitTest do
  @moduledoc """
  The audit of the LAST phase of the roadmap commits its own report (FAB-707.9); a phase before it
  leaves the report for the next task's commit (`Queue.Worker.Commit`); a failed audit commits
  nothing. Real git.

  "Last" is the roadmap's fact (every other phase `done`, as the delivery package's), NOT the
  largest `position` in the database: each phase plan inserts its own row from position 1, so
  while the audit of P1 runs P1 is the only row.
  """

  use Factory.DataCase, async: false

  alias Factory.Conception
  alias Factory.Projects.Phase
  alias Factory.Projects.Project
  alias Factory.Provider.Fake
  alias Factory.Security.Audit.Worker

  setup do
    root = Path.join(System.tmp_dir!(), "audit-commit-#{System.unique_integer([:positive])}")
    File.mkdir_p!(root)
    on_exit(fn -> File.rm_rf(root) end)

    project =
      %Project{}
      |> Project.changeset(%{name: "ac-#{System.unique_integer([:positive])}", path: root})
      |> Repo.insert!()

    # The roadmap of two phases, P1 done and P2 the one being worked on: P2 is the last.
    dir = Conception.directory(project)
    File.mkdir_p!(dir)

    File.write!(
      Path.join(dir, "roadmap.json"),
      Jason.encode!(%{"phases" => [%{"id" => "P1"}, %{"id" => "P2"}]})
    )

    File.write!(
      Path.join(dir, "roadmap-state.json"),
      Jason.encode!(%{
        "phases" => %{"P1" => %{"status" => "done"}, "P2" => %{"status" => "planned"}}
      })
    )

    git(root, ["init", "-q"])
    git(root, ["config", "user.email", "t@t"])
    git(root, ["config", "user.name", "t"])
    File.write!(Path.join(root, "a.txt"), "a")
    git(root, ["add", "-A"])
    git(root, ["commit", "-q", "-m", "init"])

    %{project: project, root: root, dir: dir}
  end

  defp git(root, args), do: {_, 0} = System.cmd("git", args, cd: root, stderr_to_stdout: true)
  defp status(root), do: elem(System.cmd("git", ["status", "--porcelain"], cd: root), 0)
  defp head(root), do: elem(System.cmd("git", ["rev-parse", "HEAD"], cd: root), 0)

  defp phase!(project, version, position) do
    %Phase{}
    |> Phase.changeset(%{
      project_id: project.id,
      version: version,
      title: "t",
      position: position
    })
    |> Repo.insert!()
  end

  defp clean_answer do
    text = "```json\n" <> Jason.encode!(%{"findings" => []}) <> "\n```"
    {:ok, needle} = Fake.start(script: [Fake.response(blocks: [%{type: :text, text: text}])])
    needle
  end

  test "the last phase of the roadmap: the tree is clean and the report is in HEAD", ctx do
    _p1 = phase!(ctx.project, "P1", 1)
    p2 = phase!(ctx.project, "P2", 1)

    assert :ok = Worker.audit(ctx.project, p2, needle: clean_answer())

    assert status(ctx.root) == ""
    {files, 0} = System.cmd("git", ["show", "--name-only", "--format=%s", "HEAD"], cd: ctx.root)
    assert files =~ "chore(security): audit, phase P2"
    assert files =~ "_management/security/phase-P2.md"
    refute files =~ "roadmap"
  end

  # The mutation that returns to the database's criterion (the largest position) fails here: P1
  # is the only row in `phases` while its audit runs, so it IS the largest, and it is not the last.
  test "a phase before the last, the only one planned in the database: nothing is committed",
       ctx do
    p1 = phase!(ctx.project, "P1", 1)

    File.write!(
      Path.join(ctx.dir, "roadmap-state.json"),
      Jason.encode!(%{"phases" => %{"P1" => %{"status" => "planned"}}})
    )

    git(ctx.root, ["commit", "-q", "-am", "state"])
    before = head(ctx.root)

    assert :ok = Worker.audit(ctx.project, p1, needle: clean_answer())

    assert head(ctx.root) == before
    assert File.exists?(Path.join(ctx.root, "_management/security/phase-P1.md"))
    assert status(ctx.root) =~ "?? _management/security/"
  end

  test "a phase before the last, with the next one already in the database: nothing either",
       ctx do
    p1 = phase!(ctx.project, "P1", 1)
    _p2 = phase!(ctx.project, "P2", 1)

    File.write!(
      Path.join(ctx.dir, "roadmap-state.json"),
      Jason.encode!(%{
        "phases" => %{"P1" => %{"status" => "planned"}, "P2" => %{"status" => "planned"}}
      })
    )

    git(ctx.root, ["commit", "-q", "-am", "state"])
    before = head(ctx.root)

    assert :ok = Worker.audit(ctx.project, p1, needle: clean_answer())

    assert head(ctx.root) == before
  end

  test "a project with no roadmap has no last phase: nothing is committed", ctx do
    p2 = phase!(ctx.project, "P2", 1)
    File.rm!(Path.join(ctx.dir, "roadmap.json"))
    git(ctx.root, ["commit", "-q", "-am", "no roadmap"])
    before = head(ctx.root)

    assert :ok = Worker.audit(ctx.project, p2, needle: clean_answer())

    assert head(ctx.root) == before
  end

  test "an audit that fails commits nothing", ctx do
    p2 = phase!(ctx.project, "P2", 1)
    before = head(ctx.root)
    {:ok, needle} = Fake.start(script: [Fake.response(blocks: [%{type: :text, text: "no json"}])])

    assert {:error, _} = Worker.audit(ctx.project, p2, needle: needle)
    assert head(ctx.root) == before
  end
end
