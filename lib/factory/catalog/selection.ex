defmodule Factory.Catalog.Selection do
  @moduledoc """
  Decides, in code, WHICH catalog entries go into a dispatch: the agent does not choose, and
  the planner does not either. Three tracks, each with its own ceiling:

    * `for_project/2` - up to 2 entries whose label matches the project's stack. Stable per
      project, so the block built from it is cache-friendly.
    * `for_task/3` - up to 2 more, by glob rules over the task's areas, from a small table in
      code (every rule that matches, in table order). No rule matching means `[]`. A task with
      a screen area (`.tsx`, `.jsx`, `.css`, `.html`, `.vue`, `.svelte`) takes up to 4: it
      already spends two on `interface` and `a11y-wcag`, and `design-system` or any other
      screen entry would never reach the builder. What a screen file is has ONE definition
      in the system (`screen_path?/1`): it lifts the ceiling, selects `interface` and
      `a11y-wcag`, decides who gets the project's `DESIGN.md` (`Factory.Dispatch`) and which
      paths meet the interface gate (`Factory.InterfaceGate.screen_paths/1`), so a screen
      task never gets the four slots without the entries, the contract and the gate that go
      with them.
    * `for_role/2` - up to 2 entries labelled `role-<role>` (`role-planner`,
      `role-documenter`), for roles that work on no task of their own. A `role-*` label is
      never a stack: it does not match in `for_project/2` nor in `for_path/3`.

  Pure: it only reads `priv/specialists/` through `Factory.Catalog`.

  A retired entry (`retired: yes`) is never selected, on either track. The filter runs BEFORE
  the cut to 2: cutting first would let a retired entry among the first two hide a valid third.
  """

  require Logger

  alias Factory.Catalog

  @project_limit 2
  @area_limit 2
  @screen_area_limit 4
  # The extensions of a screen file, in any directory and in any case. The only list of the
  # system: everyone asks `screen_path?/1`.
  @screen_extensions ~w(.tsx .jsx .css .html .vue .svelte)
  @role_limit 2
  @role_prefix "role-"

  # Globs (or `:screen`, a screen file per `screen_path?/1`) -> entry id. Every rule that
  # matches contributes; the cut is `area_limit/1`.
  @area_rules [
    {:screen, "interface"},
    {:screen, "a11y-wcag"},
    {["priv/repo/migrations/**", "**/schema*.ex"], "sql-ecto"},
    {["**/migrations/**", "migrations/**", "**/*.sql", "priv/repo/**"], "postgres-performance"},
    {[
       "**/routes/**",
       "routes/**",
       "**/controllers/**",
       "controllers/**",
       "**/api/**",
       "api/**",
       "**/*_controller.ex",
       "**/*controller*.js",
       "**/*controller*.ts"
     ], "api-design"},
    {[
       "**/auth/**",
       "auth/**",
       "**/*session*",
       "**/*upload*",
       "**/plugs/**",
       "plugs/**",
       "**/middleware/**",
       "middleware/**",
       "**/routes/**",
       "routes/**",
       "**/controllers/**",
       "controllers/**",
       "**/api/**",
       "api/**",
       "**/*_controller.ex"
     ], "web-security-owasp"},
    {["**/*.css", "**/tokens/**", "tokens/**", "**/tailwind*", "tailwind*", "*.css"],
     "design-system"},
    # Public pages that are found and that sell: the home page, landing, product and checkout
    # pages, the app router page and layout, sitemap and robots. NARROW on purpose: it is worth a
    # lot on a shop or a sales page and nothing on a component, so never `**/*.tsx`. Each glob
    # also at the root (`**/` does not match an empty directory): `app/layout.tsx` is Next.js
    # without `src/`.
    {[
       "index.html",
       "**/index.html",
       "pages/index.*",
       "**/pages/index.*",
       "app/page.*",
       "**/app/page.*",
       "app/layout.*",
       "**/app/layout.*",
       "landing*/**",
       "**/landing*/**",
       "product*/**",
       "**/product*/**",
       "checkout*/**",
       "**/checkout*/**",
       "sitemap*",
       "**/sitemap*",
       "robots.txt",
       "**/robots.txt"
     ], "seo-conversion"},
    # Build/bundler configs, HTML documents and public assets: where the LCP image, fonts, script
    # loading and cache headers are decided. NOT `*.tsx` or `*.css`: a component or a stylesheet
    # is not where those are decided, and matching them would push `web-performance` into
    # every UI task, ahead of a screen entry that is (the screen ceiling is 4).
    {[
       "**/vite.config.*",
       "vite.config.*",
       "**/next.config.*",
       "next.config.*",
       "**/webpack.config.*",
       "webpack.config.*",
       "**/rollup.config.*",
       "rollup.config.*",
       "**/astro.config.*",
       "astro.config.*",
       "**/nuxt.config.*",
       "nuxt.config.*",
       "**/*.html",
       "*.html",
       "public/**",
       "**/public/**",
       "**/service-worker*",
       "service-worker*",
       "**/sw.js",
       "sw.js"
     ], "web-performance"},
    # Interface motion: the LAST screen rule, so it is the first entry the ceiling of 4 cuts.
    # Components and stylesheets only: an HTML document is not where transitions are written.
    {["**/*.tsx", "**/*.jsx", "**/*.css"], "motion-ui"},
    {[".github/workflows/**", "**/.github/workflows/**"], "ci-github-actions"},
    # Where a command-line entry point lives: executables, `cmd/` mains, `cli/` packages and
    # Python `__main__` modules. Not `*cli*` file names: too many false hits.
    {[
       "**/bin/**",
       "bin/**",
       "**/cmd/**",
       "cmd/**",
       "**/cli/**",
       "cli/**",
       "**/__main__.py",
       "__main__.py"
     ], "cli-design"},
    # Logging is not a stack, so it is selected by the files that hold it: logger, telemetry,
    # OpenTelemetry, instrumentation, tracing and metrics modules.
    {[
       "**/*logger*",
       "*logger*",
       "**/*logging*",
       "*logging*",
       "**/telemetry*",
       "telemetry*",
       "**/otel*",
       "otel*",
       "**/otel/**",
       "otel/**",
       "**/instrumentation*",
       "instrumentation*",
       "**/tracing*",
       "tracing*",
       "**/*metrics*",
       "*metrics*",
       "**/observability/**",
       "observability/**"
     ], "observability-logs"}
  ]

  @doc """
  Up to 2 ids whose labels intersect `stack`, ordered by id. An empty stack yields `[]`. A stack
  label that matches NO entry logs a warning with that label: it is the queue of what is still
  to be written.
  """
  @spec for_project([String.t()], keyword()) :: [String.t()]
  def for_project(stack, opts \\ [])

  def for_project([], _opts), do: []

  def for_project(stack, opts) do
    entries = Catalog.list(opts)
    Enum.each(stack, &warn_gap(&1, entries))

    entries
    |> Enum.filter(&stack_match?(&1, stack))
    |> Enum.reject(&Catalog.retired?/1)
    |> Enum.take(@project_limit)
    |> Enum.map(& &1.id)
  end

  @doc """
  Up to `area_limit/1` ids from the area table: every rule whose glob matches an area, whose id
  is not in `already_used` and whose entry exists and is not retired, in table order, cut after
  the filters. `areas` takes `%{path: ...}` (what `task.areas` carries) or loose strings.
  """
  @spec for_task([map() | String.t()], [String.t()], keyword()) :: [String.t()]
  def for_task(areas, already_used, opts \\ []) do
    paths = Enum.map(areas, &path/1)

    @area_rules
    |> Enum.filter(fn {globs, id} ->
      id not in already_used and rule_matches?(globs, paths) and
        active?(id, opts)
    end)
    |> Enum.map(fn {_globs, id} -> id end)
    |> Enum.uniq()
    |> Enum.take(area_limit(paths))
  end

  @doc """
  The ceiling of area entries for a task with these `areas`: 4 when any area is a screen file
  (`screen_path?/1`), 2 otherwise.
  """
  @spec area_limit([map() | String.t()]) :: pos_integer()
  def area_limit(areas) do
    if areas |> Enum.map(&path/1) |> Enum.any?(&screen_path?/1),
      do: @screen_area_limit,
      else: @area_limit
  end

  @doc """
  Whether `path` is a screen file: its extension, in any case, is `.tsx`, `.jsx`, `.css`,
  `.html`, `.vue` or `.svelte`, in a subdirectory or at the root (`index.html`, `app.css`).
  The one definition: the ceiling (`area_limit/1`), the `interface` and `a11y-wcag` rules,
  the `DESIGN.md` injection (`Factory.Dispatch`) and the interface gate
  (`Factory.InterfaceGate.screen_paths/1`) all ask it.
  """
  @spec screen_path?(String.t()) :: boolean()
  def screen_path?(path) when is_binary(path),
    do: String.downcase(Path.extname(path)) in @screen_extensions

  @doc """
  Up to 2 ids of active entries labelled `role-<role>` (`:planner`, `:documenter`), ordered by
  id. Retired entries are filtered BEFORE the cut.

  With `phase:` (planner only) and a map configured for it, returns instead the ids of that map,
  IN THE MAP'S ORDER, keeping only those that exist, are active and carry the role label, cut
  at 2. A phase with no map keeps the behaviour above.
  """
  @spec for_role(atom() | String.t(), keyword()) :: [String.t()]
  def for_role(role, opts \\ []) do
    label = @role_prefix <> to_string(role)
    entries = Catalog.list(opts)

    case phase_ids(role, opts) do
      nil ->
        entries
        |> Enum.filter(&(label in Catalog.labels(&1)))
        |> Enum.reject(&Catalog.retired?/1)
        |> Enum.take(@role_limit)
        |> Enum.map(& &1.id)

      ids ->
        eligible =
          entries
          |> Enum.filter(&(label in Catalog.labels(&1)))
          |> Enum.reject(&Catalog.retired?/1)
          |> MapSet.new(& &1.id)

        ids
        |> Enum.filter(&MapSet.member?(eligible, &1))
        |> Enum.uniq()
        |> Enum.take(@role_limit)
    end
  end

  # The configured ids for `opts[:phase]` (`config :factory, :planner_entries, %{phase => ids}`;
  # `opts[:planner_entries]` overrides the config, for tests). `nil` = no map for the phase.
  defp phase_ids(:planner, opts) do
    with phase when not is_nil(phase) <- Keyword.get(opts, :phase),
         map when is_map(map) <-
           Keyword.get_lazy(opts, :planner_entries, fn ->
             Application.get_env(:factory, :planner_entries)
           end),
         ids when is_list(ids) <- Map.get(map, phase) do
      ids
    else
      _ -> nil
    end
  end

  defp phase_ids(_role, _opts), do: nil

  @doc """
  The ids of the active entries that apply to ONE file `path` (FAB-707.23, lever L3): every
  rule of the area table whose glob matches the path, then the entries whose labels intersect
  the project's `stack`. Ordered, without repetition. It does not know what was injected: the
  caller filters.
  """
  @spec for_path(String.t(), [String.t()], keyword()) :: [String.t()]
  def for_path(path, stack, opts \\ []) do
    path = String.trim_leading(path, "./")

    by_area =
      for {globs, id} <- @area_rules,
          rule_matches?(globs, [path]),
          active?(id, opts),
          do: id

    by_stack =
      opts
      |> Catalog.list()
      |> Enum.reject(&Catalog.retired?/1)
      |> Enum.filter(&stack_match?(&1, stack))
      |> Enum.map(& &1.id)

    Enum.uniq(by_area ++ by_stack)
  end

  # A `role-*` label never counts as a stack label.
  defp stack_match?(entry, stack) do
    entry
    |> Catalog.labels()
    |> Enum.reject(&String.starts_with?(&1, @role_prefix))
    |> Enum.any?(&(&1 in stack))
  end

  defp active?(id, opts) do
    case Catalog.get(id, opts) do
      nil -> false
      entry -> not Catalog.retired?(entry)
    end
  end

  defp warn_gap(label, entries) do
    unless Enum.any?(entries, &(label in Catalog.labels(&1))) do
      Logger.warning("stack label with no catalog entry: #{inspect(label)}")
    end
  end

  defp path(%{path: path}), do: path
  defp path(path) when is_binary(path), do: path

  defp rule_matches?(:screen, paths), do: Enum.any?(paths, &screen_path?/1)
  defp rule_matches?(globs, paths), do: Enum.any?(globs, &any_path_matches?(paths, &1))

  defp any_path_matches?(paths, glob) do
    regex = compile(glob)
    Enum.any?(paths, &Regex.match?(regex, &1))
  end

  defp compile(glob) do
    body =
      glob
      |> Regex.escape()
      |> String.replace("\\*\\*", ".*")
      |> String.replace("\\*", "[^/]*")

    Regex.compile!("\\A#{body}\\z")
  end
end
