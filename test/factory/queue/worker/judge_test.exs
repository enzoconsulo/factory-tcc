defmodule Factory.Queue.Worker.JudgeTest do
  @moduledoc """
  The judgement by role (`Factory.Queue.Worker.Judge`): the reviewer's conformance and findings,
  the verifier's verdicts on both tracks, the plan's defects and the owner of a failing suite.
  """

  # async: false: the sandboxed connection is shared with the processes the dispatch starts
  # (and, in `Factory.Queue.WorkerTest`, with a REAL Oban), which is global to the Repo.
  use Factory.QueueWorkerCase, async: false

  alias Factory.Autopilot.Server, as: AutopilotServer
  alias Factory.Gates.Reviewer
  alias Factory.Projects.Project
  alias Factory.Provider.Fake
  alias Factory.Queue.Worker
  alias Factory.Quota
  alias Factory.Tasks.Cycle
  alias Factory.Tasks.Dependency
  alias Factory.Tasks.Task, as: TaskSchema
  alias Factory.Tools.ReportResult

  defp report_levels(summary, levels) do
    %{
      type: :tool_use,
      id: "1",
      name: "report_result",
      arguments: %{"summary" => summary, "levels" => levels}
    }
  end

  defp level(criterion, level, passed, evidence \\ "ok") do
    %{"criterion" => criterion, "level" => level, "passed" => passed, "evidence" => evidence}
  end

  # Runs the real reviewer and returns `{target status, cycle outcome}`. Tool requests go in the
  # first turn; the text blocks are the FINAL message (what the agent concluded).
  defp review!(project, blocks) do
    {tools, texts} = Enum.split_with(blocks, &(&1.type == :tool_use))
    final = Fake.response(blocks: if(texts == [], do: [text("done")], else: texts))

    script =
      if tools == [],
        do: [final],
        else: [Fake.response(blocks: tools, stop_reason: :tool_use), final]

    {:ok, needle} = Fake.start(script: script)

    Application.put_env(:factory, :test_needle, needle)
    task = task!(project, %{status: :in_review})

    assert :ok = Worker.execute(task.id, :reviewer)

    [cycle] = Repo.all(from(c in Cycle, where: c.task_id == ^task.id))
    {Repo.get!(TaskSchema, task.id).status, cycle.outcome}
  end

  describe "execute/2 — the glue between the queue and the real agent" do
    # Swaps the configured provider for the local double and points `test_controller` at this
    # process. Restores everything afterwards so global env does not leak.
    setup do
      provider_before = Application.get_env(:factory, :provider)
      Application.put_env(:factory, :provider, TestProvider)
      Application.put_env(:factory, :test_controller, self())

      on_exit(fn ->
        # The quota-wall modes mark the GLOBAL `Factory.Quota` as hit and pause the Oban
        # queues; rearm so the wall does not leak into later test files. No-op when not hit.
        if Process.whereis(Factory.Quota), do: :ok = Quota.rearm(Factory.Quota)

        case provider_before do
          nil -> Application.delete_env(:factory, :provider)
          module -> Application.put_env(:factory, :provider, module)
        end

        Application.delete_env(:factory, :test_controller)
        Application.delete_env(:factory, :test_mode)
        Application.delete_env(:factory, :test_needle)
        Application.delete_env(:factory, :hang_after_needle)
        Application.delete_env(:factory, :test_reopens_at)
      end)

      :ok
    end

    test "the reviewer really fails when the agent declares nonconformance",
         %{project: project} do
      {:ok, needle} =
        Fake.start(
          script: [
            Fake.response(
              blocks: [
                %{
                  type: :tool_use,
                  id: "1",
                  name: "report_result",
                  arguments: %{
                    "summary" =>
                      "[conformance] nonconforming — implemented search, the task asked for sorting"
                  }
                }
              ],
              stop_reason: :tool_use
            ),
            Fake.response()
          ]
        )

      Application.put_env(:factory, :test_needle, needle)
      task = task!(project, %{status: :in_review})

      assert :ok = Worker.execute(task.id, :reviewer)

      assert Repo.get!(TaskSchema, task.id).status == :in_progress
    end

    test "the reviewer approves when the agent declares conforming and there are no findings",
         %{project: project} do
      {:ok, needle} =
        Fake.start(
          script: [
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
        )

      Application.put_env(:factory, :test_needle, needle)
      task = task!(project, %{status: :in_review})

      assert :ok = Worker.execute(task.id, :reviewer)

      assert Repo.get!(TaskSchema, task.id).status == :done
    end

    @finding "[critical] lib/factory/account.ex:42 — division without a zero guard"

    test "the reviewer fails on a finding written ONLY in the report_result summary",
         %{project: project} do
      only_in_summary = review!(project, [report("[conformance] conforming\n" <> @finding)])

      assert only_in_summary == {:in_progress, "defects"}

      # Same destination and recorded reason as the same finding written in the text...
      assert only_in_summary ==
               review!(project, [text(@finding), report("[conformance] conforming")])

      # ...and the same field-by-field reading through the reports path.
      assert [%{severity: :critical, file: "lib/factory/account.ex", line: 42}] =
               Reviewer.parse_findings(ReportResult.format_reports([%{summary: @finding}]))

      assert Reviewer.parse_findings(ReportResult.format_reports([%{summary: @finding}])) ==
               Reviewer.parse_findings(@finding)
    end

    test "a LOW finding does not fail the task: it goes to done", %{project: project} do
      low = "[low] uv.lock — lockfile left untracked"

      assert review!(project, [report("[conformance] conforming
" <> low)]) ==
               {:done, "approved"}
    end

    test "a MEDIUM finding fails the task", %{project: project} do
      medium = "[medium] lib/a.ex:3 — missing guard"

      assert review!(project, [report("[conformance] conforming
" <> medium)]) ==
               {:in_progress, "defects"}
    end

    test "a finding written only in the message TEXT still fails the task",
         %{project: project} do
      assert review!(project, [text(@finding), report("[conformance] conforming")]) ==
               {:in_progress, "defects"}

      # Counter-proof: with no finding anywhere, the same script approves.
      assert review!(project, [
               text("reviewed the diff, nothing to point out"),
               report("[conformance] conforming")
             ]) == {:done, "approved"}
    end

    test "a finding repeated in the text AND the summary does not change the verdict",
         %{project: project} do
      in_both =
        review!(project, [text(@finding), report("[conformance] conforming\n" <> @finding)])

      assert in_both == {:in_progress, "defects"}

      assert in_both ==
               review!(project, [text(@finding), report("[conformance] conforming")])

      assert in_both == review!(project, [report("[conformance] conforming\n" <> @finding)])
    end

    # FAB-404.2 + Q08(g) lote 4: a command criterion that cannot run proves nothing and no rework
    # fixes it; the exit is the single `exhausted/3` - a task already replanned is blocked.
    for {track, domain} <- [software: "software", generic: "presentation"] do
      @unrunnable_domain domain

      test "VERIFIER (#{track}): a criterion command that cannot run BLOCKS a task already replanned, with a motive" do
        project = generic_project!(@unrunnable_domain)
        origin = task!(project, %{status: :cancelled})

        task =
          task!(project, %{status: :in_testing, attempts: 0, replanned_from_id: origin.id})

        criterion_with_command!(task, "it downloads", "curl http://example.invalid")

        {:ok, needle} = Fake.start(script: [Fake.response()])
        Application.put_env(:factory, :test_needle, needle)

        assert :ok = Worker.execute(task.id, :verifier)

        assert Repo.get!(TaskSchema, task.id).status == :blocked
        refute_enqueued(worker: Worker, args: %{task_id: task.id, role: "builder"})

        # No second replan: the gate's own cycle carries the motive, then the ladder blocks.
        assert [cycle, ladder] =
                 Repo.all(from(c in Cycle, where: c.task_id == ^task.id, order_by: c.id))

        assert cycle.role == "verifier"
        assert cycle.outcome == "criterion_unrunnable"
        assert ladder.role == "ladder"
        assert ladder.report =~ "already the result of a replan"
        assert ladder.report =~ "criterion command could not run: curl http://example.invalid"

        assert cycle.report =~
                 "criterion command could not run: curl http://example.invalid (binary_not_allowed)"
      end
    end

    test "a failed VERIFIER with attempts: 3 -> blocked, no new builder enqueued" do
      project = generic_project!()
      task = task!(project, %{status: :in_testing, attempts: 3})
      criterion_without_command!(task, "the button opens the modal")

      {:ok, needle} = Fake.start(script: silent_verifier_script())
      Application.put_env(:factory, :test_needle, needle)

      assert :ok = Worker.execute(task.id, :verifier)

      # Fails by omission (missing_label), but attempts are exhausted: it blocks instead of
      # going back to in_progress, and no builder is enqueued.
      assert Repo.get!(TaskSchema, task.id).status == :blocked
      # the gate's own cycle, plus the `ladder` cycle that records why the task blocked
      assert [cycle] =
               Repo.all(from(c in Cycle, where: c.task_id == ^task.id and c.role == "verifier"))

      assert cycle.outcome == "missing_label"
      refute_enqueued(worker: Worker, args: %{task_id: task.id, role: "builder"})
    end

    test "a failed VERIFIER with attempts: 2 -> stays in_progress, builder enqueued" do
      project = generic_project!()
      task = task!(project, %{status: :in_testing, attempts: 2})
      criterion_without_command!(task, "the button opens the modal")

      {:ok, needle} = Fake.start(script: silent_verifier_script())
      Application.put_env(:factory, :test_needle, needle)

      assert :ok = Worker.execute(task.id, :verifier)

      assert Repo.get!(TaskSchema, task.id).status == :in_progress
      assert [cycle] = Repo.all(from(c in Cycle, where: c.task_id == ^task.id))
      assert cycle.outcome == "missing_label"
      assert_enqueued(worker: Worker, args: %{task_id: task.id, role: "builder"})
    end

    test "VERIFIER: a report with a `blocker` and no failed label goes to the planner with the blocker's text" do
      {task, _root} = verifier_task!([{"it runs", "node ok.js"}, {"it reads well", nil}])

      needle =
        script!([
          Fake.response(
            blocks: [
              %{
                type: :tool_use,
                id: "1",
                name: "report_result",
                arguments: %{
                  "summary" => "cannot prove it",
                  "blocker" => "criterion 2 contradicts criterion 1"
                }
              }
            ],
            stop_reason: :tool_use
          ),
          Fake.response(),
          plan_response(2)
        ])

      assert :ok = Worker.execute(task.id, :verifier)

      assert Repo.get!(TaskSchema, task.id).status == :cancelled
      assert [_verifier_request, _closing_request, planner_request] = Fake.seen(needle)
      assert inspect(planner_request.messages) =~ "criterion 2 contradicts criterion 1"
      assert [gate | _] = cycles_of(task)
      assert gate.outcome == "criterion_unprovable"
    end

    test "VERIFIER (software): the agent labelling the command-less criterion passed: false rejects" do
      {task, _root} = verifier_task!([{"it runs", "node ok.js"}, {"it reads well", nil}])

      script!([
        Fake.response(
          blocks: [
            report_levels("read it", [level("it reads well", "inspected", false)])
          ],
          stop_reason: :tool_use
        ),
        Fake.response()
      ])

      assert :ok = Worker.execute(task.id, :verifier)

      assert Repo.get!(TaskSchema, task.id).status == :in_progress
      assert [cycle] = Repo.all(from(c in Cycle, where: c.task_id == ^task.id))
      assert cycle.outcome == "criterion_failed"
    end

    test "a REVIEWER failing on conformance with attempts: 3 -> blocked, no new builder enqueued",
         %{project: project} do
      {:ok, needle} =
        Fake.start(
          script: [
            Fake.response(
              blocks: [
                report("[conformance] nonconforming — built search, the task asked for sorting")
              ],
              stop_reason: :tool_use
            ),
            Fake.response()
          ]
        )

      Application.put_env(:factory, :test_needle, needle)
      task = task!(project, %{status: :in_review, attempts: 3})

      assert :ok = Worker.execute(task.id, :reviewer)

      assert Repo.get!(TaskSchema, task.id).status == :blocked
      refute_enqueued(worker: Worker, args: %{task_id: task.id, role: "builder"})
    end

    test "a finding drafted in an intermediate turn and absent from the final message and the reports approves",
         %{project: project} do
      script = [
        Fake.response(
          blocks: [
            %{type: :text, text: "[high] lib/a.ex:3 — a draft I retract"},
            conformance_report()
          ],
          stop_reason: :tool_use
        ),
        Fake.response(blocks: [%{type: :text, text: "On reflection there is nothing to report."}])
      ]

      {:ok, needle} = Fake.start(script: script)
      Application.put_env(:factory, :test_needle, needle)
      task = task!(project, %{status: :in_review, attempts: 1})

      assert :ok = Worker.execute(task.id, :reviewer)

      assert Repo.get!(TaskSchema, task.id).status == :done
    end

    # FAB-404.6 — under the CLI one response holds every turn's blocks; the conclusion is only
    # what comes after the last tool call.
    defp full_agent_session(blocks) do
      Application.put_env(:factory, :provider, FullAgentTestProvider)
      {:ok, needle} = Fake.start(script: [Fake.response(blocks: blocks)])
      Application.put_env(:factory, :test_needle, needle)
    end

    defp tool_call, do: %{type: :tool_use, id: "9", name: "read", arguments: %{}}

    test "full_agent: a finding drafted before the last tool call and retracted in the final answer approves",
         %{project: project} do
      full_agent_session([
        %{type: :text, text: "- [high] lib/a.ex:3 — a draft I retract"},
        tool_call(),
        %{type: :text, text: "[conformance] conforming
No findings."}
      ])

      task = task!(project, %{status: :in_review, attempts: 1})

      assert :ok = Worker.execute(task.id, :reviewer)

      reloaded = Repo.get!(TaskSchema, task.id)
      assert reloaded.status == :done
      assert reloaded.attempts == 1
    end

    test "a conforming line and then a nonconforming one with a medium dash rejects (FAB-404.6)",
         %{project: project} do
      script =
        reviewer_script(
          [
            conformance_report("[conformance] conforming
[conformance] nonconforming – returns 200, asked 201")
          ],
          "done"
        )

      {:ok, needle} = Fake.start(script: script)
      Application.put_env(:factory, :test_needle, needle)
      task = task!(project, %{status: :in_review, attempts: 1})

      assert :ok = Worker.execute(task.id, :reviewer)

      assert Repo.get!(TaskSchema, task.id).status == :in_progress
    end

    test "a negated conformance line with no finding rejects, and its reason reaches the cycle report (FAB-404.6)",
         %{project: project} do
      script =
        reviewer_script(
          [conformance_report("[conformance] not conforming — returns 200, asked 201")],
          "done"
        )

      {:ok, needle} = Fake.start(script: script)
      Application.put_env(:factory, :test_needle, needle)
      task = task!(project, %{status: :in_review, attempts: 1})

      assert :ok = Worker.execute(task.id, :reviewer)

      assert Repo.get!(TaskSchema, task.id).status == :in_progress
      cycles = Repo.all(from(c in Cycle, where: c.task_id == ^task.id))
      assert Enum.any?(cycles, &(&1.report =~ "returns 200, asked 201"))
    end

    test "a conforming line with a justification approves in the first session (FAB-404.6)",
         %{project: project} do
      script =
        reviewer_script(
          [conformance_report("[conformance] conforming — matches the three criteria")],
          "done"
        )

      {:ok, needle} = Fake.start(script: script)
      Application.put_env(:factory, :test_needle, needle)
      task = task!(project, %{status: :in_review, attempts: 1})

      assert :ok = Worker.execute(task.id, :reviewer)

      assert Repo.get!(TaskSchema, task.id).status == :done
    end

    test "full_agent: a finding in the FINAL answer rejects", %{project: project} do
      full_agent_session([
        tool_call(),
        %{type: :text, text: "- [high] lib/a.ex:3 — real
[conformance] conforming"}
      ])

      task = task!(project, %{status: :in_review, attempts: 1})

      assert :ok = Worker.execute(task.id, :reviewer)
      assert Repo.get!(TaskSchema, task.id).status == :in_progress
    end

    test "full_agent: the fenced report_result block in the final answer is read; on model_endpoint a mid-session one is not",
         %{project: project} do
      fenced = fn marker ->
        "```report_result
" <> Jason.encode!(%{"summary" => marker}) <> "
```"
      end

      full_agent_session([
        tool_call(),
        %{type: :text, text: "[conformance] conforming
" <> fenced.("FENCED-FINAL")}
      ])

      task = task!(project, %{status: :in_review, attempts: 1})
      assert :ok = Worker.execute(task.id, :reviewer)
      assert [cycle] = Repo.all(from(c in Cycle, where: c.task_id == ^task.id))
      assert cycle.report =~ "FENCED-FINAL"

      Application.put_env(:factory, :provider, TestProvider)

      {:ok, needle} =
        Fake.start(
          script:
            reviewer_script(
              [%{type: :text, text: fenced.("FENCED-MIDDLE")}, conformance_report()],
              "[conformance] conforming"
            )
        )

      Application.put_env(:factory, :test_needle, needle)
      other = task!(project, %{status: :in_review, attempts: 1})
      assert :ok = Worker.execute(other.id, :reviewer)
      assert [cycle2] = Repo.all(from(c in Cycle, where: c.task_id == ^other.id))
      refute cycle2.report =~ "FENCED-MIDDLE"
    end

    test "a finding written only in the final message rejects", %{project: project} do
      final = "[high] lib/a.ex:3 — a real defect, in the end"
      {:ok, needle} = Fake.start(script: reviewer_script([conformance_report()], final))
      Application.put_env(:factory, :test_needle, needle)
      task = task!(project, %{status: :in_review, attempts: 1})

      assert :ok = Worker.execute(task.id, :reviewer)

      assert Repo.get!(TaskSchema, task.id).status == :in_progress
      assert [cycle] = Repo.all(from(c in Cycle, where: c.task_id == ^task.id))
      assert cycle.outcome == "defects"
      assert cycle.report =~ final
    end

    test "a finding in a format the old parser dropped (line range, bold, quoted path) rejects",
         %{project: project} do
      final = "**[high]** `lib/a.ex`:12-18 — no guard"
      {:ok, needle} = Fake.start(script: reviewer_script([conformance_report()], final))
      Application.put_env(:factory, :test_needle, needle)
      task = task!(project, %{status: :in_review, attempts: 1})

      assert :ok = Worker.execute(task.id, :reviewer)

      assert Repo.get!(TaskSchema, task.id).status == :in_progress
    end

    test "VERIFIER in a generic project: a report without levels for a command-less criterion fails with missing_label" do
      project = generic_project!()
      task = task!(project, %{status: :in_testing})
      criterion_without_command!(task, "the button opens the modal")

      {:ok, needle} = Fake.start(script: silent_verifier_script())
      Application.put_env(:factory, :test_needle, needle)

      assert :ok = Worker.execute(task.id, :verifier)

      # Fails by omission: no level reported for a command-less criterion does NOT approve.
      assert Repo.get!(TaskSchema, task.id).status == :in_progress
      assert [cycle] = Repo.all(from(c in Cycle, where: c.task_id == ^task.id))
      assert cycle.outcome == "missing_label"
    end

    test "VERIFIER in a generic project: complete passing levels approve to in_review and record 'Proof levels:'" do
      project = generic_project!()
      task = task!(project, %{status: :in_testing})
      criterion_without_command!(task, "the button opens the modal")

      {:ok, needle} =
        Fake.start(
          script: [
            Fake.response(
              blocks: [
                report_levels("checked the screen", [
                  level("the button opens the modal", "inspected", true)
                ])
              ],
              stop_reason: :tool_use
            ),
            Fake.response()
          ]
        )

      Application.put_env(:factory, :test_needle, needle)

      assert :ok = Worker.execute(task.id, :verifier)

      assert Repo.get!(TaskSchema, task.id).status == :in_review
      assert [cycle] = Repo.all(from(c in Cycle, where: c.task_id == ^task.id))
      assert cycle.outcome == "approved"
      assert cycle.report =~ "Proof levels:"
    end

    test "VERIFIER in a generic project: empty collector and a `report_result` block in the FINAL text with correct levels approves" do
      # Under the claude CLI the collector never receives anything (there is no native tool):
      # the agent leaves the report in a fenced block of its final text. The negative pair (the
      # same turn WITHOUT the block fails with missing_label) is the test above.
      #
      # The family is `:full_agent`, like the CLI: the block is read from the final answer.
      project = generic_project!()
      task = task!(project, %{status: :in_testing})
      criterion_without_command!(task, "the button opens the modal")

      levels_json = Jason.encode!([level("the button opens the modal", "inspected", true)])

      block_text = """
      Checked the screen by hand.

      ```report_result
      {"summary": "checked the screen", "levels": #{levels_json}}
      ```
      """

      full_agent_session([tool_call(), text(block_text)])

      assert :ok = Worker.execute(task.id, :verifier)

      assert Repo.get!(TaskSchema, task.id).status == :in_review
      assert [cycle] = Repo.all(from(c in Cycle, where: c.task_id == ^task.id))
      assert cycle.outcome == "approved"
      assert cycle.report =~ "Proof levels:"
    end

    test "REVIEWER: empty collector and a `report_result` block in the FINAL text declaring nonconformance fails",
         %{project: project} do
      block_text = """
      Reviewed the diff.

      ```report_result
      {"summary": "[conformance] nonconforming — built search, the task asked for sorting"}
      ```
      """

      full_agent_session([tool_call(), text(block_text)])
      task = task!(project, %{status: :in_review})

      assert :ok = Worker.execute(task.id, :reviewer)

      # Fails on conformance even with no tool call in the loop: back to in_progress, not done.
      assert Repo.get!(TaskSchema, task.id).status == :in_progress
    end
  end

  describe "FAB-405.5 — the rework reads why it was rejected; a verdict that is not the delivery's fault spends no attempt" do
    setup do
      provider_before = Application.get_env(:factory, :provider)
      Application.put_env(:factory, :provider, TestProvider)
      Application.put_env(:factory, :test_controller, self())
      Application.put_env(:factory, :test_mode, :respond)

      on_exit(fn ->
        case provider_before do
          nil -> Application.delete_env(:factory, :provider)
          module -> Application.put_env(:factory, :provider, module)
        end

        Application.delete_env(:factory, :test_controller)
        Application.delete_env(:factory, :test_mode)
        Application.delete_env(:factory, :test_needle)
      end)

      :ok
    end

    test "a broken tool is the plan's defect: it takes the exhausted path, no attempt spent" do
      {task, _root} = verifier_task!([{"it runs", "node --no-such-flag-xyz"}])
      origin = task!(Repo.get!(Project, task.project_id), %{status: :cancelled})
      task |> Ecto.Changeset.change(replanned_from_id: origin.id) |> Repo.update!()

      assert :ok = Worker.execute(task.id, :verifier)

      blocked = Repo.get!(TaskSchema, task.id)
      assert blocked.status == :blocked
      assert blocked.attempts == 0
      assert [gate, ladder] = cycles_of(task)
      assert gate.outcome == "no_proof"
      assert ladder.report =~ "already the result of a replan"
      assert ladder.report =~ "node --no-such-flag-xyz"
      refute_enqueued(worker: Worker, args: %{task_id: task.id, role: "builder"})
    end

    test "the stop reason is decided by the verdict, not by words in its report" do
      {task, _root} = verifier_task!([{"it fails", "node bad.js"}])
      origin = task!(Repo.get!(Project, task.project_id), %{status: :cancelled})

      task
      |> Ecto.Changeset.change(attempts: 3, replanned_from_id: origin.id)
      |> Repo.update!()

      # a delivery failure whose own output mentions the old marker phrase
      write(
        Repo.get!(Project, task.project_id).path,
        "bad.js",
        "console.error('the criterion needs fixing'); process.exit(1)"
      )

      assert :ok = Worker.execute(task.id, :verifier)

      assert Repo.get!(TaskSchema, task.id).status == :blocked
      assert [_gate, ladder] = cycles_of(task)
      assert ladder.report =~ "exhausted the 3 cycles"
      refute ladder.report =~ "needs fixing"
    end

    test "a broken tool in a task with no origin goes to the planner" do
      {task, _root} = verifier_task!([{"it runs", "node --no-such-flag-xyz"}])
      {:ok, needle} = Fake.start(script: [plan_response(2)])
      Application.put_env(:factory, :test_needle, needle)

      assert :ok = Worker.execute(task.id, :verifier)

      cancelled = Repo.get!(TaskSchema, task.id)
      assert cancelled.status == :cancelled
      assert cancelled.attempts == 0
    end

    test "missing_rubric (generic track) is the plan's defect too: exhausted, no attempt spent" do
      project = generic_project!()
      origin = task!(project, %{status: :cancelled})

      task =
        task!(project, %{status: :in_testing, attempts: 0, replanned_from_id: origin.id})

      criterion_without_command!(task, "it looks right")

      {:ok, needle} =
        Fake.start(
          script: [
            Fake.response(
              blocks: [report_levels("looked", [level("it looks right", "judged", true)])],
              stop_reason: :tool_use
            ),
            Fake.response()
          ]
        )

      Application.put_env(:factory, :test_needle, needle)

      assert :ok = Worker.execute(task.id, :verifier)

      blocked = Repo.get!(TaskSchema, task.id)
      assert blocked.status == :blocked
      assert blocked.attempts == 0
      assert [gate, ladder] = cycles_of(task)
      assert gate.outcome == "missing_rubric"
      assert ladder.report =~ "rubric"
      refute_enqueued(worker: Worker, args: %{task_id: task.id, role: "builder"})
    end

    test "missing_label stays with the builder, but the report says it is the checker's omission" do
      project = generic_project!()
      task = task!(project, %{status: :in_testing})
      criterion_without_command!(task, "it looks right")
      {:ok, needle} = Fake.start(script: silent_verifier_script())
      Application.put_env(:factory, :test_needle, needle)

      assert :ok = Worker.execute(task.id, :verifier)

      assert Repo.get!(TaskSchema, task.id).status == :in_progress
      assert [cycle] = cycles_of(task)
      assert cycle.outcome == "missing_label"
      assert cycle.report =~ "not a defect of the delivery"
    end
  end

  describe "R-N1 — a project suite that proves nothing goes to the task that owns its command" do
    setup do
      provider_before = Application.get_env(:factory, :provider)
      Application.put_env(:factory, :provider, TestProvider)
      Application.put_env(:factory, :test_controller, self())
      Application.put_env(:factory, :test_mode, :respond)

      on_exit(fn ->
        case provider_before do
          nil -> Application.delete_env(:factory, :provider)
          module -> Application.put_env(:factory, :provider, module)
        end

        Application.delete_env(:factory, :test_controller)
        Application.delete_env(:factory, :test_mode)
        Application.delete_env(:factory, :test_needle)
      end)

      :ok
    end

    defp broken_suite_root! do
      root = git_root!()
      write(root, "ok.js", "process.exit(0)")
      write(root, "test/.keep", "")
      write_suite!(root, "node --test test/")
      root
    end

    defp write_suite!(root, command) do
      write(
        root,
        "_management/ci.json",
        Jason.encode!(%{"stages" => [%{"name" => "tests", "command" => command}]})
      )
    end

    defp judged!(project, areas) do
      task = task!(project, %{status: :in_testing, attempts: 0, title: "judged"})
      Enum.each(areas, &area!(task, &1))
      criterion_with_command!(task, "it runs", "node ok.js")
      task
    end

    defp suite_owner!(project, status) do
      owner = task!(project, %{status: status, title: "the suite's owner"})
      area!(owner, "_management/ci.json")
      owner
    end

    # A planner that WOULD split the task: if it is ever called, the judged task ends cancelled.
    defp planner_needle! do
      {:ok, needle} = Fake.start(script: [plan_response(2)])
      Application.put_env(:factory, :test_needle, needle)
      needle
    end

    defp set_status!(task, status),
      do: task |> Ecto.Changeset.change(status: status) |> Repo.update!()

    test "(b) the judged task owns the suite's file: back to its builder with the output, no planner" do
      root = broken_suite_root!()
      task = judged!(project_at!(root), ["_management/ci.json", "lib/a.ex"])
      needle = planner_needle!()

      assert :ok = Worker.execute(task.id, :verifier)

      reloaded = Repo.get!(TaskSchema, task.id)
      assert reloaded.status == :in_progress
      assert reloaded.attempts == 1
      assert [cycle] = cycles_of(task)
      assert cycle.outcome == "suite_broken"
      assert cycle.report =~ "[implicit]"
      assert cycle.report =~ "node --test test/"
      assert cycle.report =~ "Cannot find module"
      assert cycle.report =~ "did not run any test"
      assert Fake.seen(needle) == []
      assert_enqueued(worker: Worker, args: %{task_id: task.id, role: "builder"})
    end

    test "(c) another open task owns it: the judged one waits, with no cycle, no attempt and no planner" do
      root = broken_suite_root!()
      project = project_at!(root)
      owner = suite_owner!(project, :in_testing)
      task = judged!(project, ["lib/b.ex"])
      needle = planner_needle!()

      assert {:wall, seconds} = Worker.execute(task.id, :verifier)
      assert seconds > 0

      reloaded = Repo.get!(TaskSchema, task.id)
      assert reloaded.status == :in_testing
      assert reloaded.attempts == 0
      assert cycles_of(task) == []
      assert Repo.get!(TaskSchema, owner.id).status == :in_testing
      assert Fake.seen(needle) == []
      refute_enqueued(worker: Worker, args: %{task_id: task.id, role: "builder"})
    end

    test "(c) the wait pays no verifier session, even with a criterion only the agent can judge" do
      root = broken_suite_root!()
      project = project_at!(root)
      _owner = suite_owner!(project, :in_progress)
      task = judged!(project, ["lib/b.ex"])
      criterion_without_command!(task, "it reads well")
      {:ok, needle} = Fake.start(script: [Fake.response()])
      Application.put_env(:factory, :test_needle, needle)

      assert {:wall, _seconds} = Worker.execute(task.id, :verifier)
      assert Fake.seen(needle) == []
      assert cycles_of(task) == []
    end

    test "(d) the owner is already done: blocked with the command, the file and the output, no planner" do
      root = broken_suite_root!()
      project = project_at!(root)
      _owner = suite_owner!(project, :done)
      task = judged!(project, ["lib/b.ex"])
      needle = planner_needle!()

      assert :ok = Worker.execute(task.id, :verifier)

      blocked = Repo.get!(TaskSchema, task.id)
      assert blocked.status == :blocked
      assert blocked.attempts == 0
      assert blocked.replanned_from_id == nil
      assert [ladder] = cycles_of(task)
      assert ladder.role == "ladder"
      assert ladder.report =~ "node --test test/"
      assert ladder.report =~ "_management/ci.json"
      assert ladder.report =~ "no open task"
      assert ladder.report =~ "Cannot find module"
      assert Fake.seen(needle) == []
      refute_enqueued(worker: Worker, args: %{task_id: task.id, role: "builder"})
    end

    test "(a) a broken criterion of the task itself still replans, and the planner reads its output" do
      {task, _root} = verifier_task!([{"it runs", "node --no-such-flag-xyz"}])
      needle = planner_needle!()

      assert :ok = Worker.execute(task.id, :verifier)

      assert Repo.get!(TaskSchema, task.id).status == :cancelled
      assert [request] = Fake.seen(needle)
      assert inspect(request.messages) =~ "bad option"
    end

    test "(a) with the suite broken too, the planner is told which broken command is the project's suite" do
      {task, root} = verifier_task!([{"it runs", "node --no-such-flag-xyz"}])
      write(root, "test/.keep", "")
      write_suite!(root, "node --test test/")
      needle = planner_needle!()

      assert :ok = Worker.execute(task.id, :verifier)

      assert Repo.get!(TaskSchema, task.id).status == :cancelled
      assert [request] = Fake.seen(needle)
      message = inspect(request.messages)
      assert message =~ "`node --test test/` is the project's suite"
      assert message =~ "Cannot find module"
    end

    test "(c) settles: the owner fixes the command and finishes, the judged task is judged again and passes, no cycle spent" do
      root = broken_suite_root!()
      project = project_at!(root)
      owner = suite_owner!(project, :in_testing)
      task = judged!(project, ["lib/b.ex"])
      needle = planner_needle!()

      assert {:wall, _seconds} = Worker.execute(task.id, :verifier)

      write_suite!(root, "node ok.js")
      set_status!(owner, :done)

      assert :ok = Worker.execute(task.id, :verifier)

      reloaded = Repo.get!(TaskSchema, task.id)
      assert reloaded.status == :in_review
      assert reloaded.attempts == 0
      assert [cycle] = cycles_of(task)
      assert cycle.outcome == "approved"
      assert Fake.seen(needle) == []
    end

    test "(c) -> (d): the owner blocks with the command still broken, the judged task blocks with the motive, no planner" do
      root = broken_suite_root!()
      project = project_at!(root)
      owner = suite_owner!(project, :in_testing)
      task = judged!(project, ["lib/b.ex"])
      needle = planner_needle!()

      assert {:wall, _seconds} = Worker.execute(task.id, :verifier)

      set_status!(owner, :blocked)

      assert :ok = Worker.execute(task.id, :verifier)

      blocked = Repo.get!(TaskSchema, task.id)
      assert blocked.status == :blocked
      assert blocked.attempts == 0
      assert [ladder] = cycles_of(task)
      assert ladder.report =~ "no open task"
      assert ladder.report =~ "_management/ci.json"
      assert Fake.seen(needle) == []
    end

    test "an owner that waits on the judged task is not open: no wait that could never end" do
      root = broken_suite_root!()
      project = project_at!(root)
      task = judged!(project, ["lib/b.ex"])
      owner = suite_owner!(project, :backlog)
      Repo.insert!(%Dependency{task_id: owner.id, depends_on_id: task.id})
      needle = planner_needle!()

      assert :ok = Worker.execute(task.id, :verifier)

      assert Repo.get!(TaskSchema, task.id).status == :blocked
      assert Fake.seen(needle) == []
    end

    test "the autopilot does not count the wait as a round without progress while the owner is in flight" do
      root = broken_suite_root!()
      project = project_at!(root)
      owner = suite_owner!(project, :in_progress)
      task = judged!(project, ["lib/b.ex"])
      _needle = planner_needle!()

      directory =
        Path.join(System.tmp_dir!(), "rn1-autopilot-#{System.unique_integer([:positive])}")

      on_exit(fn -> File.rm_rf(directory) end)

      test_pid = self()
      {:ok, calls} = Agent.start_link(fn -> 0 end)

      build_fun = fn _id, _opts ->
        send(test_pid, :built)

        case Agent.get_and_update(calls, &{&1, &1 + 1}) do
          0 -> {:ok, [owner, task]}
          _ -> :no_work
        end
      end

      {:ok, pid} =
        AutopilotServer.start_link(
          project_id: project.id,
          dir: directory,
          name: nil,
          build_fun: build_fun,
          retry_ms: 60_000,
          reconcile_ms: 60_000
        )

      {:ok, _} = AutopilotServer.enable(pid, 50.0, 10)
      assert_receive :built
      assert :sys.get_state(pid).in_flight == MapSet.new([owner.id, task.id])

      for _ <- 1..2, do: assert({:wall, _} = Worker.execute(task.id, :verifier))

      state = :sys.get_state(pid)
      assert MapSet.member?(state.in_flight, task.id)
      assert state.replanning == []

      public = AutopilotServer.state(pid)
      assert public.enabled?
      refute public.stop_reason
      assert public.rounds_without_progress == 0
      assert public.rounds_done == 0
    end
  end
end
