defmodule Factory.Security.AuditTest do
  @moduledoc """
  The phase-milestone security audit (Plus FAB-707.9): finder + refuter with a fake provider,
  and a trigger that fires once per completed phase.

  `async: false`: one test changes the application config.
  """

  use Factory.DataCase, async: false
  use Oban.Testing, repo: Factory.Repo

  alias Factory.Autopilot.History
  alias Factory.Projects.Milestone
  alias Factory.Projects.Phase
  alias Factory.Projects.Project
  alias Factory.Provider.Fake
  alias Factory.Security.Audit
  alias Factory.Security.Audit.Worker
  alias Factory.Tasks.Task

  setup do
    root = Path.join(System.tmp_dir!(), "audit-#{System.unique_integer([:positive])}")
    File.mkdir_p!(root)
    on_exit(fn -> File.rm_rf(root) end)

    project =
      %Project{}
      |> Project.changeset(%{name: "audit-#{System.unique_integer([:positive])}", path: root})
      |> Repo.insert!()

    phase = phase!(project, "v1", ["T-001", "T-002"])
    %{project: project, phase: phase}
  end

  defp phase!(project, version, codes) do
    phase =
      %Phase{}
      |> Phase.changeset(%{project_id: project.id, version: version, title: "Core", position: 1})
      |> Repo.insert!()

    codes
    |> Enum.with_index(1)
    |> Enum.each(fn {code, position} ->
      %Milestone{}
      |> Milestone.changeset(%{
        phase_id: phase.id,
        title: "milestone #{code}",
        task_code: code,
        position: position
      })
      |> Repo.insert!()
    end)

    phase
  end

  defp task!(project, code, status) do
    %Task{}
    |> Task.changeset(%{project_id: project.id, code: code, title: "task #{code}"})
    |> Repo.insert!()
    |> Task.changeset(%{status: status})
    |> Repo.update!()
  end

  defp json(map), do: %{type: :text, text: "```json\n#{Jason.encode!(map)}\n```"}

  defp finding(id, file) do
    %{
      "id" => id,
      "class" => "path-traversal",
      "title" => "upload name reaches File.write",
      "file" => file,
      "line" => 12,
      "entry_point" => "POST /upload, field filename",
      "evidence" => "File.write(Path.join(dir, name)) with no expand/confine"
    }
  end

  describe "run/3 - finder and refuter" do
    test "the finder finds 2, the refuter knocks 1 down: the report lists 1", ctx do
      {:ok, needle} =
        Fake.start(
          script: [
            Fake.response(
              blocks: [
                json(%{"findings" => [finding("F1", "lib/a.ex"), finding("F2", "lib/b.ex")]})
              ]
            ),
            Fake.response(
              blocks: [
                json(%{
                  "verdicts" => [
                    %{"id" => "F1", "refuted" => true, "reason" => "name is sanitised in plug"},
                    %{"id" => "F2", "refuted" => false, "reason" => "path holds"}
                  ]
                })
              ]
            )
          ]
        )

      assert {:ok, result} = Audit.run(ctx.project, ctx.phase, needle: needle)
      assert [%{id: "F2", file: "lib/b.ex"}] = result.survivors
      assert [{%{id: "F1"}, "name is sanitised in plug"}] = result.refuted

      report = File.read!(Audit.report_path(ctx.project, ctx.phase))
      assert report =~ "Surviving findings: 1"
      assert report =~ "`lib/b.ex:12`"
      assert report =~ "POST /upload, field filename"
      assert report =~ "name is sanitised in plug"

      [finder, refuter] = Fake.seen(needle)
      assert hd(finder.prefix).text =~ "What proves a finding"
      assert hd(refuter.messages).content =~ "KNOCK EACH ONE DOWN"
    end

    test "the audit's own spend counts in the project's planning spend", ctx do
      {:ok, needle} = Fake.start(script: [Fake.response(blocks: [json(%{"findings" => []})])])
      before = History.planning_spent(ctx.project.id)

      assert {:ok, _result} = Audit.run(ctx.project, ctx.phase, needle: needle)

      assert History.planning_spent(ctx.project.id) > before
    end

    test "a finding without an entry point is dropped before the refuter", ctx do
      bad = finding("F1", "lib/a.ex") |> Map.put("entry_point", "")

      {:ok, needle} =
        Fake.start(script: [Fake.response(blocks: [json(%{"findings" => [bad]})])])

      assert {:ok, %{found: [], survivors: []}} =
               Audit.run(ctx.project, ctx.phase, needle: needle)

      assert length(Fake.seen(needle)) == 1
    end

    test "a phase that already has a report is not audited again", ctx do
      {:ok, needle} = Fake.start(script: [Fake.response(blocks: [json(%{"findings" => []})])])

      assert {:ok, _result} = Audit.run(ctx.project, ctx.phase, needle: needle)
      assert {:error, :already_audited} = Audit.run(ctx.project, ctx.phase, needle: needle)
      assert length(Fake.seen(needle)) == 1
    end

    # FAB-707.17: the finder's answer arrives after narration between tool turns, fenced or not,
    # sometimes with several fences. The old single greedy fence regex read none of these.
    for {label, blocks} <- [
          {"prose with braces, then an unfenced answer",
           [
             %{
               type: :text,
               text: ~s(Checking {the handler}. Final answer: {"findings": []} done.)
             }
           ]},
          {"narration block, then the fenced answer",
           [
             %{type: :text, text: "Let me open the code.
```elixir
%{a: 1}
```"},
             %{type: :text, text: "```json
{\"findings\": []}
```"}
           ]}
        ] do
      test "finder answer is read: #{label}", ctx do
        blocks = unquote(Macro.escape(blocks))
        {:ok, needle} = Fake.start(script: [Fake.response(blocks: blocks)])

        assert {:ok, %{found: []}} = Audit.run(ctx.project, ctx.phase, needle: needle)
      end
    end

    test "unreadable finder output is an error, not an empty report; the raw answer is kept",
         ctx do
      {:ok, needle} = Fake.start(script: [Fake.response(blocks: [%{type: :text, text: "ok"}])])

      assert {:error, {:unreadable, :finder, path}} =
               Audit.run(ctx.project, ctx.phase, needle: needle)

      refute File.exists?(Audit.report_path(ctx.project, ctx.phase))
      assert path == Audit.raw_path(ctx.project, ctx.phase, "finder")
      assert File.read!(path) == "ok"
    end

    # FAB-707.25: a session that ran out of turns leaves no text; the stop reason is the clue.
    test "an unreadable finder answer with no text keeps its stop reason and block count", ctx do
      {:ok, needle} =
        Fake.start(
          script: [
            Fake.response(
              blocks: [%{type: :tool_use, id: "t1", name: "read_file", input: %{}}],
              stop_reason: :max_turns
            )
          ]
        )

      assert {:error, {:unreadable, :finder, path}} =
               Audit.run(ctx.project, ctx.phase, needle: needle)

      raw = File.read!(path)
      assert raw =~ "stop_reason=max_turns"
      assert raw =~ "tool_use:1"
    end

    # FAB-707.25: the Oban retry runs the finder again; the first answer must survive it.
    test "a second unreadable finder answer does not overwrite the first", ctx do
      {:ok, needle} =
        Fake.start(
          script: [
            Fake.response(blocks: [%{type: :text, text: "primeira"}]),
            Fake.response(blocks: [%{type: :text, text: "segunda"}])
          ]
        )

      first = Audit.raw_path(ctx.project, ctx.phase, "finder")
      second = String.replace_suffix(first, ".txt", "-2.txt")

      assert {:error, {:unreadable, :finder, ^first}} =
               Audit.run(ctx.project, ctx.phase, needle: needle)

      assert {:error, {:unreadable, :finder, ^second}} =
               Audit.run(ctx.project, ctx.phase, needle: needle)

      assert File.read!(first) == "primeira"
      assert File.read!(second) == "segunda"
    end

    test "an unreadable refuter answer does not re-run the finder: every finding survives, with a note",
         ctx do
      {:ok, needle} =
        Fake.start(
          script: [
            Fake.response(
              blocks: [
                json(%{"findings" => [finding("F1", "lib/a.ex"), finding("F2", "lib/b.ex")]})
              ]
            ),
            Fake.response(blocks: [%{type: :text, text: "I could not decide, sorry."}])
          ]
        )

      assert {:ok, result} = Audit.run(ctx.project, ctx.phase, needle: needle)
      assert [%{id: "F1"}, %{id: "F2"}] = result.survivors
      assert result.refuted == []
      assert length(Fake.seen(needle)) == 2

      raw = Audit.raw_path(ctx.project, ctx.phase, "refuter")
      assert File.read!(raw) == "I could not decide, sorry."

      report = File.read!(Audit.report_path(ctx.project, ctx.phase))
      assert report =~ "Surviving findings: 2"
      assert report =~ "refuter answer was unreadable"
      assert report =~ Path.basename(raw)
    end
  end

  describe "maybe_enqueue/2 - the trigger" do
    test "the completion of the last task of the phase enqueues 1 audit; a repeat does not duplicate",
         ctx do
      task!(ctx.project, "T-001", :done)
      last = task!(ctx.project, "T-002", :done)

      assert {:ok, 1} = Audit.maybe_enqueue(last, enabled: true)
      assert {:ok, 0} = Audit.maybe_enqueue(last, enabled: true)

      assert [_one] = all_enqueued(worker: Worker)
      assert_enqueued(worker: Worker, args: %{project_id: ctx.project.id, phase_id: ctx.phase.id})
    end

    test "an incomplete phase does not fire", ctx do
      first = task!(ctx.project, "T-001", :done)
      task!(ctx.project, "T-002", :in_review)

      assert {:ok, 0} = Audit.maybe_enqueue(first, enabled: true)
      refute_enqueued(worker: Worker)
    end

    defp sub!(project, code, status, parent) do
      project
      |> task!(code, status)
      |> Task.changeset(%{replanned_from_id: parent.id})
      |> Repo.update!()
    end

    test "a replanned task: the phase closes when its substitutes are done", ctx do
      task!(ctx.project, "T-002", :done)
      original = task!(ctx.project, "T-001", :cancelled)
      sub!(ctx.project, "T-001a", :done, original)
      last = sub!(ctx.project, "T-001b", :done, original)

      assert Audit.phase_done?(ctx.phase)
      # the completion of a SUBSTITUTE finds the phase that cites the original's code
      assert [%{id: id}] = Audit.closed_phases(last)
      assert id == ctx.phase.id
      assert {:ok, 1} = Audit.maybe_enqueue(last, enabled: true)
    end

    test "two generations of substitutes still close the phase", ctx do
      task!(ctx.project, "T-002", :done)
      original = task!(ctx.project, "T-001", :cancelled)
      first = sub!(ctx.project, "T-001a", :cancelled, original)
      sub!(ctx.project, "T-001b", :done, original)
      last = sub!(ctx.project, "T-001aa", :done, first)

      assert Audit.phase_done?(ctx.phase)
      assert [_one] = Audit.closed_phases(last)
    end

    test "a pending substitute keeps the phase open", ctx do
      task!(ctx.project, "T-002", :done)
      original = task!(ctx.project, "T-001", :cancelled)
      done = sub!(ctx.project, "T-001a", :done, original)
      sub!(ctx.project, "T-001b", :backlog, original)

      refute Audit.phase_done?(ctx.phase)
      assert Audit.closed_phases(done) == []
      assert {:ok, 0} = Audit.maybe_enqueue(done, enabled: true)
    end

    test "a cancelled task with no substitutes keeps the phase open", ctx do
      task!(ctx.project, "T-002", :done)
      task!(ctx.project, "T-001", :cancelled)

      refute Audit.phase_done?(ctx.phase)
    end

    test "a phase citing a task the project does not have does not fire", ctx do
      only = task!(ctx.project, "T-001", :done)

      assert {:ok, 0} = Audit.maybe_enqueue(only, enabled: true)
      refute_enqueued(worker: Worker)
    end

    test "turned off, it does not fire (option and config)", ctx do
      task!(ctx.project, "T-001", :done)
      last = task!(ctx.project, "T-002", :done)

      assert :disabled = Audit.maybe_enqueue(last, enabled: false)
      refute_enqueued(worker: Worker)

      previous = Application.get_env(:factory, :security_audit)
      Application.put_env(:factory, :security_audit, enabled: false)
      on_exit(fn -> Application.put_env(:factory, :security_audit, previous) end)

      assert :disabled = Audit.maybe_enqueue(last)
      refute_enqueued(worker: Worker)
    end
  end
end
