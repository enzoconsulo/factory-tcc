defmodule Factory.DispatchTest do
  @moduledoc """
  An agent's initial message assembles the four `Factory.Prompt.Prefix` bands, in order, from a
  real task and a role — calling `Tools.Catalog`, `Team.Resolution`, `Index.CodeMap` and
  `Prompt.Prefix` together.
  """

  use Factory.DataCase, async: true

  import Ecto.Query, only: [from: 2]
  import ExUnit.CaptureLog

  alias Ecto.Adapters.SQL
  alias Factory.Catalog.Selection
  alias Factory.Dispatch
  alias Factory.Embedder.Fake
  alias Factory.InterfaceGate
  alias Factory.Memory.Chunk
  alias Factory.Memory.Context
  alias Factory.Projects.Project
  alias Factory.Projects.Specialist
  alias Factory.Tasks.Area
  alias Factory.Tasks.Criterion
  alias Factory.Tasks.Task

  @preloads [:project, :specialist, :areas, :criteria]

  setup do
    root = Path.join(System.tmp_dir!(), "dispatch-#{System.unique_integer([:positive])}")
    File.mkdir_p!(Path.join(root, "lib"))

    File.write!(Path.join(root, "lib/example.ex"), """
    defmodule Example do
      @moduledoc "An example from the project the agent will build."
      @doc "Adds two numbers."
      def add(a, b), do: a + b
    end
    """)

    on_exit(fn -> File.rm_rf(root) end)

    project =
      %Project{}
      |> Project.changeset(%{
        name: "project-#{System.unique_integer([:positive])}",
        path: root
      })
      |> Repo.insert!()

    %{project: project}
  end

  defp task!(project, attrs \\ %{}) do
    default = %{
      project_id: project.id,
      code: "T-#{100 + System.unique_integer([:positive])}",
      title: "build feature X",
      goal: "endpoint Y exists",
      context: "the project already has schema Z"
    }

    %Task{}
    |> Task.changeset(Map.merge(default, attrs))
    |> Repo.insert!()
  end

  defp reload(task), do: task |> Repo.reload!() |> Repo.preload(@preloads)

  defp area!(task, path) do
    %Area{} |> Area.changeset(%{task_id: task.id, path: path}) |> Repo.insert!()
  end

  defp criterion!(task, attrs) do
    %Criterion{}
    |> Criterion.changeset(Map.put(attrs, :task_id, task.id))
    |> Repo.insert!()
  end

  defp specialist!(project, attrs) do
    %Specialist{}
    |> Specialist.changeset(Map.put(attrs, :project_id, project.id))
    |> Repo.insert!()
  end

  # Postgrex has no extension for `vector`, so the literal is spliced into the SQL. The vector
  # comes from the body (deterministic `Fake.vector/1`); the hybrid search returns every
  # candidate of a one-chunk project.
  defp insert_chunk!(project_id, source, body) do
    literal = "[" <> Enum.map_join(Fake.vector(body), ",", &Float.to_string/1) <> "]"
    hash = Chunk.hash(body)

    SQL.query!(
      Repo,
      """
      INSERT INTO chunks (project_id, source, body, hash, embedding, inserted_at, updated_at)
      VALUES ($1, $2, $3, $4, '#{literal}'::vector, NOW(), NOW())
      """,
      [project_id, source, body, hash]
    )

    :ok
  end

  # Test prefixes are short, so they trigger the minimum-cacheable warning; capture it.
  defp build!(task, role, role_text, opts \\ []) do
    {result, _log} =
      ExUnit.CaptureLog.with_log(fn -> Dispatch.build(task, role, role_text, opts) end)

    result
  end

  describe "the four bands, in Prompt.Block order" do
    test "tools, doctrine, index and task — task last and without a cache breakpoint", %{
      project: project
    } do
      task = task!(project) |> reload()

      assert {:ok, prefix} = build!(task, :builder, "you implement the task")

      assert Enum.map(prefix.blocks, & &1.kind) == [:tools, :doctrine, :index, :task]

      mark = Map.new(prefix.blocks, &{&1.kind, &1.cache_breakpoint})
      assert mark[:tools]
      assert mark[:doctrine]
      assert mark[:index]
      refute mark[:task]
    end

    test "the tools band comes from the role's Catalog", %{project: project} do
      task = task!(project) |> reload()

      assert {:ok, prefix} = build!(task, :verifier, "you verify the task")

      block = Enum.find(prefix.blocks, &(&1.kind == :tools))

      assert block.text =~ "run"
      refute block.text =~ "write", "the verifier gets no write tool"
    end

    test "the doctrine band carries the role_text parameter", %{project: project} do
      task = task!(project) |> reload()

      assert {:ok, prefix} = build!(task, :builder, "BUILDER-DOCTRINE")

      block = Enum.find(prefix.blocks, &(&1.kind == :doctrine))
      assert block.text =~ "BUILDER-DOCTRINE"
      assert block.text =~ "<your-role>"
    end

    test "the index band comes from the task's PROJECT, not from this factory", %{
      project: project
    } do
      task = task!(project) |> reload()

      assert {:ok, prefix} = build!(task, :builder, "role")

      block = Enum.find(prefix.blocks, &(&1.kind == :index))
      assert block.text =~ "Example"
      assert block.text =~ "add"
      refute block.text =~ "Factory.Dispatch", "not this factory's index"
    end

    test "the task band carries goal, context, areas and criteria", %{project: project} do
      task = task!(project)
      area!(task, "lib/example.ex")

      criterion!(task, %{
        text: "the endpoint answers 200",
        command: "mix test test/example_test.exs",
        level: :executed
      })

      task = reload(task)

      assert {:ok, prefix} = build!(task, :builder, "role")

      block = Enum.find(prefix.blocks, &(&1.kind == :task))

      assert block.text =~ task.code
      assert block.text =~ "endpoint Y exists"
      assert block.text =~ "the project already has schema Z"
      assert block.text =~ "lib/example.ex"
      assert block.text =~ "the endpoint answers 200"
      assert block.text =~ "mix test test/example_test.exs"
    end
  end

  describe "unknown role — an error, never silently empty tools" do
    test "returns {:error, :unknown_role}", %{project: project} do
      task = task!(project) |> reload()

      assert build!(task, :ghost, "role") == {:error, :unknown_role}
    end
  end

  describe "a task with a team specialist" do
    test "the doctrine includes the <specialist> block", %{project: project} do
      specialist =
        specialist!(project, %{
          identifier: "database",
          name: "the database one",
          prompt: "migrations live in priv/repo"
        })

      task = task!(project, %{specialist_id: specialist.id}) |> reload()

      assert {:ok, prefix} = build!(task, :builder, "you implement the task")

      block = Enum.find(prefix.blocks, &(&1.kind == :doctrine))
      assert block.text =~ "<specialist>"
      assert block.text =~ "migrations live in priv/repo"
    end

    test "without a specialist, only the role block", %{project: project} do
      task = task!(project) |> reload()

      assert {:ok, prefix} = build!(task, :builder, "you implement the task")

      block = Enum.find(prefix.blocks, &(&1.kind == :doctrine))
      refute block.text =~ "<specialist>"
    end

    test "an inactive specialist falls back to generic and records the defect", %{
      project: project
    } do
      specialist =
        specialist!(project, %{identifier: "database", name: "b", prompt: "x"})

      Repo.update!(Ecto.Changeset.change(specialist, active: false))

      task = task!(project, %{specialist_id: specialist.id}) |> reload()

      log =
        capture_log(fn ->
          assert {:ok, prefix} = Dispatch.build(task, :builder, "role")
          block = Enum.find(prefix.blocks, &(&1.kind == :doctrine))
          refute block.text =~ "<specialist>"
        end)

      assert log =~ "unknown specialist"
    end
  end

  describe "the retrieved memory block" do
    test "with ingested chunks, the prompt carries the block citing its source", %{
      project: project
    } do
      task = task!(project) |> reload()

      insert_chunk!(
        project.id,
        "_management/DECISIONS.md#3",
        "we decided to use Postgres for everything."
      )

      assert {:ok, prefix} = build!(task, :builder, "role")

      assert prefix.text =~ "_management/DECISIONS.md#3"
      assert prefix.text =~ "we decided to use Postgres for everything."
    end

    test "without chunks, the prompt is byte-for-byte the memoryless dispatch", %{
      project: project
    } do
      task = task!(project) |> reload()

      assert {:ok, with_memory} = build!(task, :builder, "role")
      assert {:ok, without_memory} = build!(task, :builder, "role", memory: false)

      assert with_memory.text == without_memory.text
    end

    test "memory: false disables retrieval even with a relevant chunk", %{
      project: project
    } do
      task = task!(project) |> reload()

      insert_chunk!(
        project.id,
        "some-source",
        "a chunk that would enter the block if memory were enabled."
      )

      assert {:ok, prefix} = build!(task, :builder, "role", memory: false)

      refute prefix.text =~ "some-source"
    end

    test "the block is built once per task and attempt, and rebuilt when the attempt changes", %{
      project: project
    } do
      task = task!(project) |> reload()
      Context.forget(task.id)
      insert_chunk!(project.id, "first-source", "the first chunk for this task.")

      assert {:ok, one} = build!(task, :builder, "role")
      assert one.text =~ "first-source"

      insert_chunk!(project.id, "late-source", "a chunk that arrives after the first build.")
      assert {:ok, again} = build!(task, :verifier, "role")
      refute again.text =~ "late-source"

      assert {:ok, next} = build!(%{task | attempts: task.attempts + 1}, :builder, "role")
      assert next.text =~ "late-source"
      Context.forget(task.id)
    end

    test "build/4 injects exactly the ids it is handed, without recomputing them", %{
      project: project
    } do
      task = task!(project) |> reload()
      planned = %{project: ["legacy-change-safety"], task: []}

      assert Dispatch.plan_entries(task, role: :builder) |> then(&(&1.project ++ &1.task)) ==
               Dispatch.entries(task, role: :builder)

      assert {:ok, prefix} = build!(task, :verifier, "role", planned: planned, memory: false)
      assert prefix.text =~ ~s(<entry id="legacy-change-safety">)

      assert {:ok, none} =
               build!(task, :verifier, "role", planned: %{project: [], task: []}, memory: false)

      refute none.text =~ ~s(<entry id="legacy-change-safety">)
    end

    test "the block stays out of the stable bands: two tasks share the same bands",
         %{project: project} do
      task_a = task!(project, %{title: "task A", goal: "goal A"}) |> reload()
      task_b = task!(project, %{title: "task B", goal: "goal B"}) |> reload()

      insert_chunk!(project.id, "source-a", "the chunk retrieved only for task A.")

      assert {:ok, prefix_a} = build!(task_a, :builder, "role")
      assert {:ok, prefix_b} = build!(task_b, :builder, "role")

      stable_bands = fn prefix ->
        prefix.blocks
        |> Enum.filter(&(&1.kind in [:tools, :doctrine, :index]))
        |> Enum.map_join("\n\n", & &1.text)
      end

      assert stable_bands.(prefix_a) == stable_bands.(prefix_b)
      assert prefix_a.text != prefix_b.text
    end
  end

  describe "catalog entries injected by code" do
    defp with_stack!(project, stack) do
      project |> Project.changeset(%{stack: stack}) |> Repo.update!()
    end

    test "the stack entries go at the end of the doctrine band, in a <knowledge> block", %{
      project: project
    } do
      project = with_stack!(project, ["elixir"])
      task = project |> task!() |> reload()

      assert {:ok, prefix} = build!(task, :builder, "role")
      doctrine = Enum.find(prefix.blocks, &(&1.kind == :doctrine))

      assert doctrine.text =~ "<knowledge>"
      assert doctrine.text =~ ~s(<entry id="elixir-phoenix">)
      assert String.ends_with?(doctrine.text, "</knowledge>")
      assert Dispatch.entries(task) == ["elixir-phoenix"]
    end

    test "an area rule adds +1 at the START of the task band", %{project: project} do
      project = with_stack!(project, ["elixir"])
      task = task!(project)
      area!(task, "assets/App.tsx")
      task = reload(task)

      assert {:ok, prefix} = build!(task, :builder, "role")
      band = Enum.find(prefix.blocks, &(&1.kind == :task))

      assert String.starts_with?(band.text, "<knowledge>")
      assert band.text =~ ~s(<entry id="interface">)

      assert Dispatch.entries(task) == [
               "elixir-phoenix",
               "interface",
               "visual-craft",
               "a11y-wcag",
               "motion-ui"
             ]
    end

    test "no stack and no matching area: no block and no entries", %{project: project} do
      task = project |> task!() |> reload()

      assert {:ok, prefix} = build!(task, :verifier, "role")
      refute prefix.text =~ "<knowledge>"
      assert Dispatch.entries(task, role: :verifier) == []
      assert Dispatch.entries(task) == []
    end

    test "no stack and no matching area: the builder gets only its role entries", %{
      project: project
    } do
      task = project |> task!() |> reload()

      assert {:ok, prefix} = build!(task, :builder, "role")
      assert prefix.text =~ ~s(<entry id="legacy-change-safety">)
      assert prefix.text =~ ~s(<entry id="smallest-change">)

      assert Dispatch.entries(task, role: :builder) == [
               "legacy-change-safety",
               "smallest-change"
             ]
    end

    test "opts[:entries] overrides: :none injects nothing, a list injects exactly those", %{
      project: project
    } do
      project = with_stack!(project, ["elixir"])
      task = project |> task!() |> reload()

      assert Dispatch.entries(task, entries: :none) == []
      assert Dispatch.entries(task, entries: ["interface"]) == ["interface"]

      assert {:ok, prefix} = build!(task, :builder, "role", entries: :none)
      refute prefix.text =~ "<knowledge>"
    end
  end

  describe "the project profile (FAB-707.14)" do
    test "the <profile> block ends the doctrine band, BEFORE <knowledge>", %{project: project} do
      File.write!(Path.join(project.path, "mix.exs"), "defp deps, do: []")
      project = project |> Project.changeset(%{stack: ["elixir"]}) |> Repo.update!()
      task = project |> task!() |> reload()

      assert {:ok, prefix} = build!(task, :builder, "role")
      doctrine = Enum.find(prefix.blocks, &(&1.kind == :doctrine))

      assert doctrine.text =~ "<profile>
stack: elixir"
      {profile_at, _} = :binary.match(doctrine.text, "<profile>")
      {knowledge_at, _} = :binary.match(doctrine.text, "<knowledge>")
      assert profile_at < knowledge_at
    end

    test "a project with no marker gets no <profile>", %{project: project} do
      task = project |> task!() |> reload()

      assert {:ok, prefix} = build!(task, :builder, "role")
      refute prefix.text =~ "<profile>"
    end

    test "profile: :none disables it", %{project: project} do
      File.write!(Path.join(project.path, "mix.exs"), "")
      task = project |> task!() |> reload()

      assert {:ok, prefix} = build!(task, :builder, "role", profile: :none, gap: :none)
      refute prefix.text =~ "<profile>"
    end

    test "the block is byte-stable across two dispatches", %{project: project} do
      File.write!(Path.join(project.path, "mix.exs"), "")
      task = project |> task!() |> reload()

      doctrine = fn ->
        {:ok, p} = build!(task, :builder, "role")
        Enum.find(p.blocks, &(&1.kind == :doctrine)).text
      end

      assert doctrine.() == doctrine.()
    end

    test "a profile label with no catalog entry registers one blocked task, once", %{
      project: project
    } do
      File.write!(Path.join(project.path, "mix.exs"), "")
      empty = Path.join(project.path, "empty-catalog")
      File.mkdir_p!(empty)
      task = project |> task!() |> reload()

      build!(task, :builder, "role", directory: empty)
      build!(task, :builder, "role", directory: empty)

      gap = Repo.all(from t in Task, where: t.project_id == ^project.id and t.status == :blocked)
      assert [%Task{title: "Catalog gap: elixir"}] = gap
    end
  end

  describe "the project's DESIGN.md in screen tasks (FAB-707.28)" do
    defp design!(project, text) do
      management = Path.join(project.path, "_management")
      File.mkdir_p!(management)
      File.write!(Path.join(management, "DESIGN.md"), text)
    end

    defp screen_task!(project, path, title) do
      task = task!(project, %{title: title})
      area!(task, path)
      reload(task)
    end

    # Everything up to the end of the <design> block.
    defp through_design(text) do
      [head, _rest] = String.split(text, "</design>", parts: 2)
      head <> "</design>"
    end

    @design "---\ncolors:\n  primary: \"#0B5FFF\"\n---\n\n# Lojinha\nButtons are 8px round.\n"

    test "a builder of a screen task gets the block after the project entries, before the task",
         %{project: project} do
      project = with_stack!(project, ["elixir"])
      design!(project, @design)
      task = screen_task!(project, "src/pages/Cart.tsx", "cart page UNIQUE-CART")

      assert {:ok, prefix} = build!(task, :builder, "role")
      text = prefix.text

      assert text =~ "<design>"
      assert text =~ "Buttons are 8px round."
      assert text =~ "deviation"

      {design_at, _} = :binary.match(text, "<design>")
      {knowledge_at, _} = :binary.match(text, ~s(<entry id="elixir-phoenix">))
      {task_at, _} = :binary.match(text, "UNIQUE-CART")
      assert knowledge_at < design_at
      assert design_at < task_at

      assert "DESIGN.md" in Dispatch.entries(task, role: :builder)
    end

    test "two screen tasks of the project share the prefix byte for byte through the block", %{
      project: project
    } do
      project = with_stack!(project, ["elixir"])
      design!(project, @design)
      cart = screen_task!(project, "src/pages/Cart.tsx", "cart page UNIQUE-CART")
      checkout = screen_task!(project, "src/styles/checkout.css", "checkout UNIQUE-CHECKOUT")

      {:ok, one} = build!(cart, :builder, "role")
      {:ok, two} = build!(checkout, :builder, "role")

      assert through_design(one.text) == through_design(two.text)
      refute through_design(one.text) =~ "UNIQUE-CART"
    end

    test "the reviewer of a screen task gets it; the verifier and a server task do not", %{
      project: project
    } do
      design!(project, @design)
      screen = screen_task!(project, "src/pages/Cart.tsx", "cart page")
      server = screen_task!(project, "src/server/routes.ts", "routes")

      {:ok, reviewer} = build!(screen, :reviewer, "role")
      {:ok, verifier} = build!(screen, :verifier, "role")
      {:ok, builder} = build!(server, :builder, "role")

      assert reviewer.text =~ "<design>"
      refute verifier.text =~ "<design>"
      refute builder.text =~ "<design>"
      refute "DESIGN.md" in Dispatch.entries(screen, role: :verifier)
      refute "DESIGN.md" in Dispatch.entries(server, role: :builder)
    end

    # FAB-707.36: one definition of a screen file. The ceiling, the `interface` rule, the
    # `DESIGN.md` injection and the interface gate answer the same for every path. FAB-707.37:
    # per surface, the surface read from the project's roadmap. `x.astro` is a screen since
    # FAB-707.37; a test file never is.
    @all [:web, :mobile, :desktop, :terminal]
    @native [:mobile, :desktop, :terminal]
    # FAB-707.38: the screen entry is the one of the surface.
    @screen_entries ~w(interface interface-mobile interface-desktop interface-terminal)
    @screen_table [
      {"src/a.tsx", @all},
      {"a.css", @all},
      {"index.html", @all},
      {"x/y.vue", @all},
      {"x.svelte", @all},
      {"x.jsx", @all},
      {"A.HTML", @all},
      {"x.astro", @all},
      {"lib/app_web/live/home.html.heex", @all},
      {"src/styles/app.scss", @all},
      {"Views/Main.xaml", @all},
      {"internal/ui/list.go", @native},
      {"app/screens/home.py", @native},
      {"cmd/tool/main.go", [:terminal]},
      {"internal/ui/list_test.go", []},
      {"src/hooks/useBooks.test.tsx", []},
      {"e2e/smoke.spec.ts", []},
      {"lib/a.ex", []},
      {"a.md", []},
      {"README.md", []}
    ]

    defp surface!(project, surface) do
      dir = Path.join(project.path, "_management/conception")
      File.mkdir_p!(dir)
      roadmap = %{"surface" => to_string(surface), "phases" => [%{"id" => "P1"}]}
      File.write!(Path.join(dir, "roadmap.json"), Jason.encode!(roadmap))
    end

    test "the ceiling, the interface rule, DESIGN.md and the gate agree on every path", %{
      project: project
    } do
      design!(project, @design)

      for surface <- [:none | @all] do
        surface!(project, surface)

        for {path, surfaces} <- @screen_table do
          screen? = surface in surfaces
          task = screen_task!(project, path, "task for #{path} on #{surface}")

          answers = %{
            ceiling: Selection.area_limit([path], surface) == 5,
            interface:
              Enum.any?(
                Selection.for_task([path], [], surface: surface),
                &(&1 in @screen_entries)
              ),
            design: "DESIGN.md" in Dispatch.entries(task, role: :builder),
            gate: InterfaceGate.screen_paths([path], surface) == [path]
          }

          assert answers ==
                   %{ceiling: screen?, interface: screen?, design: screen?, gate: screen?},
                 "#{path} on #{surface}: #{inspect(answers)}"
        end
      end
    end

    test "a project without a roadmap is the web", %{project: project} do
      design!(project, @design)

      refute "DESIGN.md" in Dispatch.entries(screen_task!(project, "internal/ui/a.go", "go ui"),
               role: :builder
             )

      assert "DESIGN.md" in Dispatch.entries(screen_task!(project, "src/a.tsx", "tsx"),
               role: :builder
             )
    end

    test "without the file the prompt is what it was before the card", %{project: project} do
      task = screen_task!(project, "src/pages/Cart.tsx", "cart page")

      {:ok, without_file} = build!(task, :builder, "role")
      {:ok, disabled} = build!(task, :builder, "role", design: :none)

      refute without_file.text =~ "<design>"
      assert without_file.text == disabled.text
      refute "DESIGN.md" in Dispatch.entries(task, role: :builder)
    end

    test "the block names final.html only when the file exists", %{project: project} do
      design!(project, @design)
      without = Dispatch.design_block(project.path)
      refute without =~ "final.html"

      tiles = Path.join([project.path, "_management", "conception", "style-tiles"])
      File.mkdir_p!(tiles)
      File.write!(Path.join(tiles, "final.html"), "<html></html>")
      with_file = Dispatch.design_block(project.path)

      assert with_file =~ "_management/conception/style-tiles/final.html"

      assert String.replace(
               with_file,
               ~r/ The final screen this contract.*?instead of redrawing it\./s,
               ""
             ) ==
               without
    end

    # FAB-707.39: the sketches of the screens have a reader.
    test "the block sends the builder and the reviewer to the sketch only when SCREENS.md exists",
         %{
           project: project
         } do
      design!(project, @design)
      without = Dispatch.design_block(project.path)
      refute without =~ "conception/screens"

      File.write!(Path.join(project.path, "_management/SCREENS.md"), "# Screens\n")
      with_file = Dispatch.design_block(project.path)
      assert with_file =~ "`_management/SCREENS.md`"
      assert with_file =~ "`_management/conception/screens/<id>.html`"
      assert with_file =~ "port its layout"

      assert with_file =~ "the reviewer refuses it"

      task = screen_task!(project, "src/pages/Cart.tsx", "cart page")
      {:ok, prefix} = build!(task, :builder, "role")
      assert prefix.text =~ with_file
      {:ok, prefix} = build!(task, :reviewer, "role")
      assert prefix.text =~ with_file
    end

    test "a 40 KB file is cut at 14 400 bytes with the cut line", %{project: project} do
      design!(project, String.duplicate("a design line of the project ✓\n", 1_300))
      task = screen_task!(project, "src/pages/Cart.tsx", "cart page")

      {:ok, prefix} = build!(task, :builder, "role")
      [_, block] = String.split(prefix.text, "<design>", parts: 2)
      [block, _] = String.split(block, "</design>", parts: 2)

      assert block =~ "[DESIGN.md truncated]"
      assert String.valid?(block)
      assert byte_size(block) < 14_400 + 400
    end

    test "the planned record is what the build injects", %{project: project} do
      design!(project, @design)
      task = screen_task!(project, "src/pages/Cart.tsx", "cart page")

      planned = Dispatch.plan_entries(task, role: :builder)
      assert "DESIGN.md" in Dispatch.recorded(planned)

      {:ok, prefix} = build!(task, :builder, "role", planned: planned)
      assert prefix.text =~ "<design>"
    end
  end

  describe "the doctrine band apart from the message (R-T1)" do
    test "two tasks of the same project and role share the doctrine bytes; the rest differs", %{
      project: project
    } do
      one = task!(project, %{title: "first task UNIQUE-ONE"}) |> reload()
      two = task!(project, %{title: "second task UNIQUE-TWO"}) |> reload()

      {:ok, prefix_one} = build!(one, :builder, "you implement the task")
      {:ok, prefix_two} = build!(two, :builder, "you implement the task")

      doctrine = Dispatch.doctrine_text(prefix_one)
      assert doctrine =~ "you implement the task"
      assert doctrine == Dispatch.doctrine_text(prefix_two)
      refute doctrine =~ "UNIQUE-ONE"

      assert {:ok, rest_one} = Dispatch.without_doctrine(prefix_one.text, doctrine)
      assert {:ok, rest_two} = Dispatch.without_doctrine(prefix_two.text, doctrine)
      refute rest_one =~ "you implement the task"
      assert rest_one =~ "UNIQUE-ONE"
      assert rest_two =~ "UNIQUE-TWO"
    end

    test "a message that does not hold the band exactly once is left whole" do
      assert Dispatch.without_doctrine("no band here", "BAND") == :error
      assert Dispatch.without_doctrine("BAND and BAND", "BAND") == :error
      assert Dispatch.without_doctrine("anything", nil) == :error

      assert Dispatch.without_doctrine("tools\n\nBAND\n\ntask", "BAND") ==
               {:ok, "tools\n\ntask"}

      assert Dispatch.without_doctrine("tools\n\nBAND", "BAND") == {:ok, "tools"}
    end
  end
end
