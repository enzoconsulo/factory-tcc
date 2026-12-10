defmodule Factory.Catalog.SelectionTest do
  @moduledoc """
  Selection is pure: it decides which entries go into a dispatch by stack label and by task
  area, at most 2 per track, never a retired one, retired filtered BEFORE the cut.
  """

  use ExUnit.Case, async: true

  import ExUnit.CaptureLog

  alias Factory.Catalog.Selection

  setup do
    directory = Path.join(System.tmp_dir!(), "selection-#{System.unique_integer([:positive])}")
    File.mkdir_p!(directory)
    on_exit(fn -> File.rm_rf(directory) end)
    {:ok, opts: [directory: directory], directory: directory}
  end

  defp put(directory, id, labels, extra \\ "") do
    File.write!(Path.join(directory, "#{id}.md"), """
    ---
    id: #{id}
    labels: #{labels}
    #{extra}
    ---

    body of #{id}
    """)
  end

  describe "for_project/2" do
    test "an empty stack selects nothing", %{opts: opts, directory: directory} do
      put(directory, "a", "react")
      assert Selection.for_project([], opts) == []
    end

    test "picks by label, ordered by id, at most 2", %{opts: opts, directory: directory} do
      put(directory, "c", "react")
      put(directory, "a", "react")
      put(directory, "b", "react")
      put(directory, "z", "elixir")

      assert Selection.for_project(["react"], opts) == ["a", "b"]
    end

    test "a retired entry is filtered BEFORE the cut to 2", %{opts: opts, directory: directory} do
      put(directory, "a", "react", "retired: yes")
      put(directory, "b", "react")
      put(directory, "c", "react")
      put(directory, "d", "react")

      assert Selection.for_project(["react"], opts) == ["b", "c"]
    end

    test "a stack label with no entry logs a warning naming it", %{
      opts: opts,
      directory: directory
    } do
      put(directory, "a", "react")

      log = capture_log(fn -> assert Selection.for_project(["react", "go"], opts) == ["a"] end)

      assert log =~ ~s("go")
      refute log =~ ~s("react")
    end
  end

  describe "for_task/3" do
    test "an interface area selects `interface`, accepting maps and strings", %{
      opts: opts,
      directory: directory
    } do
      put(directory, "interface", "interface")

      assert Selection.for_task([%{path: "assets/App.tsx"}], [], opts) == ["interface"]
      assert Selection.for_task(["priv/static/app.css"], [], opts) == ["interface"]
    end

    test "a .tsx, .css or .html area selects `interface` and `a11y-wcag`", %{
      opts: opts,
      directory: directory
    } do
      put(directory, "interface", "interface")
      put(directory, "a11y-wcag", "a11y")

      assert Selection.for_task(["assets/App.tsx"], [], opts) == ["interface", "a11y-wcag"]
      assert Selection.for_task(["priv/static/app.css"], [], opts) == ["interface", "a11y-wcag"]
      assert Selection.for_task(["public/index.html"], [], opts) == ["interface", "a11y-wcag"]
      assert Selection.for_task(["index.html"], [], opts) == ["interface", "a11y-wcag"]
      assert Selection.for_task(["assets/App.tsx"], ["interface"], opts) == ["a11y-wcag"]
    end

    test "route, controller and API areas select `api-design` and `web-security-owasp`", %{
      opts: opts,
      directory: directory
    } do
      put(directory, "api-design", "api-design")
      put(directory, "web-security-owasp", "owasp")

      both = ["api-design", "web-security-owasp"]

      for path <- [
            "routes/bookings.js",
            "src/routes/bookings.js",
            "app/api/users.ts",
            "lib/web/controllers/page_controller.ex",
            "src/controllers/user.ts"
          ] do
        assert Selection.for_task([path], [], opts) == both, path
      end

      assert Selection.for_task(["lib/web/plugs/auth.ex"], [], opts) == ["web-security-owasp"]
      assert Selection.for_task(["src/auth/login.ts"], [], opts) == ["web-security-owasp"]
      assert Selection.for_task(["src/session.js"], [], opts) == ["web-security-owasp"]
      assert Selection.for_task(["routes/x.js"], ["api-design"], opts) == ["web-security-owasp"]
    end

    test "token and Tailwind areas select `design-system`; plain css adds it after the UI pair",
         %{
           opts: opts,
           directory: directory
         } do
      put(directory, "interface", "interface")
      put(directory, "a11y-wcag", "a11y")
      put(directory, "design-system", "design-system")

      assert Selection.for_task(["src/tokens/colors.json"], [], opts) == ["design-system"]
      assert Selection.for_task(["tailwind.config.js"], [], opts) == ["design-system"]
      # a stylesheet is a screen area: the ceiling is 5, so `design-system` is no longer cut
      assert Selection.for_task(["styles/theme.css"], [], opts) == [
               "interface",
               "a11y-wcag",
               "design-system"
             ]

      assert Selection.for_task(["styles/theme.css"], ["interface"], opts) == [
               "a11y-wcag",
               "design-system"
             ]
    end

    test "migration, SQL and repo areas select `postgres-performance`, after `sql-ecto`", %{
      opts: opts,
      directory: directory
    } do
      put(directory, "sql-ecto", "ecto")
      put(directory, "postgres-performance", "pg")

      both = ["sql-ecto", "postgres-performance"]
      assert Selection.for_task(["priv/repo/migrations/1_x.exs"], [], opts) == both

      for path <- [
            "migrations/001_init.sql",
            "db/migrations/002_idx.sql",
            "db/queries.sql",
            "priv/repo/seeds.exs"
          ] do
        assert Selection.for_task([path], [], opts) == ["postgres-performance"], path
      end

      assert Selection.for_task(["priv/repo/migrations/1_x.exs"], ["sql-ecto"], opts) ==
               ["postgres-performance"]

      assert Selection.for_task(["src/index.js"], [], opts) == []
    end

    test "build configs, HTML and public assets select `web-performance`, never taking the UI vagas",
         %{
           opts: opts,
           directory: directory
         } do
      put(directory, "interface", "interface")
      put(directory, "a11y-wcag", "a11y")
      put(directory, "web-performance", "perf")

      for path <- [
            "vite.config.ts",
            "web/next.config.mjs",
            "webpack.config.js",
            "public/app.js",
            "src/public/hero.jpg",
            "sw.js",
            "web/service-worker.js"
          ] do
        assert Selection.for_task([path], [], opts) == ["web-performance"], path
      end

      # a root `index.html` is a page like any other: `**/` does not match an empty directory
      assert Selection.for_task(["index.html"], [], opts) ==
               ["interface", "a11y-wcag", "web-performance"]

      assert Selection.for_task(["pages/home.html"], [], opts) ==
               ["interface", "a11y-wcag", "web-performance"]

      # a UI task keeps `interface` and `a11y-wcag`: the performance entry does not match them
      assert Selection.for_task(["src/App.tsx"], [], opts) == ["interface", "a11y-wcag"]
      assert Selection.for_task(["src/app.css"], [], opts) == ["interface", "a11y-wcag"]
      assert Selection.for_task(["src/index.js"], [], opts) == []
    end

    test "command-line entry points select `cli-design`", %{opts: opts, directory: directory} do
      put(directory, "cli-design", "cli")

      for path <- [
            "bin/tool",
            "src/bin/tool.js",
            "cmd/tool/main.go",
            "pkg/cli/root.go",
            "tool/__main__.py"
          ] do
        assert Selection.for_task([path], [], opts) == ["cli-design"], path
      end

      assert Selection.for_task(["src/cli.js"], [], opts) == []
      assert Selection.for_task(["src/binary.js"], [], opts) == []
      assert Selection.for_task(["lib/main.py"], [], opts) == []
    end

    test "workflow files select `ci-github-actions`", %{opts: opts, directory: directory} do
      put(directory, "ci-github-actions", "ci")

      for path <- [".github/workflows/ci.yml", "tools/.github/workflows/deploy.yaml"] do
        assert Selection.for_task([path], [], opts) == ["ci-github-actions"], path
      end

      assert Selection.for_task([".github/dependabot.yml"], [], opts) == []
      assert Selection.for_task(["docs/workflows/ci.yml"], [], opts) == []
    end

    test "logger, telemetry, tracing and metrics files select `observability-logs`", %{
      opts: opts,
      directory: directory
    } do
      put(directory, "observability-logs", "obs")

      for path <- [
            "src/logger.js",
            "logger.js",
            "lib/request_logging.ex",
            "src/telemetry.ts",
            "lib/otel/setup.ex",
            "otel.js",
            "src/instrumentation.ts",
            "src/tracing.js",
            "src/metrics.js",
            "app/observability/index.js"
          ] do
        assert Selection.for_task([path], [], opts) == ["observability-logs"], path
      end

      assert Selection.for_task(["src/server.js"], [], opts) == []
    end

    test "a migration area selects `sql-ecto`", %{opts: opts, directory: directory} do
      put(directory, "sql-ecto", "ecto")
      assert Selection.for_task(["priv/repo/migrations/1_x.exs"], [], opts) == ["sql-ecto"]
    end

    test "no matching area, an entry already used, a missing or retired entry: nil", %{
      opts: opts,
      directory: directory
    } do
      put(directory, "interface", "interface")
      put(directory, "sql-ecto", "ecto", "retired: yes")

      assert Selection.for_task(["lib/a.ex"], [], opts) == []
      assert Selection.for_task(["a.tsx"], ["interface"], opts) == []
      assert Selection.for_task(["priv/repo/migrations/1_x.exs"], [], opts) == []
      assert Selection.for_task(["a.tsx"], [], directory: directory <> "-missing") == []
    end
  end

  describe "two slots per area" do
    test "returns both ids when two rules match, in table order, cut at 2", %{
      opts: opts,
      directory: directory
    } do
      put(directory, "interface", "interface")
      put(directory, "sql-ecto", "ecto")

      areas = ["priv/repo/migrations/1_x.exs", "assets/App.tsx"]
      assert Selection.for_task(areas, [], opts) == ["interface", "sql-ecto"]
      assert Selection.for_task(areas, ["interface"], opts) == ["sql-ecto"]
    end
  end

  describe "screen tasks take up to four area entries (FAB-707.29)" do
    setup %{directory: directory} do
      for {id, label} <- [
            {"interface", "interface"},
            {"a11y-wcag", "a11y"},
            {"sql-ecto", "ecto"},
            {"postgres-performance", "pg"},
            {"api-design", "api-design"},
            {"web-security-owasp", "owasp"},
            {"design-system", "design-system"},
            {"web-performance", "perf"}
          ] do
        put(directory, id, label)
      end

      :ok
    end

    test "a page and a token stylesheet get interface, a11y-wcag and design-system, in order",
         %{opts: opts} do
      assert Selection.for_task(["src/pages/Cart.tsx", "src/styles/tokens.css"], [], opts) == [
               "interface",
               "a11y-wcag",
               "design-system"
             ]
    end

    test "a screen task is cut at 5, in table order", %{opts: opts} do
      areas = [
        "src/pages/Cart.tsx",
        "src/styles/tokens.css",
        "routes/cart.js",
        "priv/repo/migrations/1_x.exs"
      ]

      assert Selection.for_task(areas, [], opts) ==
               ["interface", "a11y-wcag", "sql-ecto", "postgres-performance", "api-design"]
    end

    test "every screen glob lifts the ceiling, even one no rule of its own matches", %{opts: opts} do
      for screen <- [
            "src/Cart.jsx",
            "src/Cart.vue",
            "src/Cart.svelte",
            "web/cart.html",
            "cart.html"
          ] do
        areas = [screen, "priv/repo/migrations/1_x.exs", "routes/cart.js"]
        assert length(Selection.for_task(areas, [], opts)) == 5, screen
      end
    end

    test "a task with no screen area stays cut at 2", %{opts: opts} do
      areas = ["priv/repo/migrations/1_x.exs", "routes/cart.js"]
      assert Selection.for_task(areas, [], opts) == ["sql-ecto", "postgres-performance"]
    end
  end

  describe "the screen rules match every extension the ceiling counts (FAB-707.33)" do
    setup %{directory: directory} do
      for {id, label} <- [
            {"interface", "interface"},
            {"a11y-wcag", "a11y"},
            {"sql-ecto", "ecto"},
            {"postgres-performance", "pg"},
            {"design-system", "design-system"},
            {"web-performance", "perf"}
          ] do
        put(directory, id, label)
      end

      :ok
    end

    test "a Vue, Svelte or JSX file alone gets interface and a11y-wcag, in order", %{opts: opts} do
      for screen <- ["src/App.vue", "src/routes/+page.svelte", "src/pages/Cart.jsx"] do
        assert Selection.for_task([screen], [], opts) == ["interface", "a11y-wcag"], screen
        assert Selection.area_limit([screen], :web) == 5, screen
      end
    end

    test "a page and a token stylesheet keep today's selection", %{opts: opts} do
      assert Selection.for_task(["src/pages/Cart.tsx", "src/styles/tokens.css"], [], opts) == [
               "interface",
               "a11y-wcag",
               "design-system"
             ]
    end

    test "a migration is untouched, ceiling 2", %{opts: opts} do
      areas = ["priv/repo/migrations/x.exs"]
      assert Selection.for_task(areas, [], opts) == ["sql-ecto", "postgres-performance"]
      assert Selection.area_limit(areas, :web) == 2
    end

    test "a screen file at the root (html, css) gets the screen entries and the ceiling",
         %{opts: opts} do
      assert Selection.for_task(["index.html"], [], opts) ==
               ["interface", "a11y-wcag", "web-performance"]

      assert Selection.for_task(["styles.css"], [], opts) ==
               ["interface", "a11y-wcag", "design-system"]

      assert Selection.area_limit(["styles.css"], :web) == 5
    end
  end

  # `motion-ui` is the LAST screen rule: the first one the ceiling of 5 cuts.
  describe "motion-ui, the last screen rule (FAB-707.30)" do
    setup %{directory: directory} do
      for {id, label} <- [
            {"interface", "interface"},
            {"a11y-wcag", "a11y"},
            {"design-system", "design-system"},
            {"web-performance", "perf"},
            {"api-design", "api-design"},
            {"web-security-owasp", "owasp"},
            {"motion-ui", "motion-ui"}
          ] do
        put(directory, id, label)
      end

      :ok
    end

    test "a component gets interface, a11y-wcag and motion-ui; with tokens, design-system first",
         %{opts: opts} do
      assert Selection.for_task(["src/components/Menu.tsx"], [], opts) ==
               ["interface", "a11y-wcag", "motion-ui"]

      assert Selection.for_task(["src/components/Menu.tsx", "src/styles/tokens.css"], [], opts) ==
               ["interface", "a11y-wcag", "design-system", "motion-ui"]
    end

    test "it is the first entry the ceiling of 5 cuts", %{opts: opts} do
      areas = ["src/components/Menu.tsx", "src/styles/tokens.css", "index.html", "routes/x.js"]

      assert Selection.for_task(areas, [], opts) ==
               ["interface", "a11y-wcag", "api-design", "web-security-owasp", "design-system"]
    end

    test "jsx and css match too; html alone does not", %{opts: opts} do
      assert "motion-ui" in Selection.for_task(["src/Menu.jsx"], [], opts)
      assert "motion-ui" in Selection.for_task(["src/styles/menu.css"], [], opts)
      refute "motion-ui" in Selection.for_task(["web/menu.html"], [], opts)
    end

    test "the shipped catalog selects it the same way" do
      assert Selection.for_task(["src/components/Menu.tsx"], []) ==
               ["interface", "visual-craft", "a11y-wcag", "motion-ui"]

      assert Selection.for_task(["src/components/Menu.tsx", "src/styles/tokens.css"], []) ==
               ["interface", "visual-craft", "a11y-wcag", "design-system", "motion-ui"]
    end
  end

  # `seo-conversion` is a NARROW rule, after `design-system` and before `motion-ui`: public pages
  # that have to be found and to sell, never every component.
  describe "seo-conversion, the narrow public-page rule (FAB-707.32)" do
    test "a product page gets the screen entries, seo-conversion and motion-ui" do
      assert Selection.for_task(["src/app/product/[id]/page.tsx"], []) ==
               ["interface", "visual-craft", "a11y-wcag", "seo-conversion", "motion-ui"]

      assert Selection.for_path("src/app/product/[id]/page.tsx", []) ==
               ["interface", "visual-craft", "a11y-wcag", "seo-conversion", "motion-ui"]
    end

    test "a component that is not a public page does not get it" do
      refute "seo-conversion" in Selection.for_task(["src/components/Sidebar.tsx"], [])
      refute "seo-conversion" in Selection.for_task(["src/lib/cart.ts"], [])
      refute "seo-conversion" in Selection.for_task(["web/menu.html"], [])
    end

    test "home, landing, checkout, the app router page and layout, sitemap and robots get it" do
      for path <- [
            "index.html",
            "public/index.html",
            "src/pages/index.tsx",
            "src/app/page.tsx",
            "app/layout.tsx",
            "src/landing/Hero.tsx",
            "src/app/checkout/page.tsx",
            "products/bowl.html",
            "public/sitemap.xml",
            "app/sitemap.ts",
            "robots.txt",
            "public/robots.txt"
          ] do
        assert "seo-conversion" in Selection.for_task([path], []), path
      end
    end

    test "after design-system: with tokens on a product page, the ceiling of 5 cuts motion-ui" do
      assert Selection.for_task(["src/app/product/[id]/page.tsx", "src/styles/tokens.css"], []) ==
               ["interface", "visual-craft", "a11y-wcag", "design-system", "seo-conversion"]
    end
  end

  describe "for_role/2" do
    test "returns up to 2 active ids labelled role-<role>, ordered by id", %{
      opts: opts,
      directory: directory
    } do
      put(directory, "c-plan", "role-planner")
      put(directory, "a-plan", "role-planner")
      put(directory, "b-plan", "role-planner")
      put(directory, "doc", "role-documenter")

      assert Selection.for_role(:planner, opts) == ["a-plan", "b-plan"]
      assert Selection.for_role(:documenter, opts) == ["doc"]
      assert Selection.for_role(:builder, opts) == []
    end

    test "a retired entry is filtered BEFORE the cut to 2", %{opts: opts, directory: directory} do
      put(directory, "a", "role-planner", "retired: yes")
      put(directory, "b", "role-planner")
      put(directory, "c", "role-planner")
      put(directory, "d", "role-planner")

      assert Selection.for_role(:planner, opts) == ["b", "c"]
    end

    test "with a phase map: map order, only existing/active/labelled ids, cut at 2", %{
      opts: opts,
      directory: directory
    } do
      put(directory, "a", "role-planner")
      put(directory, "b", "role-planner")
      put(directory, "c", "role-planner")
      put(directory, "retired", "role-planner", "retired: yes")
      put(directory, "unlabelled", "react")

      map = %{plan: ["c", "ghost", "retired", "unlabelled", "a", "b"], replan: ["b", "a"]}
      opts = [phase: :plan, planner_entries: map] ++ opts

      assert Selection.for_role(:planner, opts) == ["c", "a"]
      assert Selection.for_role(:planner, Keyword.put(opts, :phase, :replan)) == ["b", "a"]
    end

    test "a phase with no map, or no map at all, keeps the by-id behaviour", %{
      opts: opts,
      directory: directory
    } do
      put(directory, "a", "role-planner")
      put(directory, "b", "role-planner")
      put(directory, "c", "role-planner")

      map = %{plan: ["c"]}

      assert Selection.for_role(:planner, [phase: :replan, planner_entries: map] ++ opts) == [
               "a",
               "b"
             ]

      assert Selection.for_role(:planner, [phase: :plan, planner_entries: nil] ++ opts) == [
               "a",
               "b"
             ]

      assert Selection.for_role(:planner, [planner_entries: map] ++ opts) == ["a", "b"]
    end

    test "a role-* label never matches as a stack", %{opts: opts, directory: directory} do
      put(directory, "p", "role-planner")
      put(directory, "r", "react, role-planner")

      assert Selection.for_project(["role-planner"], opts) == []
      assert Selection.for_project(["react"], opts) == ["r"]
      assert Selection.for_path("src/x.js", ["role-planner"], opts) == []
    end
  end

  # The shipped catalog (no `directory:`): the labels of the lot-4B entries really select them.
  describe "the shipped catalog (FAB-707.17, lot 4B)" do
    test "a pandas or notebook stack selects `data-analysis`" do
      assert Selection.for_project(["python", "pandas"]) == ["data-analysis"]
      assert Selection.for_project(["jupyter", "python"]) == ["data-analysis"]
      assert Selection.for_project(["python"]) == []
    end

    test "a deck stack selects `deck-design` beside `python-pptx`" do
      assert Selection.for_project(["python", "python-pptx"]) == ["deck-design", "python-pptx"]
      assert Selection.for_project(["pptx"]) == ["deck-design"]
    end

    test "`market-feasibility` is a planner entry, never a stack one" do
      assert "market-feasibility" in Selection.for_role(:planner)
      refute "market-feasibility" in Selection.for_project(["role-planner", "market"])

      # fitted into a phase by the map, as the :conception phase will do
      assert Selection.for_role(:planner,
               phase: :conception,
               planner_entries: %{conception: ["market-feasibility", "user-personas"]}
             ) == ["market-feasibility", "user-personas"]
    end
  end

  describe "the real catalog's role-builder entries (FAB-707.31)" do
    test "the builder gets legacy-change-safety and smallest-change; verifier and reviewer do not" do
      assert Selection.for_role(:builder) == ["legacy-change-safety", "smallest-change"]

      for role <- [:verifier, :reviewer] do
        refute "smallest-change" in Selection.for_role(role)
        refute "legacy-change-safety" in Selection.for_role(role)
      end
    end
  end

  describe "one definition of a screen file (FAB-707.36)" do
    test "screen_path?/2 on the web: screen sources in a subdirectory, at the root, in any case" do
      for path <- ~w(src/a.tsx a.css index.html x/y.vue x.svelte x.jsx A.HTML x.astro) do
        assert Selection.screen_path?(path, :web), path
      end

      for path <- ~w(lib/a.ex a.md src/server/routes.ts README) do
        refute Selection.screen_path?(path, :web), path
      end
    end

    # Another concept, with its own list: the source files `Factory.Delivery` scans for
    # environment variables, not the screen files.
    @other_concepts ["lib/factory/delivery.ex"]
    @owner "lib/factory/catalog/selection.ex"
    @literal_list ~r/(?:~w[(\[]|\[)[^\])]*?(?:\.tsx[^\])]*\.svelte|\.svelte[^\])]*\.tsx)/s

    test "no other module of lib/factory declares its own list of screen files" do
      files = Path.wildcard("lib/factory/**/*.ex") -- [@owner | @other_concepts]
      assert files != []

      for file <- files do
        refute Regex.match?(@literal_list, Factory.Source.code_only(file)),
               "#{file} declares a list with .tsx and .svelte; read Selection.screen_path?/2"
      end

      assert Regex.match?(@literal_list, Factory.Source.code_only(@owner))
    end
  end

  # FAB-707.37 (R-U3): what a screen file is depends on the project's surface.
  @all [:web, :mobile, :desktop, :terminal]
  @native [:mobile, :desktop, :terminal]
  @surface_table [
    {"lib/app_web/live/home.html.heex", @all},
    {"src/styles/app.scss", @all},
    {"Views/Main.xaml", @all},
    {"internal/ui/list.go", @native},
    {"app/screens/home.py", @native},
    {"cmd/tool/main.go", [:terminal]},
    {"internal/ui/list_test.go", []},
    {"internal/ui/README.md", []},
    {"app/screens/strings.json", []},
    {"lib/a.ex", []},
    {"README.md", []},
    {"src/hooks/useBooks.test.tsx", []},
    {"e2e/smoke.spec.ts", []},
    {"test/ui/home_test.exs", []},
    {"__tests__/helpers/renderWithProviders.tsx", []},
    {"src/components/__tests__/Button.tsx", []},
    {"src/components/Button.tsx", @all}
  ]

  describe "a screen file per surface (FAB-707.37)" do
    test "every path answers per surface, and nothing is a screen in `none`" do
      for {path, surfaces} <- @surface_table, surface <- [:none | @all] do
        assert Selection.screen_path?(path, surface) == surface in surfaces,
               "#{path} on #{surface}"
      end
    end

    test "a task of test files only is not a screen task; with its component it is" do
      tests = ["src/hooks/useBooks.test.tsx", "e2e/smoke.spec.ts"]
      assert Selection.area_limit(tests, :web) == 2
      refute "interface" in Selection.for_task(tests, [])

      assert Selection.area_limit(["src/Button.tsx", "src/Button.test.tsx"], :web) == 5
    end

    test "the screen rules follow the surface given to for_task/3" do
      assert Selection.area_limit(["internal/ui/list.go"], :terminal) == 5
      assert Selection.area_limit(["internal/ui/list.go"], :web) == 2

      assert "interface-terminal" in Selection.for_task(["internal/ui/list.go"], [],
               surface: :terminal
             )

      refute "interface-terminal" in Selection.for_task(["internal/ui/list.go"], [],
               surface: :web
             )
    end

    test "the rule the planner is told names the extensions and, off the web, the folders" do
      assert Selection.screen_rule(:web) =~ ".heex"
      refute Selection.screen_rule(:web) =~ "screens"
      assert Selection.screen_rule(:mobile) =~ "screens"
      refute Selection.screen_rule(:mobile) =~ "cmd/**"
      assert Selection.screen_rule(:terminal) =~ "cmd/**"
    end
  end

  # FAB-707.38 (R-U5): the screen entries follow the surface. Shipped catalog.
  @screen_entries ~w(interface visual-craft a11y-wcag motion-ui interface-mobile interface-desktop interface-terminal)
  @surface_cases [
    {:web, "src/components/Menu.tsx", ["interface", "visual-craft", "a11y-wcag", "motion-ui"]},
    {:mobile, "src/screens/home.tsx", ["interface-mobile", "visual-craft"]},
    {:mobile, "web/styles/app.css",
     ["interface-mobile", "interface", "visual-craft", "a11y-wcag"]},
    {:desktop, "Views/Main.xaml", ["interface-desktop", "visual-craft"]},
    {:terminal, "internal/ui/list.go", ["interface-terminal"]},
    {:terminal, "cmd/tool/main.go", ["interface-terminal"]},
    {:mobile, "src/screens/product/detail.tsx", ["interface-mobile", "visual-craft"]},
    {:none, "src/components/Menu.tsx", []},
    {:none, "web/styles/app.css", []}
  ]

  defp screen_entries(ids), do: Enum.filter(ids, &(&1 in @screen_entries))

  describe "the screen entries follow the product's surface (FAB-707.38)" do
    test "each surface gets its own screen entries, in order" do
      wrong =
        for {surface, path, expected} <- @surface_cases,
            got = screen_entries(Selection.for_task([path], [], surface: surface)),
            got != expected,
            do: {surface, path, got}

      assert wrong == []
    end

    test "one line per case of the card" do
      task = &Selection.for_task([&1], [], surface: &2)

      assert task.("src/screens/home.tsx", :mobile) == ["interface-mobile", "visual-craft"]

      assert Enum.take(task.("web/styles/app.css", :mobile), 4) ==
               ["interface-mobile", "interface", "visual-craft", "a11y-wcag"]

      assert task.("Views/Main.xaml", :desktop) == ["interface-desktop", "visual-craft"]
      assert task.("internal/ui/list.go", :terminal) == ["interface-terminal"]
      assert task.("cmd/tool/main.go", :terminal) == ["interface-terminal", "cli-design"]
      refute "seo-conversion" in task.("src/screens/product/detail.tsx", :mobile)
      assert "seo-conversion" in task.("src/app/product/[id]/page.tsx", :web)
      assert screen_entries(task.("src/components/Menu.tsx", :none)) == []
    end

    test "web-performance only on the web" do
      assert "web-performance" in Selection.for_task(["vite.config.ts"], [], surface: :web)
      refute "web-performance" in Selection.for_task(["vite.config.ts"], [], surface: :mobile)
    end

    test "the web gives the same answer with surface: :web as with no surface" do
      for areas <- [
            ["src/components/Menu.tsx"],
            ["src/components/Menu.tsx", "src/styles/tokens.css"],
            ["src/components/Menu.tsx", "src/styles/tokens.css", "index.html"],
            ["src/app/product/[id]/page.tsx"],
            ["src/app/product/[id]/page.tsx", "src/styles/tokens.css"],
            ["index.html"],
            ["styles.css"],
            ["web/menu.html"],
            ["src/pages/Cart.tsx", "src/styles/tokens.css", "routes/cart.js"]
          ] do
        assert Selection.for_task(areas, [], surface: :web) == Selection.for_task(areas, []),
               inspect(areas)
      end
    end

    # for_path/3 has no ceiling: the cut of 5 in for_task/3 only drops the tail.
    test "for_path/3 gives the same screen entries as for_task/3, on every surface" do
      for {surface, path, _expected} <- @surface_cases do
        by_task = screen_entries(Selection.for_task([path], [], surface: surface))
        by_path = screen_entries(Selection.for_path(path, [], surface: surface))
        assert Enum.take(by_path, length(by_task)) == by_task, "#{path} on #{surface}"
      end
    end
  end
end
