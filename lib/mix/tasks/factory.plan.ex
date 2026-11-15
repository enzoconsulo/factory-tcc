defmodule Mix.Tasks.Factory.Plan do
  @shortdoc "Turns a request into dispatchable tasks (the only human step)"

  @moduledoc """
  Creates (or reuses) a project and calls `Factory.Planner.plan/3` to turn a natural-language
  request into a task graph.

      mix factory.plan "<request>" --project <name>
      mix factory.plan "<request>" --project <name> --domain <domain>
      mix factory.plan "<defect>" --project <name> --defect

  This is the only human entry point: afterwards the autopilot dispatches on its own.

  An existing project (same `name`) is reused as is, keeping its `path`. A new project is
  created inside this repository, at `generated-projects/<name>` relative to the current
  directory (`default_path/2`); the directory is created if missing and initialised as its own
  git repository, so the work of each task is committed there. `generated-projects/` is
  git-ignored.

  ## `--domain`

  A new project is created with the requested `domain`, which `Factory.Tracks.for_domain/1`
  reads to route planning through the generic doctrine (`priv/doctrine/generic/`) instead of the
  software one. Without the option the domain stays `"software"`. An existing project never has
  its domain changed: if `--domain` differs from the stored one, the task refuses to plan
  (`{:error, {:domain_mismatch, stored, requested}}`).

  ## `--defect`

  A defect report on a DELIVERED project (one with a `done` task; FAB-407.6). A project without
  one is refused before the provider is called (`{:error, :defect_needs_delivered_project}`).
  Otherwise the request goes prefixed by `DEFECT REPORT: plan 1 to 3 corrective tasks; ...` and
  is planned on top of the existing tasks: maintenance, not a second plan (the guard of an
  already-planned project does not apply). The planner gets the 1..12 range and the project's
  decisions and map (`Factory.Planner.plan/3`).

  After planning, every new task without pending dependencies becomes `ready`, and the task
  prints how many tasks were created and how many are dispatchable.

  Running against the real `claude` CLI consumes subscription quota. Tests use
  `Factory.Provider.Fake`.
  """

  use Mix.Task

  import Ecto.Query, only: [from: 2]

  require Logger

  alias Factory.Planner
  alias Factory.Projects.Phase
  alias Factory.Projects.Project
  alias Factory.Repo
  alias Factory.Tasks.Transition
  alias Factory.Tools.Command

  # Caches and artifacts the catalog's stacks generate while the tests run. Untracked and outside
  # every task's areas, they would make `Git.commit/3` refuse each task's commit.
  @default_gitignore """
  # System
  .DS_Store
  Thumbs.db
  # Python
  __pycache__/
  *.pyc
  .pytest_cache/
  .venv/
  .mypy_cache/
  .ruff_cache/
  # Node
  node_modules/
  dist/
  coverage/
  # Elixir
  _build/
  deps/
  # Rust
  target/
  """

  # A checkout in LF on any machine, whatever its `core.autocrlf` (FAB-404.9): with
  # `core.autocrlf=true` every worktree of a task materialised CRLF, and a project-wide format
  # check failed on files no task could touch.
  @default_gitattributes "* text=auto eol=lf\n"

  @doc "The `.gitignore` every new project starts with (also used by the new-project page)."
  @spec default_gitignore() :: String.t()
  def default_gitignore, do: @default_gitignore

  @impl Mix.Task
  def run(args) do
    Mix.Task.run("app.start")

    {opts, rest} =
      OptionParser.parse!(args, strict: [project: :string, domain: :string, defect: :boolean])

    request = List.first(rest) || usage!()
    name = Keyword.get(opts, :project) || usage!()
    domain = Keyword.get(opts, :domain)

    case plan(request, name, domain: domain, defect: Keyword.get(opts, :defect, false)) do
      {:ok, report} ->
        print(report)

      {:error, {:project_already_exists, name}} ->
        Mix.raise(
          "project already exists: #{name} already has a plan (its phases are imported); " <>
            "choose another --project name"
        )

      {:error, {:conception_not_approved, state}} ->
        Mix.raise(
          "conception of #{name} is #{state}: approve it first " <>
            "(mix factory.conceive --approve --project #{name})"
        )

      {:error, :defect_needs_delivered_project} ->
        Mix.raise(
          "defect_needs_delivered_project: #{name} has no done task yet, so there is no " <>
            "delivered work to report a defect on; plan it without --defect"
        )

      {:error, reason} ->
        Mix.raise("planning failed: #{inspect(reason)}")
    end
  end

  @spec usage!() :: no_return()
  defp usage!, do: Mix.raise("usage: mix factory.plan \"<request>\" --project <name>")

  @doc """
  Creates or reuses project `name` and plans `request`. Public so tests can call it without
  argument parsing.

  `opts` accepts `:path` (project root) and `:domain`, both only used when the project does not
  exist yet, and passes the rest (`:needle`, `:model`, `:max_turns`, `:root`) to
  `Factory.Planner.plan/3`.

  Returns `{:ok, %{project: project, tasks: task_count, ready: ready_count}}`,
  `{:error, {:domain_mismatch, stored, requested}}` when `:domain` differs from the one of an
  existing project, `{:error, {:project_already_exists, name}}` when the existing project ALREADY
  has a plan (phases imported: a second plan would collide on the phase version, and it is
  refused BEFORE the planner runs, so nothing is spent), or `{:error, reason}` from planning.
  Nothing is promoted when planning fails.
  """
  @spec plan(String.t(), String.t(), keyword()) :: {:ok, map()} | {:error, term()}
  def plan(request, name, opts \\ []) do
    {path, opts} = Keyword.pop(opts, :path)
    {domain, opts} = Keyword.pop(opts, :domain)
    {defect?, planner_opts} = Keyword.pop(opts, :defect, false)

    with :ok <- defect_target(name, defect?),
         {:ok, project} <- get_or_create_project(name, path, domain),
         {:ok, request} <- prepare(request, project, defect?),
         {:ok, %{tasks: tasks}} <- Planner.plan(request, project, planner_opts) do
      ready = promote(tasks)
      {:ok, %{project: project, tasks: length(tasks), ready: ready}}
    end
  end

  @defect_prefix "DEFECT REPORT: plan 1 to 3 corrective tasks; the first criterion of each is " <>
                   "an executed command that reproduces the defect (fails today, passes after " <>
                   "the fix)."

  # A defect report on a project that does not exist creates nothing.
  defp defect_target(name, true) do
    if Repo.get_by(Project, name: name), do: :ok, else: {:error, :defect_needs_delivered_project}
  end

  defp defect_target(_name, false), do: :ok

  # A defect report needs delivered work and adds to it; any other request needs a project with
  # no plan yet.
  defp prepare(request, project, true) do
    if Repo.exists?(
         from(t in Factory.Tasks.Task, where: t.project_id == ^project.id and t.status == :done)
       ),
       do: {:ok, @defect_prefix <> "\n\n" <> request},
       else: {:error, :defect_needs_delivered_project}
  end

  defp prepare(request, project, false) do
    with :ok <- ensure_not_planned(project), do: {:ok, request}
  end

  # Phases are unique per `{project, version}`: planning again over a project that already has
  # them would only fail at the write, after the planner's cost was spent. A plan without phases
  # (generic domains) leaves no such trace, so existing tasks count as "already planned" too:
  # otherwise the second plan would ADD its tasks on top of the first. Lineage replanning goes
  # through `Planner.replan/3`, which does not pass here.
  defp ensure_not_planned(project) do
    if Repo.exists?(from(p in Phase, where: p.project_id == ^project.id)) or
         Repo.exists?(from(t in Factory.Tasks.Task, where: t.project_id == ^project.id)) do
      {:error, {:project_already_exists, project.name}}
    else
      :ok
    end
  end

  @doc false
  @spec ensure_project(String.t(), Path.t() | nil, String.t() | nil) ::
          {:ok, Project.t()} | {:error, term()}
  def ensure_project(name, path, domain), do: get_or_create_project(name, path, domain)

  defp get_or_create_project(name, path, domain) do
    case Repo.get_by(Project, name: name) do
      nil ->
        path = path || default_path(name)
        File.mkdir_p!(path)
        init_repository(path, name)
        attrs = put_domain(%{"name" => name, "path" => path}, domain)
        {:ok, Repo.insert!(Project.changeset(%Project{}, attrs))}

      %Project{domain: stored} when domain != nil and domain != stored ->
        {:error, {:domain_mismatch, stored, domain}}

      project ->
        {:ok, project}
    end
  end

  defp put_domain(attrs, nil), do: attrs
  defp put_domain(attrs, domain), do: Map.put(attrs, "domain", domain)

  @doc """
  Where a NEW project is created when the caller gives no `:path`:
  `<base>/generated-projects/<name>`, with `base` defaulting to the current working directory.

  ## Examples

      iex> Mix.Tasks.Factory.Plan.default_path("shortener", "/factory")
      Path.expand("/factory/generated-projects/shortener")
  """
  @spec default_path(String.t(), Path.t()) :: Path.t()
  def default_path(name, base \\ File.cwd!()),
    do: Path.expand(Path.join([base, "generated-projects", name]))

  # Without its own repository, the commit made at the end of each task would land in this one.
  # A directory that already has `.git` is left alone.
  defp init_repository(path, name) do
    if File.dir?(Path.join(path, ".git")) do
      :ok
    else
      result =
        with {:ok, %{code: 0}} <- Command.run(path, "git", ["init"]),
             :ok <- File.write(Path.join(path, ".gitignore"), @default_gitignore),
             :ok <- write_gitattributes(path),
             {:ok, %{code: 0}} <-
               Command.run(path, "git", ["add", "--", ".gitignore", ".gitattributes"]),
             {:ok, %{code: 0}} <-
               Command.run(path, "git", ["commit", "-m", "chore: project #{name} created"]) do
          :ok
        end

      if result != :ok do
        Logger.warning("could not initialise git in #{path}: #{inspect(result)}")
      end

      :ok
    end
  end

  # A `.gitattributes` the directory already has is the project's own: it is kept as it is.
  defp write_gitattributes(path) do
    file = Path.join(path, ".gitattributes")
    if File.exists?(file), do: :ok, else: File.write(file, @default_gitattributes)
  end

  # The planner returns tasks with `:areas`, `:criteria` and `:dependencies` preloaded, and
  # every dependency points inside the same batch (the planner rejects outside references
  # and cycles), so promotion only needs this batch.
  defp promote(tasks), do: Transition.promote_ready(tasks)

  defp print(report) do
    Mix.shell().info(
      "project #{report.project.name}: #{report.tasks} task(s) created, " <>
        "#{report.ready} ready for dispatch"
    )
  end
end
