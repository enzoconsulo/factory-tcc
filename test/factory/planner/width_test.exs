defmodule Factory.Planner.WidthTest do
  @moduledoc """
  The plan is born wide (FAB-407.13): a dependency names the file it reads, a narrow plan goes
  back to the planner once with its numbers, and a plan is never lost for being narrow.
  """

  use Factory.DataCase, async: true

  import Ecto.Query, only: [from: 2]

  alias Factory.Planner
  alias Factory.Projects.Project
  alias Factory.Provider.Fake
  alias Factory.Tasks.Task

  setup do
    root = Path.join(System.tmp_dir!(), "width-#{System.unique_integer([:positive])}")
    File.mkdir_p!(root)
    File.mkdir_p!(Path.join(root, "_management"))
    File.write!(Path.join(root, "_management/ci.json"), "{}")
    on_exit(fn -> File.rm_rf(root) end)

    project =
      %Project{}
      |> Project.changeset(%{name: "width-#{System.unique_integer([:positive])}", path: root})
      |> Repo.insert!()

    %{project: project}
  end

  defp task_json(id, opts \\ []) do
    %{
      "id" => id,
      "title" => "task #{id}",
      "goal" => "part #{id} exists",
      "context" => Keyword.get(opts, :context, "what is not obvious"),
      "areas" => Keyword.get(opts, :areas, ["lib/part_#{id}.ex", "test/part_#{id}_test.exs"]),
      "criteria" => [%{"text" => "works", "command" => "mix test test/part_#{id}_test.exs"}],
      "dependencies" => Keyword.get(opts, :deps, []),
      "reads" => Keyword.get(opts, :reads, [])
    }
  end

  # 9 tasks, each depending on the one before, over disjoint files and reading nothing.
  defp chain(count \\ 9) do
    %{"tasks" => for(id <- 1..count, do: task_json(id, deps: if(id > 1, do: [id - 1], else: [])))}
  end

  # 1 foundation, 7 slices that read its file, 1 integration that reads theirs.
  defp wide do
    slices =
      for id <- 2..8, do: task_json(id, deps: [1], reads: ["lib/part_1.ex"])

    integration =
      task_json(9, deps: Enum.to_list(2..8), reads: for(id <- 2..8, do: "lib/part_#{id}.ex"))

    %{"tasks" => [task_json(1)] ++ slices ++ [integration]}
  end

  defp answers(plans) do
    {:ok, needle} =
      Fake.start(
        script:
          Enum.map(plans, fn plan ->
            text = "```json\n#{Jason.encode!(plan)}\n```"
            Fake.response(blocks: [%{type: :text, text: text}])
          end)
      )

    needle
  end

  defp count_tasks(project) do
    Repo.aggregate(from(t in Task, where: t.project_id == ^project.id), :count)
  end

  defp edges(project) do
    Repo.all(
      from(d in Factory.Tasks.Dependency,
        join: t in Task,
        on: t.id == d.task_id,
        where: t.project_id == ^project.id,
        select: {d.task_id, d.depends_on_id}
      )
    )
  end

  describe "the revision of width" do
    test "a chain of 9 goes back once with the edges and the numbers; the wide answer is written",
         %{project: project} do
      needle = answers([chain(), wide()])

      assert {:ok, %{tasks: tasks, shape: shape, width_left: left}} =
               Planner.plan("build it", project, needle: needle)

      assert length(tasks) == 9
      assert %{depth: 3, width: 7, speedup: 3.0} = shape
      assert left == 0

      assert [_, second] = Fake.seen(needle)
      assert [_user, _assistant, %{role: :user, content: feedback}] = second.messages
      assert feedback =~ "9 tasks"
      assert feedback =~ "depth 9"
      assert feedback =~ "speedup 1.0"
      assert feedback =~ "task 2 depends on task 1"
      assert feedback =~ "task 9 depends on task 8"
      assert feedback =~ "chain"
    end

    test "the same chain returned again is written, not refused", %{project: project} do
      needle = answers([chain(), chain()])

      assert {:ok, %{tasks: tasks, shape: %{depth: 9}, width_left: left}} =
               Planner.plan("build it", project, needle: needle)

      assert length(tasks) == 9
      assert left > 0
      assert count_tasks(project) == 9
      assert length(Fake.seen(needle)) == 2
    end

    test "a plan the provider cannot revise is written as it came", %{project: project} do
      needle = answers([chain()])

      assert {:ok, %{tasks: tasks}} = Planner.plan("build it", project, needle: needle)
      assert length(tasks) == 9
    end

    test "a wide plan costs one call", %{project: project} do
      needle = answers([wide()])

      assert {:ok, %{shape: %{depth: 3}, width_left: 0}} =
               Planner.plan("build it", project, needle: needle)

      assert [_] = Fake.seen(needle)
    end

    test "replanning is never revised for width", %{project: project} do
      original =
        %Task{}
        |> Task.changeset(%{
          project_id: project.id,
          code: "T-030",
          title: "too big",
          status: :blocked,
          attempts: 3
        })
        |> Repo.insert!()

      needle = answers([chain(3)])

      assert {:ok, %{tasks: [_, _, _]}} = Planner.replan(original, "stuck", needle: needle)
      assert [_] = Fake.seen(needle)
    end
  end

  describe "reads" do
    test "a read of a file another task owns becomes a dependency", %{project: project} do
      slices = for id <- 2..8, do: task_json(id)
      reader = task_json(9, reads: ["lib/part_1.ex"])
      needle = answers([%{"tasks" => [task_json(1)] ++ slices ++ [reader]}])

      assert {:ok, %{tasks: tasks}} = Planner.plan("build it", project, needle: needle)

      [first | _] = tasks
      last = List.last(tasks)
      assert {last.id, first.id} in edges(project)
    end

    test "a read that would close a cycle is refused, naming it", %{project: project} do
      first = task_json(1, reads: for(id <- 2..8, do: "lib/part_#{id}.ex"))
      second = task_json(2, deps: [1])
      rest = for id <- 3..8, do: task_json(id)

      needle =
        answers([%{"tasks" => [first, second | rest]}, %{"tasks" => [first, second | rest]}])

      assert {:error, {:reads_cycle, path}} = Planner.plan("build it", project, needle: needle)
      assert 1 in path and 2 in path
      assert [_, retry] = Fake.seen(needle)
      assert List.last(retry.messages).content =~ "reads"
      assert count_tasks(project) == 0
    end

    test "Reads: is the last line of the context that the builder receives", %{project: project} do
      reader = task_json(9, reads: ["lib/part_1.ex", "lib/part_2.ex"])
      slices = for id <- 2..8, do: task_json(id)
      needle = answers([%{"tasks" => [task_json(1)] ++ slices ++ [reader]}])

      assert {:ok, %{tasks: tasks}} = Planner.plan("build it", project, needle: needle)

      reader = List.last(tasks)
      assert reader.context == "what is not obvious\n\nReads: lib/part_1.ex, lib/part_2.ex"

      loaded = Repo.preload(reader, [:project, :specialist, :areas, :criteria])

      {result, _log} =
        ExUnit.CaptureLog.with_log(fn ->
          Factory.Dispatch.build(loaded, :builder, "you build")
        end)

      assert {:ok, prefix} = result
      band = Enum.find(prefix.blocks, &(&1.kind == :task))
      assert band.text =~ "Reads: lib/part_1.ex, lib/part_2.ex"
    end

    test "a directory in reads is refused", %{project: project} do
      bad = %{"tasks" => [task_json(1, reads: ["lib/"]) | for(id <- 2..8, do: task_json(id))]}
      needle = answers([bad, bad])

      assert {:error, {:incomplete_task, 1, _why}} =
               Planner.plan("build it", project, needle: needle)
    end
  end

  describe "files shared without an order" do
    defp sharing(path_between?) do
      shared = "lib/shared.ex"
      others = for id <- 3..8, do: task_json(id)

      second =
        task_json(2,
          areas: [shared, "test/part_2_test.exs"],
          deps: if(path_between?, do: [1], else: [])
        )

      %{"tasks" => [task_json(1, areas: [shared, "test/part_1_test.exs"]), second | others]}
    end

    test "the same area in two tasks with no path is refused naming the pair and the file",
         %{project: project} do
      needle = answers([sharing(false), sharing(false)])

      assert {:error, {:shared_without_path, 1, 2, "lib/shared.ex"}} =
               Planner.plan("build it", project, needle: needle)

      assert [_, retry] = Fake.seen(needle)
      assert List.last(retry.messages).content =~ "lib/shared.ex"
      assert count_tasks(project) == 0
    end

    test "with a path between them it is accepted", %{project: project} do
      needle = answers([sharing(true)])
      assert {:ok, %{tasks: tasks}} = Planner.plan("build it", project, needle: needle)
      assert length(tasks) == 8
    end
  end

  describe "a read between two writers (FAB-407.13)" do
    # 1 writes lib/app.ex (unless `first_writes: false`), 3 reads it, 9 rewrites it after 3.
    defp between(opts) do
      %{"tasks" => [first, second, third | rest]} = wide()

      first_areas =
        if Keyword.get(opts, :first_writes, true),
          do: first["areas"] ++ ["lib/app.ex"],
          else: first["areas"]

      [integration | slices] = Enum.reverse(rest)

      reader =
        %{third | "reads" => third["reads"] ++ ["lib/app.ex"]}
        |> Map.put("dependencies", Keyword.get(opts, :reader_deps, [1]))

      integration = %{integration | "areas" => integration["areas"] ++ ["lib/app.ex"]}

      %{
        "tasks" =>
          [%{first | "areas" => first_areas}, second, reader] ++
            Enum.reverse(slices) ++ [integration]
      }
    end

    test "a: the measured graph is accepted on the first answer", %{project: project} do
      needle = answers([between([])])

      assert {:ok, %{tasks: tasks}} = Planner.plan("build it", project, needle: needle)
      assert [_] = Fake.seen(needle)

      reader = Enum.at(tasks, 2)
      writer = List.last(tasks)
      refute {reader.id, writer.id} in edges(project)
    end

    test "b: a reader with no earlier version closes the cycle", %{project: project} do
      plan = between(first_writes: false, reader_deps: [])
      needle = answers([plan, plan])

      assert {:error, {:reads_cycle, path}} = Planner.plan("build it", project, needle: needle)
      assert 3 in path and 9 in path
      assert count_tasks(project) == 0
    end

    test "c: the file in the project tree is the earlier version", %{project: project} do
      File.mkdir_p!(Path.join(project.path, "lib"))
      File.write!(Path.join(project.path, "lib/app.ex"), "")
      needle = answers([between(first_writes: false, reader_deps: [])])

      assert {:ok, %{tasks: tasks}} = Planner.plan("build it", project, needle: needle)
      refute {Enum.at(tasks, 2).id, List.last(tasks).id} in edges(project)
    end
  end

  describe "a refused plan goes back with every refusal (FAB-407.12)" do
    defp with_command(%{"tasks" => tasks}, id, command) do
      %{
        "tasks" =>
          Enum.map(tasks, fn
            %{"id" => ^id} = task ->
              %{task | "criteria" => [%{"text" => "works", "command" => command}]}

            task ->
              task
          end)
      }
    end

    test "f: a refused criterion and a reads cycle come back together", %{project: project} do
      plan = between(first_writes: false, reader_deps: []) |> with_command(5, "npx jest --ci x")
      needle = answers([plan, plan])

      assert {:error, {:several, [{:criteria_refused, _}, {:reads_cycle, path}]} = error} =
               Planner.plan("build it", project, needle: needle)

      assert Planner.refusal?(error)
      assert [_, retry] = Fake.seen(needle)
      message = List.last(retry.messages).content
      assert message =~ "for 2 reasons"
      assert message =~ "task 5, criterion \"works\": `npx jest --ci x`"
      assert message =~ Enum.join(path, " -> ")
      assert message =~ "fixing only those"
      assert count_tasks(project) == 0
    end

    test "g: a phase refusal and a refused criterion, the phase first", %{project: project} do
      plan = with_command(wide(), 5, "mix test && rm x")
      needle = answers([plan, plan])

      assert {:error, {:several, [{:phase_not_declared, "P1"}, {:criteria_refused, _}]}} =
               Planner.plan("build it", project, needle: needle, require_phase: "P1")

      assert [_, retry] = Fake.seen(needle)
      [_, phase, criterion] = String.split(List.last(retry.messages).content, ~r/\n\d\. /)
      assert phase =~ "\"version\": \"P1\""
      assert criterion =~ "`mix test && rm x`"
    end
  end

  describe "a refused program names the accepted ones (FAB-407.10)" do
    alias Factory.Criteria.Allowlist

    test "h: a program out of the allowlist goes back with the list and npx", %{
      project: project
    } do
      plan = with_command(wide(), 5, "npx jest --ci x")
      needle = answers([plan, with_command(wide(), 5, "jest --ci x")])

      assert {:ok, _} = Planner.plan("build it", project, needle: needle)
      assert [_, retry] = Fake.seen(needle)
      message = List.last(retry.messages).content

      for binary <- Allowlist.binaries(), do: assert(message =~ "`#{binary}`", binary)
      assert message =~ "`npx`"
    end

    test "h: a refusal of another reason has no list", %{project: project} do
      plan = with_command(wide(), 5, "mix test && rm x")
      needle = answers([plan, wide()])

      assert {:ok, _} = Planner.plan("build it", project, needle: needle)
      assert [_, retry] = Fake.seen(needle)
      refute List.last(retry.messages).content =~ "`npx`"
      refute List.last(retry.messages).content =~ "`knip`"
    end

    test "i: the planner doctrine lists every accepted program, and npx, in the command contract" do
      doctrine = File.read!(Application.app_dir(:factory, "priv/doctrine/planner.md"))
      [_, after_heading] = String.split(doctrine, "## The `command` contract", parts: 2)
      [section | _] = String.split(after_heading, "\n## ", parts: 2)

      for binary <- Allowlist.binaries(), do: assert(section =~ "`#{binary}`", binary)
      assert section =~ "`npx`"
    end
  end

  describe "every task of a first plan waits for the foundation (FAB-407.13)" do
    # the foundation is what writes ci.json: the tree starts without it
    setup %{project: project}, do: File.rm!(Path.join(project.path, "_management/ci.json"))

    # wide(), with task 1 owning ci.json and slices 2 and 3 declaring no dependency.
    defp first_plan do
      %{"tasks" => [first, two, three | rest]} = wide()
      first = %{first | "areas" => first["areas"] ++ ["_management/ci.json"]}
      loose = &%{&1 | "dependencies" => [], "reads" => []}
      %{"tasks" => [first, loose.(two), loose.(three) | rest]}
    end

    test "i: the two loose slices are written depending on the foundation, in one call",
         %{project: project} do
      needle = answers([first_plan()])

      assert {:ok, %{tasks: [f, two, three | _]}} =
               Planner.plan("build it", project, needle: needle)

      assert [_] = Fake.seen(needle)
      assert {two.id, f.id} in edges(project)
      assert {three.id, f.id} in edges(project)
    end

    test "j: with ci.json already in the tree the plan is written without the edge",
         %{project: project} do
      File.mkdir_p!(Path.join(project.path, "_management"))
      File.write!(Path.join(project.path, "_management/ci.json"), "{}")
      needle = answers([first_plan()])

      assert {:ok, %{tasks: [f, two | _]}} = Planner.plan("build it", project, needle: needle)
      refute {two.id, f.id} in edges(project)
    end

    test "l: the substitutes of a loose slice inherit the foundation", %{project: project} do
      assert {:ok, %{tasks: [f, two | _]}} =
               Planner.plan("build it", project, needle: answers([first_plan()]))

      substitutes = %{"tasks" => [task_json(20), task_json(21)]}
      original = Repo.get!(Task, two.id)

      assert {:ok, %{tasks: [a, b]}} =
               Planner.replan(original, "stuck", needle: answers([substitutes]))

      assert {a.id, f.id} in edges(project)
      assert {b.id, f.id} in edges(project)
    end
  end
end
