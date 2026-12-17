defmodule Factory.Catalog.Selection do
  @moduledoc """
  Decides, in code, WHICH catalog entries go into a dispatch: the agent does not choose, and
  the planner does not either. Three tracks, each with its own ceiling:

    * `for_project/2` - up to 2 entries whose label matches the project's stack. Stable per
      project, so the block built from it is cache-friendly.
    * `for_task/3` - up to 2 more, by glob rules over the task's areas, from a small table in
      code (every rule that matches, in table order). No rule matching means `[]`. A task with
      a screen area takes up to 5: it already spends three on `interface`, `visual-craft` and
      `a11y-wcag`, and `design-system` or any other screen entry would never reach the builder. What a screen
      file is has ONE definition in the system, per the project's surface
      (`screen_path?/2`): it lifts the ceiling, selects the screen entries of the surface
      (FAB-707.38: `interface` and `a11y-wcag` on the web; `interface-mobile`,
      `interface-desktop` or `interface-terminal` off it, with `interface` and `a11y-wcag`
      on mobile and desktop only beside a style sheet or markup file; `visual-craft` on all
      three), decides who gets the
      project's `DESIGN.md` (`Factory.Dispatch`) and which paths meet the interface gate (`Factory.InterfaceGate.screen_paths/1`), so a screen
      task never gets the five slots without the entries, the contract and the gate that go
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
  @screen_area_limit 5
  # The extensions of a screen file, in any directory, in any case and on every surface but
  # `none`. The only list of the system: everyone asks `screen_path?/2`.
  @screen_extensions ~w(.tsx .jsx .css .html .vue .svelte .heex .erb .ejs .hbs .astro .razor
                        .cshtml .scss .sass .less .xaml .axaml .qml)
  # Off the web (FAB-707.37): any code file inside a folder of these names, at any level.
  @screen_folders ~w(screens views ui tui widgets components pages)
  @folder_surfaces [:mobile, :desktop, :terminal]
  @not_code ~w(.md .json .lock)
  # A test file is never a screen file, on any surface, not even by its extension. `__tests__`
  # at any level is Jest's folder (R-U9).
  @test_globs ~w(test/** tests/** __tests__/** **/__tests__/**)
  @test_name ~r/(_test|\.test|\.spec)\.[^.\/]+\z/i
  # Where a command-line entry point lives: executables, `cmd/` mains, `cli/` packages and
  # Python `__main__` modules. Not `*cli*` file names: too many false hits. The `cli-design`
  # rule, and the screen files of a `terminal` project.
  @cli_globs [
    "**/bin/**",
    "bin/**",
    "**/cmd/**",
    "cmd/**",
    "**/cli/**",
    "cli/**",
    "**/__main__.py",
    "__main__.py"
  ]
  @role_limit 2
  @role_prefix "role-"

  # A style sheet or markup file (FAB-707.38): off the web, what `interface`, `a11y-wcag` and
  # `motion-ui` speak to (CSS and HTML). Not the list of screen files: that is the one above.
  @markup_extensions ~w(.css .scss .sass .less .html .vue .svelte .astro)

  # Globs (or `:screen`, a screen file per `screen_path?/2`) -> entry id, and optionally the
  # surfaces the rule holds on (FAB-707.38): `on:` the surfaces where it matches, `with_markup:`
  # those where it matches only when the task has a style sheet or markup file. No condition:
  # every surface. Every rule that matches contributes; the cut is `area_limit/2`.
  @area_rules [
    {:screen, "interface-mobile", on: [:mobile]},
    {:screen, "interface-desktop", on: [:desktop]},
    {:screen, "interface-terminal", on: [:terminal]},
    {:screen, "interface", on: [:web], with_markup: [:mobile, :desktop]},
    {:screen, "visual-craft", on: [:web, :mobile, :desktop]},
    {:screen, "a11y-wcag", on: [:web], with_markup: [:mobile, :desktop]},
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
     ], "seo-conversion", on: [:web]},
    # Build/bundler configs, HTML documents and public assets: where the LCP image, fonts, script
    # loading and cache headers are decided. NOT `*.tsx` or `*.css`: a component or a stylesheet
    # is not where those are decided, and matching them would push `web-performance` into
    # every UI task, ahead of a screen entry that is (the screen ceiling is 5).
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
     ], "web-performance", on: [:web]},
    # Interface motion: the LAST screen rule, so it is the first entry the ceiling of 5 cuts.
    # Components and stylesheets only: an HTML document is not where transitions are written.
    # Off the web, only beside a style sheet or markup file: a `.tsx` of an Expo app is no CSS.
    {["**/*.tsx", "**/*.jsx", "**/*.css"], "motion-ui",
     on: [:web], with_markup: [:mobile, :desktop, :terminal]},
    {[".github/workflows/**", "**/.github/workflows/**"], "ci-github-actions"},
    {@cli_globs, "cli-design"},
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
  `opts[:surface]` is the project's surface, for the screen rules (default `:web`).
  """
  @spec for_task([map() | String.t()], [String.t()], keyword()) :: [String.t()]
  def for_task(areas, already_used, opts \\ []) do
    paths = Enum.map(areas, &path/1)
    surface = surface(opts)

    @area_rules
    |> Enum.filter(fn rule ->
      id = elem(rule, 1)
      id not in already_used and rule_matches?(rule, paths, surface) and active?(id, opts)
    end)
    |> Enum.map(&elem(&1, 1))
    |> Enum.uniq()
    |> Enum.take(area_limit(paths, surface))
  end

  @doc """
  The ceiling of area entries for a task with these `areas` on `surface`: 5 when any area is a
  screen file (`screen_path?/2`), 2 otherwise.
  """
  @spec area_limit([map() | String.t()], atom()) :: pos_integer()
  def area_limit(areas, surface) do
    if areas |> Enum.map(&path/1) |> Enum.any?(&screen_path?(&1, surface)),
      do: @screen_area_limit,
      else: @area_limit
  end

  @doc """
  Whether `path` is a screen file in a project of `surface` (FAB-707.37; the surface is
  `Factory.Conception.surface/1`):

    * on any surface but `:none`, its extension, in any case, is one of the screen extensions
      (`screen_rule/1` lists them), in a subdirectory or at the root (`index.html`, `app.css`);
    * on `:mobile`, `:desktop` and `:terminal`, also any code file inside a folder named
      `screens`, `views`, `ui`, `tui`, `widgets`, `components` or `pages`, at any level;
    * on `:terminal`, also a command-line entry point (the `cli-design` globs);
    * on `:none`, nothing.

  A test file (`test/**`, `tests/**`, any `__tests__/`, `*_test.*`, `*.test.*`, `*.spec.*`)
  never is, and a `.md`, `.json` or `.lock` file is never one by its folder. The one definition: the ceiling
  (`area_limit/2`), the `interface` and `a11y-wcag` rules, the `DESIGN.md` injection
  (`Factory.Dispatch`), the interface gate (`Factory.InterfaceGate.screen_paths/2`) and the
  plan review of an interface phase (`Factory.Planner`) all ask it.
  """
  @spec screen_path?(String.t(), atom()) :: boolean()
  def screen_path?(_path, :none), do: false

  def screen_path?(path, surface) when is_binary(path) do
    not test_path?(path) and
      (String.downcase(Path.extname(path)) in @screen_extensions or
         by_convention?(path, surface))
  end

  @doc """
  What counts as a screen file on `surface`, in one sentence for the planner: the extensions
  and, off the web, the folders and the entry points of `screen_path?/2`.
  """
  @spec screen_rule(atom()) :: String.t()
  def screen_rule(:none), do: "On this surface nothing is a screen file."

  def screen_rule(surface) do
    folders =
      if surface in @folder_surfaces,
        do: ["any code file inside a folder named #{Enum.join(@screen_folders, ", ")}"],
        else: []

    entries =
      if surface == :terminal,
        do: ["a command-line entry point (#{Enum.join(@cli_globs, ", ")})"],
        else: []

    kinds = ["a file with the extension #{Enum.join(@screen_extensions, ", ")}" | folders]

    "On the #{surface} surface a screen file is " <>
      Enum.join(kinds ++ entries, "; or ") <> ". A test file never counts."
  end

  defp by_convention?(path, surface) when surface in @folder_surfaces do
    code_file?(path) and
      (in_screen_folder?(path) or
         (surface == :terminal and any_path_matches?([path], @cli_globs)))
  end

  defp by_convention?(_path, _surface), do: false

  defp code_file?(path) do
    extension = String.downcase(Path.extname(path))
    extension != "" and extension not in @not_code
  end

  defp in_screen_folder?(path) do
    path
    |> Path.split()
    |> Enum.drop(-1)
    |> Enum.any?(&(String.downcase(&1) in @screen_folders))
  end

  defp test_path?(path),
    do: Regex.match?(@test_name, path) or any_path_matches?([path], @test_globs)

  defp surface(opts), do: Keyword.get(opts, :surface, :web)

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
      for rule <- @area_rules,
          rule_matches?(rule, [path], surface(opts)),
          active?(elem(rule, 1), opts),
          do: elem(rule, 1)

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

  defp rule_matches?({globs, _id}, paths, surface), do: globs_match?(globs, paths, surface)

  defp rule_matches?({globs, _id, condition}, paths, surface),
    do: surface_holds?(condition, paths, surface) and globs_match?(globs, paths, surface)

  defp surface_holds?(condition, paths, surface) do
    surface in Keyword.get(condition, :on, []) or
      (surface in Keyword.get(condition, :with_markup, []) and Enum.any?(paths, &markup_path?/1))
  end

  defp markup_path?(path), do: String.downcase(Path.extname(path)) in @markup_extensions

  defp globs_match?(:screen, paths, surface), do: Enum.any?(paths, &screen_path?(&1, surface))
  defp globs_match?(globs, paths, _surface), do: any_path_matches?(paths, globs)

  defp any_path_matches?(paths, globs) when is_list(globs),
    do: Enum.any?(globs, &any_path_matches?(paths, &1))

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
