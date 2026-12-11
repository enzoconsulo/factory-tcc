defmodule Factory.Foundation do
  @moduledoc """
  The registry of the foundation proof (FAB-506.2): for each ecosystem of
  `Factory.Ecosystems.catalog/0`, the SHEET the battery of `test/factory/foundation/` reads, and
  the list of the scenarios of that battery.

  The proof runs with no model (the scripted fake provider), real git and the test database,
  through the factory's own road (`Factory.Queue.Worker` in `:worktree`, `Factory.Queue.Workspace`,
  `Factory.Queue.Setup`, `Factory.Queue.ManagedInstall`, the agent's tools, the planner, the
  board). Every scenario test is GENERATED from this registry: an ecosystem whose sheet says a
  scenario applies gets one test of that scenario, and the entry rule
  (`test/factory/foundation/entry_rule_test.exs`) refuses an ecosystem, a stack label or a catalog
  entry that points to an ecosystem with no sheet.

  A sheet is data only: the manifest and the lockfile of an example project, how a dependency is
  made locally with no network, the files the installer double writes, the program whose presence
  in the PATH lets a scenario use the real toolchain (`toolchain?/1`), and, for each scenario that
  does not apply, the reason. The degree of a cell (`degree/2`) is `:real` when the scenario uses
  the real toolchain on this machine, `:double` when the installer is a double, or
  `{:na, reason}`.

  `mix factory.foundation` runs only the battery and prints the table ecosystem x scenario.
  """

  alias Factory.Ecosystems

  @typedoc "A scenario of the battery."
  @type scenario :: :p1 | :p2 | :p3 | :p4 | :p5 | :p6 | :p7 | :p8 | :p9 | :p10

  @typedoc "The degree of one cell of the table."
  @type degree :: :real | :double | {:na, String.t()}

  @typedoc """
  The sheet of one ecosystem. `scope: :ecosystem` scenarios run once per ecosystem that lists them
  in `applies`; `:agnostic` ones run once for the whole factory and do not depend on a sheet.
  """
  @type sheet :: %{
          id: atom(),
          deps: :managed | :toolchain,
          program: String.t() | nil,
          applies: [scenario()],
          real: [scenario()],
          not_applicable: %{scenario() => String.t()},
          manifest: {String.t(), String.t()} | nil,
          smaller_manifest: String.t() | nil,
          lockfile: {String.t(), String.t()} | nil,
          installer: [String.t()],
          frozen: [String.t()],
          deps_dir: String.t() | nil,
          local_dependency: String.t(),
          double: %{String.t() => String.t()},
          tool: String.t() | nil
        }

  # The scenarios of the battery: the file that holds each one and its scope.
  @scenarios [
    p1: %{title: "foundation without a lockfile", file: "p1_lockfile_test.exs", scope: :ecosystem},
    p2: %{title: "slow installer", file: "p2_slow_installer_test.exs", scope: :ecosystem},
    p3: %{title: "installer in a linked tree", file: "p3_linked_tree_test.exs", scope: :ecosystem},
    p4: %{title: "store changed from outside", file: "p4_store_seal_test.exs", scope: :ecosystem},
    p5: %{
      title: "wrong-shaped _management file",
      file: "p5_management_shape_test.exs",
      scope: :agnostic
    },
    p6: %{title: "replanning a substitute", file: "p6_replan_test.exs", scope: :agnostic},
    p7: %{title: "environment block", file: "p7_environment_test.exs", scope: :agnostic},
    p8: %{title: "formatter-clean writes", file: "p8_formatter_test.exs", scope: :agnostic},
    p9: %{title: "suite in a new tree", file: "p9_new_tree_test.exs", scope: :ecosystem},
    p10: %{title: "foundation brake", file: "p10_foundation_only_test.exs", scope: :agnostic}
  ]

  @toolchain_reason "deps: :toolchain — the build or the test downloads the dependencies; " <>
                      "no installer, no lockfile to commit, no store"

  @node_manifest ~s({"name": "x", "version": "1.0.0", "dependencies": ) <>
                   ~s({"pkg-a": "file:../pkgs/pkg-a-1.0.0.tgz", ) <>
                   ~s("pkg-b": "file:../pkgs/pkg-b-1.0.0.tgz"}}\n)

  @sheets [
    %{
      id: :elixir,
      deps: :managed,
      program: "mix",
      applies: [:p1, :p2, :p3, :p9],
      real: [],
      not_applicable: %{
        p4: "share: {:copy, _} — the tree copies the main's deps, there is no store to seal"
      },
      manifest:
        {"mix.exs",
         "defmodule X.MixProject do\n  use Mix.Project\n\n  def project,\n" <>
           "    do: [app: :x, version: \"0.1.0\", deps: [{:dep_a, path: \"../dep_a\"}]]\nend\n"},
      smaller_manifest:
        "defmodule X.MixProject do\n  use Mix.Project\n\n  def project,\n" <>
          "    do: [app: :x, version: \"0.1.0\", deps: []]\nend\n",
      lockfile: {"mix.lock", "%{\n  \"dep_b\": {:hex, :dep_b, \"1.0.0\"},\n}\n"},
      installer: ["mix", "deps.get"],
      frozen: ["mix", "deps.get", "--check-locked"],
      deps_dir: "deps",
      local_dependency:
        "a dependency by `path:` (no network); `mix deps.get` keeps path dependencies out of " <>
          "mix.lock, so the installer is a double that writes the lockfile and `deps/`",
      double: %{
        "deps/dep_a/mix.exs" => "defmodule DepA.MixProject do\nend\n",
        "deps/dep_b/mix.exs" => "defmodule DepB.MixProject do\nend\n",
        "deps/tool/cli.js" => "console.log('tool ok')\n"
      },
      tool: "deps/tool/cli.js"
    },
    %{
      id: :node,
      deps: :managed,
      program: "npm",
      applies: [:p1, :p2, :p3, :p4, :p9],
      real: [:p3, :p9],
      not_applicable: %{},
      manifest: {"package.json", @node_manifest},
      smaller_manifest:
        ~s({"name": "x", "version": "1.0.0", "dependencies": ) <>
          ~s({"pkg-a": "file:../pkgs/pkg-a-1.0.0.tgz"}}\n),
      lockfile: {"package-lock.json", ~s({"lockfileVersion": 3}\n)},
      installer: ["npm", "install", "--offline", "--no-audit", "--no-fund"],
      frozen: ["npm", "ci", "--offline", "--no-audit", "--no-fund"],
      deps_dir: "node_modules",
      local_dependency:
        "two packages with a `bin` (pkg-a, pkg-b, and pkg-c to add), packed by `npm pack` " <>
          "inside the test and installed with `npm --offline` from `file:` tarballs",
      double: %{
        "node_modules/pkg-a/package.json" => ~s({"name": "pkg-a", "version": "1.0.0"}\n),
        "node_modules/pkg-b/package.json" => ~s({"name": "pkg-b", "version": "1.0.0"}\n),
        "node_modules/.bin/pkg-a" => "#!/bin/sh\n",
        "node_modules/.bin/pkg-a.cmd" => "@echo off\n",
        "node_modules/.package-lock.json" => "{}\n",
        "node_modules/tool/cli.js" => "console.log('tool ok')\n"
      },
      tool: "node_modules/tool/cli.js"
    },
    %{
      id: :python,
      deps: :managed,
      program: "uv",
      applies: [:p1, :p2, :p9],
      real: [],
      not_applicable: %{
        p3: "share: :none — a tree installs its own environment, nothing is linked or copied",
        p4: "share: :none — there is no store to seal"
      },
      manifest:
        {"pyproject.toml",
         ~s([project]\nname = "x"\nversion = "0.1.0"\ndependencies = ["dep-a"]\n\n) <>
           ~s([tool.uv.sources]\ndep-a = { path = "../dep_a" }\n)},
      smaller_manifest: ~s([project]\nname = "x"\nversion = "0.1.0"\ndependencies = []\n),
      lockfile: {"uv.lock", "version = 1\n"},
      installer: ["uv", "lock"],
      frozen: ["uv", "sync", "--frozen"],
      deps_dir: ".venv",
      local_dependency:
        "a local package by path (`[tool.uv.sources]`); locking it builds it, and the build " <>
          "backend comes from the network, so the installer is a double",
      double: %{
        ".venv/pyvenv.cfg" => "home = x\n",
        ".venv/lib/dep_a/__init__.py" => "\n",
        ".venv/tool/cli.js" => "console.log('tool ok')\n"
      },
      tool: ".venv/tool/cli.js"
    }
  ]

  @toolchain_ids [:rust, :go, :dotnet]

  # A stack label or a catalog label and the ecosystem it builds on. A label absent here and from
  # `@no_ecosystem` fails the entry rule: it has to be placed.
  @label_ecosystems %{
    "node" => :node,
    "node-test" => :node,
    "react" => :node,
    "react-native" => :node,
    "expo" => :node,
    "typescript" => :node,
    "vite" => :node,
    "fastify" => :node,
    "zod" => :node,
    "playwright" => :node,
    "elixir" => :elixir,
    "phoenix" => :elixir,
    "liveview" => :elixir,
    "python" => :python,
    "uv" => :python,
    "pandas" => :python,
    "pytest" => :python,
    "fastapi" => :python,
    "python-pptx" => :python,
    "python-docx" => :python,
    "ecto" => :elixir,
    "jupyter" => :python,
    "pptx" => :python,
    "go" => :go,
    "rust" => :rust
  }

  # Labels that build on no ecosystem of the catalog: a database, a container, a text format, a
  # role, a cross-cutting practice (accessibility, security, design, logs, CI).
  @no_ecosystem ~w(
    sqlite postgres postgres-performance docker markdown
    a11y api-design ci-github-actions cli design-system interface interface-desktop interface-mobile
    interface-terminal motion-ui observability-logs owasp
    role-builder role-planner security seo-conversion visual-craft web-performance
  )

  @doc "The scenarios of the battery, in table order, with their title, file and scope."
  @spec scenarios() :: keyword(%{title: String.t(), file: String.t(), scope: atom()})
  def scenarios, do: @scenarios

  @doc "The ids of the scenarios of the battery, in table order."
  @spec scenario_ids() :: [scenario()]
  def scenario_ids, do: Keyword.keys(@scenarios)

  @doc "The scenarios that run once per ecosystem (`scope: :ecosystem`)."
  @spec ecosystem_scenarios() :: [scenario()]
  def ecosystem_scenarios, do: for({id, %{scope: :ecosystem}} <- @scenarios, do: id)

  @doc "The scenarios that run once for the whole factory (`scope: :agnostic`)."
  @spec agnostic_scenarios() :: [scenario()]
  def agnostic_scenarios, do: for({id, %{scope: :agnostic}} <- @scenarios, do: id)

  @doc """
  Every sheet, in the order of `Factory.Ecosystems.catalog/0`. An ecosystem of `deps: :toolchain`
  has a sheet with every ecosystem scenario not applicable, with the reason.
  """
  @spec sheets() :: [sheet()]
  def sheets do
    managed = Map.new(@sheets, &{&1.id, &1})

    Enum.flat_map(Ecosystems.catalog(), fn ecosystem ->
      cond do
        sheet = managed[ecosystem.id] -> [sheet]
        ecosystem.id in @toolchain_ids -> [toolchain_sheet(ecosystem.id)]
        true -> []
      end
    end)
  end

  defp toolchain_sheet(id) do
    %{
      id: id,
      deps: :toolchain,
      program: nil,
      applies: [],
      real: [],
      not_applicable: Map.new(ecosystem_scenarios(), &{&1, @toolchain_reason}),
      manifest: nil,
      smaller_manifest: nil,
      lockfile: nil,
      installer: [],
      frozen: [],
      deps_dir: nil,
      local_dependency: "none: the toolchain fetches the dependencies itself",
      double: %{},
      tool: nil
    }
  end

  @doc "The sheet of the ecosystem `id`, or `nil`."
  @spec sheet(atom()) :: sheet() | nil
  def sheet(id), do: Enum.find(sheets(), &(&1.id == id))

  @doc "The sheet of the ecosystem `id`; raises when it has none."
  @spec sheet!(atom()) :: sheet()
  def sheet!(id), do: sheet(id) || raise(ArgumentError, "no foundation sheet for #{inspect(id)}")

  @doc "The sheets to which the ecosystem scenario `scenario` applies."
  @spec applicable(scenario()) :: [sheet()]
  def applicable(scenario), do: Enum.filter(sheets(), &(scenario in &1.applies))

  @doc "Is the program of the sheet's toolchain in the PATH?"
  @spec toolchain?(sheet()) :: boolean()
  def toolchain?(%{program: nil}), do: false
  def toolchain?(%{program: program}), do: System.find_executable(program) != nil

  @doc """
  The degree of the cell `{sheet, scenario}` on this machine: `{:na, reason}` when the scenario
  does not apply, `:real` when it uses the real toolchain and the toolchain is in the PATH, else
  `:double`. An agnostic scenario is `:double` for every sheet (it runs once, with doubles).
  """
  @spec degree(sheet(), scenario()) :: degree()
  def degree(sheet, scenario) do
    cond do
      scenario in agnostic_scenarios() ->
        :double

      scenario not in sheet.applies ->
        {:na, Map.get(sheet.not_applicable, scenario, "not listed")}

      scenario in sheet.real and toolchain?(sheet) ->
        :real

      true ->
        :double
    end
  end

  @doc "The ecosystem a stack or catalog label builds on: `{:ok, id}`, `:none` or `:unknown`."
  @spec ecosystem_of(String.t()) :: {:ok, atom()} | :none | :unknown
  def ecosystem_of(label) do
    cond do
      id = @label_ecosystems[label] -> {:ok, id}
      label in @no_ecosystem -> :none
      true -> :unknown
    end
  end

  @doc "The sentence the entry rule fails with for an ecosystem (or label) with no sheet."
  @spec missing_sheet(atom() | String.t()) :: String.t()
  def missing_sheet(id),
    do:
      "add a foundation sheet for #{id} (lib/factory/foundation.ex) and run mix factory.foundation"
end
