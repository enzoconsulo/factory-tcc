defmodule Factory.Foundation.P5ManagementShapeTest do
  @moduledoc """
  P5 of the foundation proof — a file of `_management/` with a wrong shape. Three wrong forms of
  `_management/ci.json` (`stages` as an object, a stage with a key missing, broken JSON) go
  through the three roads a file of `_management/` takes:

    * written by the scripted builder with its `write` tool: refused IN the session with the
      schema's message, the file unchanged, and the builder fixes it in the same session;
    * put past the tools (the agent's `run`, here a double that writes the file): the builder's
      commit is refused (`commit_refused`), one line with the schema's message, no verifier;
    * already on the main branch, in a task that does not touch it: a whole cycle, builder then
      verifier, run as the queue's jobs, ends with no exception and no `discarded` job, the file
      read as absent and logged.

  One test, once for the whole factory (the schema does not depend on an ecosystem).
  """

  use Factory.QueueWorkerCase, async: false

  import ExUnit.CaptureLog, only: [with_log: 1]
  import Factory.FoundationCase

  alias Factory.Provider.Fake
  alias Factory.Queue.Worker
  alias Factory.Tasks.Task, as: TaskSchema

  @moduletag :foundation
  @moduletag :capture_log
  @moduletag timeout: 240_000

  @ci "_management/ci.json"
  @valid ~s({"stages": [{"name": "tests", "command": "git status"}]}\n)

  # `{form, content, what the schema's message says}`.
  @forms [
    {"stages as an object", ~s({"stages": {"tests": "npm test"}}\n), "stages must be a list"},
    {"a stage with no command", ~s({"stages": [{"name": "tests"}]}\n),
     "stages[0].command is missing"},
    {"broken JSON", ~s({"stages": [{"name": "tests",\n), "the file is not valid JSON"}
  ]

  setup do
    test_provider!()
  end

  defp put_past_the_tools(content) do
    fn tree, _program, _args, _opts ->
      write!(tree, @ci, content)
      {:ok, %{code: 0, stdout: "", stderr: "", duration_ms: 1, reason: :normal}}
    end
  end

  # What the model read back in its second turn: the results of the tools of its first.
  defp seen_text(needle),
    do: needle |> Fake.seen() |> inspect(limit: :infinity, printable_limit: :infinity)

  defp drain!(queue) do
    result = Oban.drain_queue(queue: queue)

    assert result.discard == 0 and result.failure == 0,
           "the #{queue} job did not end cleanly: #{inspect(result)}"

    assert result.success == 1, "no #{queue} job ran: #{inspect(result)}"
  end

  defp discarded do
    Repo.aggregate(from(j in Oban.Job, where: j.state == "discarded"), :count)
  end

  @tag foundation: {:p5, :any}
  @tag ecosystem: :any
  test "#{cell(:any, :p5)} a wrong _management/ci.json is refused by the write tool and by the " <>
         "commit, and one already on the main does not break a cycle" do
    base = base!("p5")

    # (a) The write tool, in the session: every wrong form refused, the file intact; the valid
    # one, written in the same session, is what the task commits.
    root = repo!(Path.join(base, "repo"), %{"README.md" => "a project\n"})
    project = project_at!(root)
    task = wt_task!(project, %{status: :ready, code: "T-001"}, @ci, "git status")

    wrong =
      @forms
      |> Enum.with_index(1)
      |> Enum.map(fn {{_form, content, _says}, i} -> write_block("#{i}", @ci, content) end)

    needle =
      script!([
        Fake.response(blocks: wrong, stop_reason: :tool_use),
        Fake.response(
          blocks: [write_block("9", @ci, @valid), report("fixed the ci.json")],
          stop_reason: :tool_use
        ),
        Fake.response()
      ])

    assert :ok = Worker.execute(task.id, :builder, wt_opts(base))
    seen = seen_text(needle)

    for {form, _content, says} <- @forms do
      assert seen =~ "#{@ci} was not written, the result is invalid: #{says}",
             "the write tool did not refuse #{form} with the schema's message"
    end

    assert Repo.get!(TaskSchema, task.id).status == :in_testing
    assert git!(root, ["show", "task/T-001:" <> @ci]) == String.trim(@valid)

    # (b) Past the tools: the commit is the reserve refusal, one line, and no verifier.
    for {{form, content, says}, i} <- Enum.with_index(@forms, 2) do
      code = "T-00#{i}"
      task = wt_task!(project, %{status: :ready, code: code}, @ci, "git status")

      script!(
        builder_script([
          run_block("1", ["node", "-e", "/* writes #{@ci} */"]),
          report("wrote the ci.json with a script")
        ])
      )

      opts = wt_opts(base, run_runner: put_past_the_tools(content))
      assert :ok = Worker.execute(task.id, :builder, opts)

      assert [cycle] = cycles_of(task)
      assert cycle.outcome == "commit_refused", "#{form} put past the tools was committed"
      # ONE line, the one the rework reads.
      assert [line] =
               cycle.report |> String.split("\n") |> Enum.filter(&(&1 =~ "commit refused"))

      assert String.starts_with?(line, "commit refused: #{@ci} invalid: #{says}")
      assert Repo.get!(TaskSchema, task.id).status == :in_progress
      refute_enqueued(worker: Worker, args: %{task_id: task.id, role: "verifier"})
      assert_enqueued(worker: Worker, args: %{task_id: task.id, role: "builder"})
      refute tracked?(root, "task/#{code}", @ci)
    end

    # (c) Already on the main: a cycle builder -> verifier, as the queue's own jobs.
    put_env!(:isolation, :worktree)
    put_env!(:worktree_root, Path.join(base, "jobs-wt"))
    put_env!(:worktree_min_free_mb, 0)

    for {{form, content, _says}, i} <- Enum.with_index(@forms) do
      root = repo!(Path.join(base, "main-#{i}"), %{"README.md" => "a project\n", @ci => content})
      project = project_at!(root)
      task = wt_task!(project, %{status: :ready, code: "T-001"}, "notes.txt", "git status")

      # The jobs (a) and (b) left (a's verifier, the rework of each refused commit) are not this
      # cycle's: each drain below runs only the job of this task.
      Repo.delete_all(Oban.Job)

      script!(
        builder_script([write_block("1", "notes.txt", "notes\n"), report("wrote the notes")]) ++
          [Fake.response()]
      )

      {:ok, _job} = Oban.insert(Worker.new_job(task.id, :builder))

      {_ok, log} =
        with_log(fn ->
          drain!(:builder)
          assert Repo.get!(TaskSchema, task.id).status == :in_testing, "#{form}: builder"
          drain!(:verifier)
        end)

      assert Repo.get!(TaskSchema, task.id).status == :in_review,
             "#{form} on the main stopped the cycle at the verifier"

      assert log =~ "#{@ci} of", "#{form}: no reader read the file"
      assert log =~ "is invalid and read as absent"
      assert discarded() == 0
    end

    record!(:p5, :any, :double)
  end
end
