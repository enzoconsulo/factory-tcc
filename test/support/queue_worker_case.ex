defmodule Factory.QueueWorkerCase do
  @moduledoc """
  The common ground of the tests of `Factory.Queue.Worker` and of its parts
  (`test/factory/queue/worker_test.exs` and `test/factory/queue/worker/`): the data case with
  `Oban.Testing`, a project on a real directory in every test, the test providers and the
  helpers more than one of those files uses.
  """

  use ExUnit.CaseTemplate

  import Ecto.Query

  alias Factory.Agents.Supervisor, as: AgentSupervisor
  alias Factory.Projects.Project
  alias Factory.Provider.Fake
  alias Factory.Queue.ProjectGate
  alias Factory.Queue.Worker
  alias Factory.Queue.Workspace
  alias Factory.RawFile
  alias Factory.Repo
  alias Factory.Tasks.Area
  alias Factory.Tasks.Criterion
  alias Factory.Tasks.Cycle
  alias Factory.Tasks.Dispatch
  alias Factory.Tasks.Task, as: TaskSchema
  alias Factory.Tasks.Usage
  alias Factory.Tools.Command

  using do
    quote do
      use Oban.Testing, repo: Factory.Repo

      import Ecto
      import Ecto.Changeset
      import Ecto.Query
      import Factory.DataCase
      import Factory.QueueWorkerCase

      alias Factory.QueueWorkerCase.FullAgentTestProvider
      alias Factory.QueueWorkerCase.TestProvider
      alias Factory.Repo
    end
  end

  setup tags do
    Factory.DataCase.setup_sandbox(tags)
    :ok
  end

  # Test provider: runs INSIDE the agent process, so it snapshots the Registry before
  # answering — or hangs, when the test wants to kill it in flight. Delegates response
  # building to `Factory.Provider.Fake` for its deterministic usage.
  defmodule TestProvider do
    @moduledoc false
    @behaviour Factory.Provider

    alias Factory.Agents.Supervisor, as: AgentSupervisor
    alias Factory.Provider.Fake

    @impl Factory.Provider
    def chat(request, opts) do
      if owner = Application.get_env(:factory, :test_controller) do
        send(owner, {:in_flight, AgentSupervisor.list()})
        send(owner, {:requested, request})
        send(owner, {:chat_opts, opts})
      end

      case Application.get_env(:factory, :test_needle) do
        nil ->
          respond_by_mode()

        # When the model must REQUEST a tool, follow the `Fake.start/1` script instead.
        needle ->
          via_needle(request, opts, needle)
      end
    end

    defp respond_by_mode do
      case Application.get_env(:factory, :test_mode, :respond) do
        :hang -> Process.sleep(:infinity)
        :respond -> {:ok, Fake.response()}
        # The WALL signals (none is a work error); the loop records no usage.
        :quota_wall -> {:error, {:quota, Application.get_env(:factory, :test_reopens_at)}}
        :sandbox_unavailable -> {:error, :sandbox_unavailable}
        # The CLI returned no readable event: also a wall, but with a cap.
        :unreadable_output -> {:error, :unreadable_output}
        # Counter-example: an error that IS the work's, so it must not become a wall.
        :timeout -> {:error, :timeout}
      end
    end

    # "Death in flight AFTER report_result" needs the agent process alive and waiting when
    # the test kills the supervisor — not an error that would end the loop on its own.
    defp via_needle(request, opts, needle) do
      case Fake.chat(request, Keyword.put(opts, :needle, needle)) do
        {:error, :script_exhausted} -> hang_or_exhaust()
        other -> other
      end
    end

    defp hang_or_exhaust do
      if Application.get_env(:factory, :hang_after_needle, false) do
        Process.sleep(:infinity)
      else
        {:error, :script_exhausted}
      end
    end
  end

  # The same double, declared as a `:full_agent` provider (the family of the `claude` CLI): ONE
  # response per session, whose blocks already hold the tool calls it made.
  defmodule FullAgentTestProvider do
    @moduledoc false
    @behaviour Factory.Provider

    @impl Factory.Provider
    def family, do: :full_agent

    @impl Factory.Provider
    def chat(request, opts), do: TestProvider.chat(request, opts)
  end

  setup do
    project =
      %Project{}
      |> Project.changeset(%{
        name: "project-#{System.unique_integer([:positive])}",
        path: real_root!()
      })
      |> Repo.insert!()

    %{project: project}
  end

  def task!(project, attrs) do
    defaults = %{
      project_id: project.id,
      code: "T-#{100 + System.unique_integer([:positive])}",
      title: "a task"
    }

    %TaskSchema{}
    |> TaskSchema.changeset(Map.merge(defaults, attrs))
    |> Repo.insert!()
  end

  def generic_project!(domain \\ "presentation") do
    %Project{}
    |> Project.changeset(%{
      name: "project-#{System.unique_integer([:positive])}",
      path: real_root!(),
      domain: domain
    })
    |> Repo.insert!()
  end

  # A real directory without `.git`, private to each test. A path that does not exist makes the
  # builder's end-of-turn `git status` fail to even spawn, which is slow and flaky on Windows;
  # an existing non-repository takes the already tested "no git repository" branch instead.
  def real_root! do
    root = Path.join(System.tmp_dir!(), "worker-#{System.unique_integer([:positive])}")
    # Raw (FAB-503.5): a root per test of the queue, never queued on file_server_2.
    RawFile.mkdir_p!(root)
    on_exit(fn -> RawFile.rm_rf(root) end)
    root
  end

  def criterion_with_command!(task, text, command) do
    %Criterion{}
    |> Criterion.changeset(%{task_id: task.id, text: text, command: command, level: :executed})
    |> Repo.insert!()
  end

  def criterion_without_command!(task, text) do
    %Criterion{}
    |> Criterion.changeset(%{task_id: task.id, text: text})
    |> Repo.insert!()
  end

  # A real git repository in a temporary directory, to prove the end-of-turn commit without
  # touching any real tree.
  def git_root! do
    root = Path.join(System.tmp_dir!(), "worker-git-#{System.unique_integer([:positive])}")

    RawFile.mkdir_p!(root)
    {:ok, _} = git(root, ["init"])
    {:ok, _} = git(root, ["config", "user.email", "factory@test.local"])
    {:ok, _} = git(root, ["config", "user.name", "Factory Test"])

    on_exit(fn -> RawFile.rm_rf(root) end)
    root
  end

  def git(root, args), do: Command.run(root, "git", args)

  def write(root, path, content) do
    absolute = Path.join(root, path)
    RawFile.mkdir_p!(Path.dirname(absolute))
    File.write!(absolute, content, [:raw])
  end

  def last_commit_subject(root) do
    {:ok, %{stdout: output}} = git(root, ["log", "-1", "--pretty=%s"])
    String.trim(output)
  end

  def project_at!(root, domain \\ nil) do
    %Project{}
    |> Project.changeset(%{
      name: "project-git-#{System.unique_integer([:positive])}",
      path: root
    })
    |> then(&if domain, do: Ecto.Changeset.put_change(&1, :domain, domain), else: &1)
    |> Repo.insert!()
  end

  def area!(task, path) do
    %Area{}
    |> Area.changeset(%{task_id: task.id, path: path})
    |> Repo.insert!()
  end

  def approving_reviewer do
    [
      Fake.response(
        blocks: [
          %{
            type: :tool_use,
            id: "1",
            name: "report_result",
            arguments: %{"summary" => "[conformance] conforming"}
          }
        ],
        stop_reason: :tool_use
      ),
      Fake.response()
    ]
  end

  # FAB-403.5: the project's suite (ci.json, stage `tests`) runs in the verifier gate even
  # though no criterion of the task asks for it.
  def python_like_root!(tests_command) do
    root = git_root!()
    write(root, "pyproject.toml", "[project]")

    write(
      root,
      "_management/ci.json",
      Jason.encode!(%{"stages" => [%{"name" => "tests", "command" => tests_command}]})
    )

    root
  end

  # FAB-404.4: the mechanical pass runs BEFORE any session, and the model only comes in for
  # what no command can decide.
  def verifier_dispatch(task) do
    Repo.one!(
      from(d in Dispatch,
        join: c in Cycle,
        on: c.id == d.cycle_id,
        where: c.task_id == ^task.id and c.role == "verifier"
      )
    )
  end

  def verifier_task!(criteria, attrs \\ %{}) do
    root = git_root!()
    write(root, "ok.js", "process.exit(0)")
    write(root, "bad.js", "process.exit(1)")

    write(
      root,
      "count.js",
      "require('fs').appendFileSync('count.txt', 'x\\n'); process.exit(0)"
    )

    write(
      root,
      "suite.js",
      "require('fs').appendFileSync('suite.txt', 'x\\n'); process.exit(0)"
    )

    project =
      case attrs[:domain] do
        nil -> project_at!(root)
        domain -> project_at!(root, domain)
      end

    task = task!(project, %{status: :in_testing, attempts: 0})

    for {text, command} <- criteria do
      if command,
        do: criterion_with_command!(task, text, command),
        else: criterion_without_command!(task, text)
    end

    {task, root}
  end

  def script!(blocks_then_end) do
    {:ok, needle} = Fake.start(script: blocks_then_end)
    Application.put_env(:factory, :test_needle, needle)
    needle
  end

  # FAB-404.4 — a session that closed without a verdict is not a verdict.
  def silent_verifier_script, do: reviewer_script([conformance_report("looked at it")], "done")

  # FAB-404.6 — a reviewer that closes with no verdict reviewed nothing.
  def reviewer_script(first_blocks, final_text) do
    [
      Fake.response(blocks: first_blocks, stop_reason: :tool_use),
      Fake.response(blocks: [%{type: :text, text: final_text}])
    ]
  end

  def conformance_report(text \\ "[conformance] conforming") do
    %{type: :tool_use, id: "1", name: "report_result", arguments: %{"summary" => text}}
  end

  def cycles_of(task),
    do: Repo.all(from(c in Cycle, where: c.task_id == ^task.id, order_by: c.id))

  def plan_response(count) do
    tasks =
      for id <- 1..count do
        %{
          "id" => id,
          "title" => "slice #{id}",
          "goal" => "slice #{id} exists",
          "areas" => ["lib/slice_#{id}.ex"],
          "criteria" => [%{"text" => "slice #{id} works", "command" => "mix test"}],
          "dependencies" => if(id == 1, do: [], else: [id - 1])
        }
      end

    Fake.response(blocks: [text("```json\n" <> Jason.encode!(%{"tasks" => tasks}) <> "\n```")])
  end

  # Takes a slot on the GLOBAL gate from another process, until the test ends.
  def hold_gate!(project_id, mode) do
    test = self()

    pid =
      spawn_link(fn ->
        send(test, {:held, ProjectGate.enter(project_id, mode)})

        receive do
          :release -> :ok
        end
      end)

    assert_receive {:held, :ok}
    on_exit(fn -> if Process.alive?(pid), do: send(pid, :release) end)
    pid
  end

  def main_head(root), do: head(root, "HEAD")

  def head(root, ref) do
    {:ok, %{code: 0, stdout: out}} = git(root, ["rev-parse", ref])
    String.trim(out)
  end

  def commit_subjects(root, ref) do
    {:ok, %{code: 0, stdout: out}} = git(root, ["log", "--pretty=%s", ref])
    String.split(out, ~r/\r?\n/, trim: true)
  end

  # What the builder leaves behind: a committed file in the task own worktree.
  def built!(project, task, opts, path, content) do
    {:ok, %{root: tree}} = Workspace.for_task(%{task | project: project}, :builder, opts)
    write(tree, path, content)
    {:ok, _} = git(tree, ["add", "-A"])
    {:ok, %{code: 0}} = git(tree, ["commit", "-m", "#{task.code}: #{task.title}"])
    tree
  end

  def wt_task!(project, attrs, area, command) do
    task = task!(project, attrs)
    area!(task, area)
    if command, do: criterion_with_command!(task, "proof", command)
    task
  end

  def quiet_verifier do
    {:ok, needle} = Fake.start(script: [Fake.response()])
    Application.put_env(:factory, :test_needle, needle)
  end

  # --- R-W2: the main receives the task at the verifier's gate; a refusal takes it back out ----

  def refusing_reviewer do
    [
      Fake.response(
        blocks: [
          %{
            type: :tool_use,
            id: "1",
            name: "report_result",
            arguments: %{
              "summary" =>
                "[conformance] nonconforming — built search, the task asked for sorting"
            }
          }
        ],
        stop_reason: :tool_use
      ),
      Fake.response()
    ]
  end

  def refuse!(task, opts) do
    {:ok, needle} = Fake.start(script: refusing_reviewer())
    Application.put_env(:factory, :test_needle, needle)
    assert :ok = Worker.execute(task.id, :reviewer, opts)
  end

  def tracked?(root, ref, path) do
    match?({:ok, %{code: 0}}, git(root, ["cat-file", "-e", ref <> ":" <> path]))
  end

  # The planted lock stands for a git that crashed: it never goes away, so the transient-lock
  # retries of the worktree (200 + 400 + 800 ms per call) would only slow these tests down.
  def plant_lock!(tree) do
    Application.put_env(:factory, :worktree_lock_retries_ms, [])
    on_exit(fn -> Application.delete_env(:factory, :worktree_lock_retries_ms) end)
    {:ok, %{stdout: dir}} = git(tree, ["rev-parse", "--git-dir"])
    lock = tree |> then(&Path.expand(String.trim(dir), &1)) |> Path.join("index.lock")
    File.write!(lock, "")
    lock
  end

  # R-Z26: how many integration walls in a row the verifier of `task` carries.
  def integration_walls(task),
    do: :persistent_term.get({Worker, :integration_walls, task.id, :verifier}, 0)

  # The criterion `node tools/move.js`: counts its runs in the returned file; on the runs listed
  # in `moves` it commits `file` on the main (its last line changed), as another task landing
  # between the session and the fast-forward would; on the runs in `fails` it exits 1.
  def mover!(root, base, file, moves, fails \\ []) do
    counter = Path.join(base, "mover-#{System.unique_integer([:positive])}.count")

    write(
      root,
      "tools/move.js",
      """
      const fs = require('fs');
      const path = require('path');
      const { execFileSync } = require('child_process');
      const root = #{Jason.encode!(root)};
      const counter = #{Jason.encode!(counter)};
      const n = fs.existsSync(counter) ? Number(fs.readFileSync(counter, 'utf8')) : 0;
      fs.writeFileSync(counter, String(n + 1));
      if (#{Jason.encode!(moves)}.includes(n)) {
        const file = path.join(root, #{Jason.encode!(file)});
        const lines = fs.existsSync(file) ? fs.readFileSync(file, 'utf8').split('\\n') : [''];
        lines[lines.length - 1] = 'main ' + n;
        fs.writeFileSync(file, lines.join('\\n'));
        execFileSync('git', ['-C', root, 'add', #{Jason.encode!(file)}]);
        execFileSync('git', ['-C', root, 'commit', '-q', '-m', 'T-599: landed meanwhile']);
      }
      if (#{Jason.encode!(fails)}.includes(n)) process.exit(1);
      """
    )

    {:ok, _} = git(root, ["add", "-A"])
    {:ok, %{code: 0}} = git(root, ["commit", "-m", "the mover"])
    counter
  end

  def runs(counter), do: counter |> File.read!() |> String.to_integer()

  def main_moves!(root) do
    write(root, "lib/other-#{System.unique_integer([:positive])}.txt", "o")
    {:ok, _} = git(root, ["add", "-A"])
    {:ok, %{code: 0}} = git(root, ["commit", "-m", "the main moves"])
  end

  def report(summary) do
    %{
      type: :tool_use,
      id: "1",
      name: "report_result",
      arguments: %{"summary" => summary}
    }
  end

  def text(content), do: %{type: :text, text: content}

  # Counts a task's `usages` rows via dispatch -> cycle.
  def count_usages(task_id) do
    Usage
    |> join(:inner, [u], d in Dispatch, on: d.id == u.dispatch_id)
    |> join(:inner, [u, d], c in Cycle, on: c.id == d.cycle_id)
    |> where([u, d, c], c.task_id == ^task_id)
    |> Repo.aggregate(:count)
  end
end
