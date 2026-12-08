defmodule Factory.PlanTaskTest do
  @moduledoc """
  Locks `mix factory.plan`, the only human step: it creates or reuses the project, calls
  `Factory.Planner.plan/3` and promotes to `ready` every new task without pending
  dependencies.
  """

  use Factory.DataCase, async: true

  doctest Mix.Tasks.Factory.Plan, only: [default_path: 2]

  alias Factory.Projects.Project
  alias Factory.Provider.Fake
  alias Factory.Repo
  alias Factory.Tasks.Task
  alias Factory.Tools.Command
  alias Mix.Tasks.Factory.Plan

  setup do
    root = Path.join(System.tmp_dir!(), "factory-plan-#{System.unique_integer([:positive])}")
    on_exit(fn -> File.rm_rf(root) end)

    %{root: root, name: "project-#{System.unique_integer([:positive])}"}
  end

  defp task_json(id, opts \\ []) do
    %{
      "id" => id,
      "title" => Keyword.get(opts, :title, "task #{id}"),
      "goal" => Keyword.get(opts, :goal, "part #{id} of the system exists"),
      "context" => Keyword.get(opts, :context, "builds on what already exists"),
      "areas" =>
        Keyword.get(opts, :areas, [
          "lib/example_#{id}.ex",
          "test/example_#{id}_test.exs"
          | if(id == 1, do: ["_management/ci.json"], else: [])
        ]),
      "criteria" =>
        Keyword.get(opts, :criteria, [
          %{
            "text" => "part #{id} works",
            "command" => "mix test test/example_#{id}_test.exs"
          }
        ]),
      "dependencies" => Keyword.get(opts, :dependencies, [])
    }
  end

  defp valid_plan(count) do
    tasks = Enum.map(1..count, &task_json/1)
    %{"tasks" => tasks}
  end

  # Through `Command`, which waits for the end of the stream: `System.cmd/3` now and then hands
  # back git's output empty on Windows (FAB-503.5).
  defp git!(root, args) do
    {:ok, %{code: 0, stdout: output}} = Command.run(root, "git", args)
    output
  end

  defp script!(map) do
    text = "Here is the plan:\n\n```json\n#{Jason.encode!(map)}\n```\n"

    {:ok, needle} =
      Fake.start(script: [Fake.response(blocks: [%{type: :text, text: text}])])

    needle
  end

  describe "plan/3 — valid plan" do
    test "creates the project and stores the tasks", %{root: root, name: name} do
      needle = script!(valid_plan(8))

      assert {:ok, report} = Plan.plan("build module X", name, needle: needle, path: root)

      assert report.tasks == 8
      assert report.project.name == name
      assert File.dir?(root)
      assert Repo.get_by(Project, name: name)
    end

    test "at least one task without dependencies becomes ready", %{root: root, name: name} do
      tasks =
        Enum.map(1..8, fn
          1 -> task_json(1, dependencies: [2])
          id -> task_json(id)
        end)

      needle = script!(%{"tasks" => tasks})

      assert {:ok, report} = Plan.plan("build module Y", name, needle: needle, path: root)

      assert report.ready > 0

      project = Repo.get_by(Project, name: name)

      ready =
        Task
        |> Ecto.Query.where(project_id: ^project.id, status: :ready)
        |> Repo.all()

      assert length(ready) == report.ready
      assert ready != []
    end

    test "a task with a pending dependency does not become ready", %{root: root, name: name} do
      tasks =
        Enum.map(1..8, fn
          1 -> task_json(1, dependencies: [2])
          id -> task_json(id)
        end)

      needle = script!(%{"tasks" => tasks})

      assert {:ok, report} = Plan.plan("build module W", name, needle: needle, path: root)

      # 8 tasks, one of which (#1) depends on another still in backlog: at most 7 ready.
      assert report.ready < report.tasks
    end

    test "an existing project is reused, not duplicated", %{root: root, name: name} do
      File.mkdir_p!(root)

      project =
        %Project{} |> Project.changeset(%{name: name, path: root}) |> Repo.insert!()

      needle = script!(valid_plan(8))

      assert {:ok, report} = Plan.plan("continue the project", name, needle: needle, path: root)

      assert report.project.id == project.id
      assert Repo.aggregate(Ecto.Query.where(Project, name: ^name), :count) == 1
    end
  end

  describe "plan/3 — project git repository" do
    test "the initial .gitignore covers the caches the catalog's stacks generate", %{
      root: root,
      name: name
    } do
      needle = script!(valid_plan(8))
      assert {:ok, _report} = Plan.plan("build something new", name, needle: needle, path: root)

      for entry <- ~w(__pycache__/ *.pyc .pytest_cache/ .venv/ .mypy_cache/ .ruff_cache/
                      node_modules/ dist/ coverage/ _build/ deps/ target/ .DS_Store Thumbs.db) do
        assert File.read!(Path.join(root, ".gitignore")) =~ entry
      end

      File.mkdir_p!(Path.join(root, "tests/__pycache__"))
      File.write!(Path.join(root, "tests/__pycache__/x.pyc"), "bytecode")
      assert git!(root, ["status", "--porcelain", "--untracked-files=all"]) == ""
    end

    test "a new project checks text out in LF even under core.autocrlf=true (FAB-404.9)", %{
      root: root,
      name: name
    } do
      needle = script!(valid_plan(8))
      assert {:ok, _report} = Plan.plan("build something new", name, needle: needle, path: root)

      first = root |> git!(["rev-list", "--max-parents=0", "HEAD"]) |> String.trim()
      assert git!(root, ["show", "--name-only", "--format=", first]) =~ ".gitattributes"
      assert File.read!(Path.join(root, ".gitattributes")) =~ "* text=auto eol=lf"

      git!(root, ["config", "core.autocrlf", "true"])
      File.write!(Path.join(root, "note.txt"), "one\ntwo\n")
      git!(root, ["add", "--", "note.txt"])
      git!(root, ["commit", "--quiet", "-m", "note"])

      tree = root <> "-lf"
      on_exit(fn -> File.rm_rf(tree) end)
      git!(root, ["worktree", "add", "--quiet", "--detach", tree])

      assert File.read!(Path.join(tree, "note.txt")) == "one\ntwo\n"
    end

    test "a .gitattributes already in the directory is kept as it is (FAB-404.9)", %{
      root: root,
      name: name
    } do
      File.mkdir_p!(root)
      File.write!(Path.join(root, ".gitattributes"), "*.bin binary\n")
      needle = script!(valid_plan(8))
      assert {:ok, _report} = Plan.plan("build something new", name, needle: needle, path: root)

      assert File.read!(Path.join(root, ".gitattributes")) == "*.bin binary\n"
    end

    test "a new project gets its own .git and one commit", %{root: root, name: name} do
      needle = script!(valid_plan(8))

      assert {:ok, _report} = Plan.plan("build something new", name, needle: needle, path: root)

      assert File.dir?(Path.join(root, ".git"))

      top = root |> git!(["rev-parse", "--show-toplevel"]) |> String.trim()
      assert Path.basename(top) == Path.basename(root)

      log = git!(root, ["log", "--oneline"])
      assert log =~ "chore: project #{name} created"

      assert log
             |> String.split("
",
               trim: true
             )
             |> length() == 1
    end

    test "an existing project gets no new commit", %{root: root, name: name} do
      File.mkdir_p!(root)
      git!(root, ["init", "--quiet"])
      git!(root, ["config", "user.email", "factory@test.local"])
      git!(root, ["config", "user.name", "Factory Test"])
      git!(root, ["commit", "--allow-empty", "-m", "initial", "--quiet"])

      %Project{} |> Project.changeset(%{name: name, path: root}) |> Repo.insert!()

      needle = script!(valid_plan(8))

      assert {:ok, _report} =
               Plan.plan("continue the existing project", name, needle: needle, path: root)

      log = git!(root, ["log", "--oneline"])

      assert log
             |> String.split("
",
               trim: true
             )
             |> length() == 1
    end

    test "a directory that already has .git is left alone", %{root: root, name: name} do
      File.mkdir_p!(root)
      git!(root, ["init", "--quiet"])
      git!(root, ["config", "user.email", "factory@test.local"])
      git!(root, ["config", "user.name", "Factory Test"])
      git!(root, ["commit", "--allow-empty", "-m", "already here", "--quiet"])

      needle = script!(valid_plan(8))

      assert {:ok, _report} =
               Plan.plan("build on a versioned directory", name, needle: needle, path: root)

      log = git!(root, ["log", "--oneline"])
      refute log =~ "chore: project"

      assert log
             |> String.split("
",
               trim: true
             )
             |> length() == 1
    end
  end

  describe "plan/3 — domain" do
    test "a new project with a domain stores it and plans with the generic doctrine", %{
      root: root,
      name: name
    } do
      needle = script!(valid_plan(8))

      assert {:ok, report} =
               Plan.plan("build a presentation deck", name,
                 needle: needle,
                 path: root,
                 domain: "presentation"
               )

      assert report.project.domain == "presentation"

      [request] = Fake.seen(needle)
      prefix_text = Enum.map_join(request.prefix, "
", & &1.text)
      assert prefix_text =~ "GENERIC track"
    end

    test "without a domain, a new project is created as \"software\"", %{root: root, name: name} do
      needle = script!(valid_plan(8))

      assert {:ok, report} = Plan.plan("build module Z", name, needle: needle, path: root)

      assert report.project.domain == "software"
    end

    test "an existing project with a different domain is refused, writing no task", %{
      root: root,
      name: name
    } do
      File.mkdir_p!(root)

      project =
        %Project{}
        |> Project.changeset(%{name: name, path: root, domain: "software"})
        |> Repo.insert!()

      needle = script!(valid_plan(8))

      assert {:error, {:domain_mismatch, "software", "presentation"}} =
               Plan.plan("continue the project", name,
                 needle: needle,
                 path: root,
                 domain: "presentation"
               )

      assert Repo.aggregate(Ecto.Query.where(Task, project_id: ^project.id), :count) == 0
    end
  end

  describe "plan/3 — a project that already has a plan (FAB-407.9)" do
    test "is refused BEFORE the planner runs, with a clear error", %{root: root, name: name} do
      File.mkdir_p!(root)

      project =
        %Project{} |> Project.changeset(%{name: name, path: root}) |> Repo.insert!()

      Repo.insert!(%Factory.Projects.Phase{
        project_id: project.id,
        version: "v0.1",
        title: "first",
        position: 1
      })

      # An empty script: if the planner were called it would fail with `:script_exhausted`.
      {:ok, needle} = Fake.start(script: [])

      assert {:error, {:project_already_exists, ^name}} =
               Plan.plan("again", name, needle: needle, path: root)

      assert Repo.aggregate(Ecto.Query.where(Task, project_id: ^project.id), :count) == 0
    end
  end

  describe "plan/3 — a project with tasks but no phases (FAB-707.17)" do
    test "is refused BEFORE the planner runs, instead of adding tasks on top", %{
      root: root,
      name: name
    } do
      File.mkdir_p!(root)

      project =
        %Project{} |> Project.changeset(%{name: name, path: root}) |> Repo.insert!()

      Repo.insert!(%Task{project_id: project.id, code: "T-001", title: "x", status: :ready})

      {:ok, needle} = Fake.start(script: [])

      assert {:error, {:project_already_exists, ^name}} =
               Plan.plan("again", name, needle: needle, path: root)

      assert Repo.aggregate(Ecto.Query.where(Task, project_id: ^project.id), :count) == 1
    end
  end

  describe "--defect: a defect report on a delivered project (FAB-407.6)" do
    defp project_with!(root, name, status) do
      File.mkdir_p!(root)
      project = %Project{} |> Project.changeset(%{name: name, path: root}) |> Repo.insert!()
      Repo.insert!(%Task{project_id: project.id, code: "T-001", title: "x", status: status})
      project
    end

    test "a project without a done task is refused before the provider is called", %{
      root: root,
      name: name
    } do
      project_with!(root, name, :ready)
      {:ok, needle} = Fake.start(script: [])

      assert {:error, :defect_needs_delivered_project} =
               Plan.plan("the total is wrong", name, needle: needle, defect: true)

      assert Fake.seen(needle) == []
    end

    test "the CLI prints the refusal", %{root: root, name: name} do
      project_with!(root, name, :ready)

      assert_raise Mix.Error, ~r/defect_needs_delivered_project|delivered/, fn ->
        Plan.run(["the total is wrong", "--project", name, "--defect"])
      end
    end

    test "on a delivered project the request starts with DEFECT REPORT", %{
      root: root,
      name: name
    } do
      project = project_with!(root, name, :done)
      needle = script!(valid_plan(1))

      assert {:ok, %{tasks: 1}} =
               Plan.plan("the total is wrong", name, needle: needle, defect: true)

      [%{messages: [%{content: message}]}] = Fake.seen(needle)
      assert String.starts_with?(message, "DEFECT REPORT: plan 1 to 3 corrective tasks")
      assert message =~ "the total is wrong"
      assert Repo.aggregate(Ecto.Query.where(Task, project_id: ^project.id), :count) == 2
    end
  end

  describe "default_path/2 — where a new project is created" do
    test "is INSIDE the factory, under generated-projects/, not next to it" do
      base = Path.expand("/factory")
      path = Plan.default_path("chess", base)

      assert path == Path.join([base, "generated-projects", "chess"])
      assert String.starts_with?(path, base <> "/")
    end

    test "without a base, uses the current working directory" do
      assert Plan.default_path("x") == Path.join([File.cwd!(), "generated-projects", "x"])
    end
  end

  describe "plan/3 — invalid plan" do
    test "the planner's error propagates and no task is created", %{root: root, name: name} do
      needle = script!(valid_plan(3))

      assert {:error, _reason} = Plan.plan("small request", name, needle: needle, path: root)

      project = Repo.get_by(Project, name: name)
      assert Repo.aggregate(Ecto.Query.where(Task, project_id: ^project.id), :count) == 0
    end
  end

  describe "run/1 — CLI usage" do
    test "without --project, refuses with a clear message (Mix.Error)" do
      assert_raise Mix.Error, ~r/--project/, fn ->
        Plan.run(["test request"])
      end
    end

    test "without the request, refuses with a clear message" do
      assert_raise Mix.Error, ~r/usage:/, fn ->
        Plan.run(["--project", "some-name"])
      end
    end
  end
end
