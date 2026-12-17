defmodule Factory.Planner.AbsentProgramsTest do
  @moduledoc """
  A criterion program the allowlist accepts but this machine lacks (`cat`, `find`, `grep`, `ls`,
  `rg`, `test` on a PATH with only `Git\\cmd`) is refused when the plan is validated, and the
  request names it before (FAB-407.10).

  `async: false`: the test changes the application env (`:absent_programs`).
  """

  use Factory.DataCase, async: false

  alias Factory.Conception
  alias Factory.Conception.Roadmap
  alias Factory.Planner
  alias Factory.Projects.Project
  alias Factory.Provider.Fake
  alias Factory.Tasks.Task

  setup do
    previous = Application.get_env(:factory, :absent_programs)
    Application.put_env(:factory, :absent_programs, ["cat", "grep"])
    on_exit(fn -> Application.put_env(:factory, :absent_programs, previous) end)

    root = Path.join(System.tmp_dir!(), "absent-#{System.unique_integer([:positive])}")
    File.mkdir_p!(root)
    File.mkdir_p!(Path.join(root, "_management"))
    File.write!(Path.join(root, "_management/ci.json"), "{}")
    on_exit(fn -> File.rm_rf(root) end)

    project =
      %Project{}
      |> Project.changeset(%{name: "absent-#{System.unique_integer([:positive])}", path: root})
      |> Repo.insert!()

    %{project: project}
  end

  defp task_json(id, opts \\ []) do
    %{
      "id" => id,
      "title" => "task #{id}",
      "goal" => "part #{id} exists",
      "context" => "what is not obvious",
      "areas" => ["lib/part_#{id}.ex", "test/part_#{id}_test.exs", "docs/#{id}.md"],
      "criteria" => [
        %{
          "text" => "works",
          "command" => Keyword.get(opts, :command, "mix test test/part_#{id}_test.exs")
        }
      ],
      "dependencies" => Keyword.get(opts, :deps, []),
      "reads" => Keyword.get(opts, :reads, [])
    }
  end

  # 1 foundation, 7 slices that read its file, 1 integration that reads theirs.
  defp wide(command \\ nil) do
    slices =
      for id <- 2..8 do
        opts = [deps: [1], reads: ["lib/part_1.ex"]]
        task_json(id, if(id == 5 and command, do: [command: command] ++ opts, else: opts))
      end

    integration =
      task_json(9, deps: Enum.to_list(2..8), reads: for(id <- 2..8, do: "lib/part_#{id}.ex"))

    %{"tasks" => [task_json(1)] ++ slices ++ [integration]}
  end

  defp answers(plans) do
    {:ok, needle} =
      Fake.start(
        script:
          Enum.map(plans, fn plan ->
            Fake.response(blocks: [%{type: :text, text: "```json\n#{Jason.encode!(plan)}\n```"}])
          end)
      )

    needle
  end

  defp first_request(needle), do: hd(hd(Fake.seen(needle)).messages).content
  defp retry_message(needle), do: List.last(List.last(Fake.seen(needle)).messages).content

  defp last_paragraph(text),
    do: text |> String.trim_trailing() |> String.split("\n\n") |> List.last()

  defp accepted_list(message) do
    [_, after_list] = String.split(message, "The accepted programs are ", parts: 2)
    after_list |> String.split(". `npx`") |> hd()
  end

  test "c: the request names the absent programs; a criterion with one is refused, then fixed",
       %{project: project} do
    needle = answers([wide("grep -c x docs/5.md"), wide()])

    assert {:ok, _} = Planner.plan("build it", project, needle: needle)

    notice = last_paragraph(first_request(needle))
    assert notice =~ "`cat`" and notice =~ "`grep`"
    assert notice =~ "refused"
    assert notice =~ "node --test test/x.test.mjs"

    message = retry_message(needle)
    assert message =~ "`grep -c x docs/5.md` refused (not_on_this_machine)"
    assert message =~ "not installed on the machine that runs the criteria"
    list = accepted_list(message)
    assert list =~ "`mix`"
    refute list =~ "`cat`" or list =~ "`grep`"
  end

  test "e: the replanning request carries the notice; a substitute running cat is refused",
       %{project: project} do
    original =
      %Task{}
      |> Task.changeset(%{
        project_id: project.id,
        code: "T-020",
        title: "too big",
        status: :blocked,
        attempts: 3
      })
      |> Repo.insert!()

    bad = %{"tasks" => [task_json(1, command: "cat x"), task_json(2, deps: [1])]}
    good = %{"tasks" => [task_json(1), task_json(2, deps: [1])]}
    needle = answers([bad, good])

    assert {:ok, %{tasks: [_, _]}} = Planner.replan(original, "stuck", needle: needle)
    assert last_paragraph(first_request(needle)) =~ "`cat`"
    assert retry_message(needle) =~ "`cat x` refused (not_on_this_machine)"
  end

  test "f: a milestone running an absent program is refused, and the fix does not list it" do
    phase = %{
      "id" => "P1",
      "title" => "phase P1",
      "objective" => "what is true after P1",
      "deliverables" => ["thing"],
      "milestone" => %{"criterion" => "no TODO left", "command" => "grep -c TODO README.md"},
      "planned_tasks" => Enum.map(1..8, &"task #{&1}"),
      "depends_on" => []
    }

    reason = {:milestone_not_executable, "P1", :not_on_this_machine}
    assert {:error, ^reason} = Roadmap.validate(%{"phases" => [phase], "surface" => "none"})

    fix = Conception.refusal_fix(reason)
    [_, list] = Regex.run(~r/allowlist \(([^)]*)\)/, fix)
    programs = String.split(list, ", ")
    assert "mix" in programs
    refute "grep" in programs or "cat" in programs
    assert Conception.refusal_summary(reason) =~ "not installed"
  end

  test "g: an absent program and a reads cycle come back together", %{project: project} do
    %{"tasks" => [first, second, third | rest]} = wide("grep -c x docs/5.md")
    [integration | slices] = Enum.reverse(rest)
    reader = %{third | "reads" => ["lib/app.ex"], "dependencies" => []}
    integration = %{integration | "areas" => integration["areas"] ++ ["lib/app.ex"]}
    plan = %{"tasks" => [first, second, reader] ++ Enum.reverse(slices) ++ [integration]}
    needle = answers([plan, plan])

    assert {:error, {:several, [{:criteria_refused, [refusal]}, {:reads_cycle, _}]}} =
             Planner.plan("build it", project, needle: needle)

    assert refusal.reason == :not_on_this_machine
  end
end
