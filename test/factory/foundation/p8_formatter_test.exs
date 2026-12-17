defmodule Factory.Foundation.P8FormatterTest do
  @moduledoc """
  P8 of the foundation proof — what the factory writes does not fail a formatter. A project
  created by the factory's own function (`mix factory.plan`) in a repository with
  `core.autocrlf=true`; the factory writes its JSON in `_management/`; in the tree of a task, a
  format checker double (fails on CRLF and on a text file with no final newline, and honours an
  ignore list that holds `_management/`, as the planner's doctrine asks a foundation to) is the
  project's `tests` stage, and the verifier gate passes. The JSON the factory wrote ends in a
  newline even for a checker that does not ignore `_management/`.
  """

  use Factory.QueueWorkerCase, async: false

  import Factory.FoundationCase

  alias Factory.Management.Json
  alias Factory.Provider.Fake
  alias Factory.Queue.Worker
  alias Factory.Queue.Workspace
  alias Factory.Tasks.Task, as: TaskSchema
  alias Mix.Tasks.Factory.Plan

  @moduletag :foundation
  @moduletag :capture_log
  @moduletag timeout: 240_000

  @checker """
  const fs = require('fs');
  const path = require('path');
  const ignored = fs.readFileSync('.fmtignore', 'utf8').split('\\n').filter(Boolean);
  const bad = [];
  function walk(dir) {
    for (const name of fs.readdirSync(dir)) {
      const rel = path.posix.join(dir, name);
      if (name === '.git' || name === 'node_modules') continue;
      if (ignored.some((prefix) => (rel + '/').startsWith(prefix))) continue;
      if (fs.statSync(rel).isDirectory()) { walk(rel); continue; }
      const text = fs.readFileSync(rel, 'utf8');
      if (text.includes('\\r\\n')) bad.push(rel + ': CRLF');
      else if (text.length > 0 && !text.endsWith('\\n')) bad.push(rel + ': no final newline');
    }
  }
  walk('.');
  if (bad.length) { console.error(bad.join('\\n')); process.exit(1); }
  """

  setup do
    test_provider!()
  end

  defp plan_needle do
    tasks =
      for id <- 1..8 do
        %{
          "id" => id,
          "title" => "task #{id}",
          "goal" => "part #{id} of the system exists",
          "context" => "builds on what already exists",
          "areas" => ["src/part_#{id}.txt" | if(id == 1, do: ["_management/ci.json"], else: [])],
          "criteria" => [%{"text" => "part #{id} works", "command" => "node --version"}],
          "dependencies" => []
        }
      end

    text = "Here is the plan:\n\n```json\n#{Jason.encode!(%{"tasks" => tasks})}\n```\n"
    # The configured provider is the queue's `TestProvider`, which reads the script from here.
    script!([Fake.response(blocks: [text(text)])])
  end

  @tag foundation: {:p8, :any}

  @tag ecosystem: :any
  test "#{cell(:any, :p8)} a project the factory created, under core.autocrlf=true, passes a " <>
         "format check in a task's tree" do
    base = base!("p8")
    root = Path.join(base, "repo")
    name = "foundation-p8-#{System.unique_integer([:positive])}"

    assert {:ok, %{project: project}} =
             Plan.plan("build something new", name, needle: plan_needle(), path: root)

    git!(root, ["config", "core.autocrlf", "true"])
    git!(root, ["config", "user.email", "factory@test.local"])
    git!(root, ["config", "user.name", "Factory Test"])

    # What the factory writes in `_management/`, and the project's own format check.
    state = %{"phases" => [%{"id" => "P1", "state" => "planned"}]}
    write!(root, "_management/roadmap-state.json", Json.encode!(state))
    write!(root, "_management/quality-gates.json", Json.encode!(%{"gates" => []}))

    ci = %{"stages" => [%{"name" => "tests", "command" => "node fmt-check.js"}]}
    write!(root, "_management/ci.json", Json.encode!(ci))
    write!(root, "fmt-check.js", @checker)
    write!(root, ".fmtignore", "_management/\n")
    write!(root, "src/a.txt", "one\ntwo\n")
    git!(root, ["add", "-A"])
    git!(root, ["commit", "-m", "the format check"])

    opts = wt_opts(base)
    task = task!(project, %{status: :ready, code: "T-900"})
    area!(task, "src/b.txt")
    criterion_with_command!(task, "it runs", "node --version")

    {:ok, %{root: tree}} =
      Workspace.for_task(Repo.preload(task, [:project, :areas]), :builder, opts)

    write!(tree, "src/b.txt", "b\n")
    git!(tree, ["add", "-A"])
    git!(tree, ["commit", "-m", "T-900: a slice"])

    for file <- ["_management/roadmap-state.json", "_management/quality-gates.json"] do
      text = File.read!(Path.join(tree, file))
      assert String.ends_with?(text, "\n"), "#{file} has no final newline"
      refute text =~ "\r\n", "#{file} is CRLF"
    end

    task = task |> Ecto.Changeset.change(status: :in_testing, attempts: 1) |> Repo.update!()
    quiet_verifier()
    assert :ok = Worker.execute(task.id, :verifier, opts)

    assert Repo.get!(TaskSchema, task.id).status == :in_review,
           "the format check failed in the task's tree"

    record!(:p8, :any, :double)
  end
end
