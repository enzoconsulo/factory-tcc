defmodule Factory.Delivery do
  @moduledoc """
  The delivery package of a finished project (FAB-407.6), checked by code and without a model.

  The milestone of a roadmap phase is ONE command of the generated project, and the allowlist
  refuses chaining: a package of five files does not fit there, and "every variable the code
  reads" depends on the project's language. So the factory checks it itself, here, when the
  LAST phase closes (`Factory.Conception.Phases`):

    * `:deploy` - `DEPLOY.md` at the root with at least 3 numbered steps (`1.`, `2.`...);
    * `:env_example` - `.env.example` declares (`NAME=` or `export NAME=`; a comment does not)
      every variable `env_vars_read/1` finds in the code, except what the factory itself sets:
      `_management/` is not read and `FACTORY_APP_URL` is ignored (`PORT` is still asked). No
      variable read is fine, with or without the file;
    * `:ci` - a `.github/workflows/*.yml|*.yaml` or a `.gitlab-ci.yml`;
    * `:checklist` - `CHECKLIST.md`, not empty and at most one page (60 non-empty lines): what
      only the human does (accounts, keys, domain, store, privacy law);
    * `:readme` - `README.md` has a `## Maintenance` (or `## Manutenção`) section that cites
      `factory.plan`, the way to ask for a change or report a defect;
    * `:refused` - the main holds no work the reviewer refused (R-W2b): a mark
      `refs/factory/refused/<code>` (`Factory.Queue.Integration.mark_refused/2`) of a task that is
      not released (`done`, or `cancelled` with every substitute released) means the revert of
      that work was never proven, so the main still carries it.
  """

  import Ecto.Query, only: [from: 2]

  alias Factory.Queue.Integration
  alias Factory.Repo
  alias Factory.Tasks.Task

  @min_deploy_steps 3
  @max_checklist_lines 60

  # Set by the runtime, the shell or the CI itself: nobody writes them in a `.env`, and asking for
  # them would only teach the builder to pad `.env.example`. `FACTORY_APP_URL` is the factory's own
  # (`Milestone.Server`, `Phases.replay_usage/4` set it): no deployment reads it, so a project
  # script that does (a gate, a served test) does not oblige the app to declare it.
  @ignored_vars ~w[NODE_ENV CI HOME PATH MIX_ENV PWD FACTORY_APP_URL]

  # Dependencies, virtualenvs, build outputs and the repository itself: code the project did not
  # write, or wrote twice. `_management` is what the factory itself writes into the project (the
  # simulated-user driver): not the app's source.
  @skipped_dirs ~w[node_modules deps _build .venv dist build target .git _management]
  # Tests read variables the deployment never sets.
  @test_dirs ~w[test tests __tests__]
  @test_files ["config/test.exs"]

  @source_extensions ~w[.js .jsx .mjs .cjs .ts .tsx .mts .cts .vue .svelte .astro .py .ex .exs .go .rs]
  # A bigger file is a bundle or generated code, not the project's own.
  @max_source_bytes 1_000_000

  @name "([A-Za-z_][A-Za-z0-9_]*)"
  @readers [
    ~r/process\.env\.#{@name}/,
    ~r/process\.env\[\s*["']#{@name}["']\s*\]/,
    ~r/import\.meta\.env\.#{@name}/,
    ~r/os\.environ\[\s*["']#{@name}["']\s*\]/,
    ~r/os\.environ\.get\(\s*["']#{@name}["']/,
    ~r/os\.getenv\(\s*["']#{@name}["']/,
    ~r/System\.get_env\(\s*"#{@name}"/,
    ~r/System\.fetch_env!\(\s*"#{@name}"/,
    ~r/os\.Getenv\(\s*"#{@name}"/,
    ~r/env::var\(\s*"#{@name}"/
  ]

  # The package item that each file of the package answers for; `:refused` has no file.
  @items [
    deploy: "DEPLOY.md",
    env_example: ".env.example",
    ci: ".github/workflows/ci.yml",
    checklist: "CHECKLIST.md",
    readme: "README.md",
    refused: nil
  ]

  @type problem :: %{
          item: :deploy | :env_example | :ci | :checklist | :readme | :refused,
          detail: String.t()
        }

  @doc """
  Checks the package at `root`: `:ok`, or `{:failed, problems}` with one `%{item:, detail:}` per
  missing item, in the order deploy, env_example, ci, checklist, readme, refused.
  """
  @spec check(Path.t()) :: :ok | {:failed, [problem()]}
  def check(root), do: run(root, Enum.map(@items, &elem(&1, 0)))

  @doc "The files of the delivery package (the ones the items above answer for)."
  @spec package_files() :: [String.t()]
  def package_files, do: for({_item, file} <- @items, file, do: file)

  @doc """
  `check/1` limited to the items whose file is in `files` (paths relative to the root): what a
  task that writes only some of the package is held to. A problem with no package file (a
  refused task) belongs to no task, only to the milestone's `check/1`.
  """
  @spec check(Path.t(), [String.t()]) :: :ok | {:failed, [problem()]}
  def check(root, files),
    do: run(root, for({item, file} <- @items, file in files, do: item))

  @doc """
  What the package will ask of the tree at `root` NOW, one phrase per item with a file, built
  from the same constants and readers `check/1` uses: what the plan, the builder and the
  reviewer of a package task must read, since the gate judges by it (R-Z53).
  """
  @spec requirements(Path.t()) :: [String.t()]
  def requirements(root) do
    vars =
      case env_vars_read(root) do
        [] -> "`.env.example` declares no variable: the code reads none"
        read -> "`.env.example` declares #{Enum.join(read, ", ")} (read by the code)"
      end

    [
      "`DEPLOY.md` has at least #{@min_deploy_steps} numbered steps (`1.`, `2.`...)",
      vars,
      "a CI: `.github/workflows/*.yml|*.yaml` or `.gitlab-ci.yml`",
      "`CHECKLIST.md` is not empty and has at most #{@max_checklist_lines} non-empty lines",
      "`README.md` has a `## Maintenance` section that cites `factory.plan`"
    ]
  end

  defp run(root, items) do
    problems =
      items
      |> Enum.map(&item(&1, root))
      |> Enum.reject(&(&1 == :ok))

    if problems == [], do: :ok, else: {:failed, problems}
  end

  defp item(:deploy, root), do: deploy(root)
  defp item(:env_example, root), do: env_example(root)
  defp item(:ci, root), do: ci(root)
  defp item(:checklist, root), do: checklist(root)
  defp item(:readme, root), do: readme(root)
  defp item(:refused, root), do: refused(root)

  @doc """
  The environment variables the project's source reads, sorted and unique: `process.env.X`,
  `process.env["X"]`, `import.meta.env.X`, `os.environ["X"]`, `os.environ.get("X")`,
  `os.getenv("X")`, `System.get_env("X")`, `System.fetch_env!("X")`, `os.Getenv("X")` and
  `env::var("X")`. Dependencies, build outputs, tests and `_management/` (the factory's own
  files) are not read; the variables the runtime or the factory sets
  (#{Enum.join(@ignored_vars, ", ")}) are left out.
  """
  @spec env_vars_read(Path.t()) :: [String.t()]
  def env_vars_read(root) do
    root
    |> source_files("")
    |> Enum.flat_map(&vars_in(Path.join(root, &1)))
    |> Enum.reject(&(&1 in @ignored_vars))
    |> Enum.uniq()
    |> Enum.sort()
  end

  # --- the items ------------------------------------------------------------------------

  defp deploy(root) do
    case File.read(Path.join(root, "DEPLOY.md")) do
      {:ok, text} ->
        steps = text |> String.split("\n") |> Enum.count(&Regex.match?(~r/^\s*\d+\./, &1))

        if steps >= @min_deploy_steps,
          do: :ok,
          else:
            problem(
              :deploy,
              "DEPLOY.md has #{steps} numbered step(s); it needs at least #{@min_deploy_steps}"
            )

      _missing ->
        problem(:deploy, "DEPLOY.md is missing: write the deployment step by step (1., 2., 3.)")
    end
  end

  defp env_example(root) do
    case env_vars_read(root) -- declared(root) do
      [] ->
        :ok

      missing ->
        problem(
          :env_example,
          ".env.example does not declare #{Enum.join(missing, ", ")}, read by the code"
        )
    end
  end

  defp declared(root) do
    case File.read(Path.join(root, ".env.example")) do
      {:ok, text} ->
        for line <- String.split(text, "\n"),
            [_, name] <- [Regex.run(~r/^\s*(?:export\s+)?#{@name}\s*=/, line)],
            do: name

      _missing ->
        []
    end
  end

  defp ci(root) do
    workflows = Path.join([root, ".github", "workflows"])

    found =
      File.regular?(Path.join(root, ".gitlab-ci.yml")) or
        case File.ls(workflows) do
          {:ok, names} ->
            Enum.any?(names, fn name ->
              Path.extname(name) in [".yml", ".yaml"] and
                File.regular?(Path.join(workflows, name))
            end)

          _none ->
            false
        end

    if found,
      do: :ok,
      else: problem(:ci, "no CI: write .github/workflows/ci.yml (or .gitlab-ci.yml)")
  end

  defp checklist(root) do
    case File.read(Path.join(root, "CHECKLIST.md")) do
      {:ok, text} ->
        lines = text |> String.split("\n") |> Enum.count(&(String.trim(&1) != ""))

        cond do
          lines == 0 ->
            problem(:checklist, "CHECKLIST.md is empty")

          lines > @max_checklist_lines ->
            problem(
              :checklist,
              "CHECKLIST.md has #{lines} lines; one page is at most #{@max_checklist_lines}"
            )

          true ->
            :ok
        end

      _missing ->
        problem(
          :checklist,
          "CHECKLIST.md is missing: one page with what only the human does " <>
            "(accounts, keys, domain, store, privacy law)"
        )
    end
  end

  defp readme(root) do
    case File.read(Path.join(root, "README.md")) do
      {:ok, text} ->
        if maintenance_section(text) =~ "factory.plan",
          do: :ok,
          else:
            problem(
              :readme,
              "README.md needs a `## Maintenance` section saying how to ask for a change " <>
                "and report a defect with `mix factory.plan`"
            )

      _missing ->
        problem(:readme, "README.md is missing")
    end
  end

  # The body of the `## Maintenance` section, up to the next `## ` heading ("" when absent).
  defp maintenance_section(text) do
    text
    |> String.split("\n")
    |> Enum.drop_while(&(not Regex.match?(~r/^##\s+(Maintenance|Manutenção)\s*$/iu, &1)))
    |> Enum.drop(1)
    |> Enum.take_while(&(not Regex.match?(~r/^##\s/, &1)))
    |> Enum.join("\n")
  end

  # The marks of RELEASED tasks of this project (`projects.path == root`) do not count. Released
  # is `done` (the completion deletes the mark, `Factory.Queue.Worker`; one left from before only
  # lags), or `cancelled` by a replan with at least one substitute (`replanned_from_id`) and every
  # substitute released, recursively: the first substitute inherits the original's work on the
  # main (R-W3), and the reviewer judged it again there. The mark is not deleted for that.
  defp refused(root) do
    case Integration.refused(root) do
      [] ->
        :ok

      codes ->
        all = tasks(root)

        case Enum.reject(codes, &released?(&1, all)) do
          [] ->
            :ok

          held ->
            problem(
              :refused,
              "the main holds work the reviewer refused: " <> Enum.join(held, ", ")
            )
        end
    end
  end

  defp tasks(root) do
    Repo.all(
      from(t in Task,
        join: p in assoc(t, :project),
        where: p.path == ^root,
        select: %{id: t.id, code: t.code, status: t.status, from: t.replanned_from_id}
      )
    )
  end

  defp released?(code, tasks) do
    case Enum.find(tasks, &(&1.code == code)) do
      nil -> false
      task -> released_task?(task, tasks, [])
    end
  end

  defp released_task?(%{status: :done}, _tasks, _seen), do: true

  defp released_task?(%{status: :cancelled, id: id}, tasks, seen) do
    substitutes = Enum.filter(tasks, &(&1.from == id))

    substitutes != [] and id not in seen and
      Enum.all?(substitutes, &released_task?(&1, tasks, [id | seen]))
  end

  defp released_task?(_task, _tasks, _seen), do: false

  defp problem(item, detail), do: %{item: item, detail: detail}

  # --- the source -----------------------------------------------------------------------

  # Relative paths of the source files under `relative`. `File.ls` and not `Path.wildcard`: a
  # Windows path with backslashes is read as escapes by a glob.
  defp source_files(root, relative) do
    case File.ls(Path.join(root, relative)) do
      {:ok, names} -> Enum.flat_map(names, &entry(root, join(relative, &1), &1))
      _error -> []
    end
  end

  defp entry(root, relative, name) do
    full = Path.join(root, relative)

    cond do
      File.dir?(full) ->
        if name in @skipped_dirs or name in @test_dirs,
          do: [],
          else: source_files(root, relative)

      source?(relative, name) and small?(full) ->
        [relative]

      true ->
        []
    end
  end

  defp join("", name), do: name
  defp join(relative, name), do: relative <> "/" <> name

  defp source?(relative, name) do
    Path.extname(name) in @source_extensions and relative not in @test_files and
      not Regex.match?(~r/\.(test|spec)\./, name)
  end

  defp small?(path) do
    case File.stat(path) do
      {:ok, %File.Stat{size: size}} -> size <= @max_source_bytes
      _error -> false
    end
  end

  defp vars_in(path) do
    case File.read(path) do
      {:ok, text} ->
        for regex <- @readers, [_, name] <- Regex.scan(regex, text), do: name

      _error ->
        []
    end
  end
end
