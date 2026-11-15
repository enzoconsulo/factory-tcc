defmodule Factory.Ecosystems do
  @moduledoc """
  Detects a project's language, the command that runs its test suite, its lockfiles and the
  installer a worktree runs when `_management/ci.json` declares no `setup` stage. It is also
  the one source of the installer commands an agent may run by hand (`installers/1`), read by
  `Factory.Provider.ClaudeCLI` to approve them and by `Factory.Agents.Tools` to give them the
  installer's time limit.

  Detection by marker file is a heuristic: a repository may contain several markers (an
  Elixir project with npm assets, a Python API with a Node frontend). The first catalog entry
  that matches wins, and an explicit declaration in `_management/ci.json` always beats the
  guess (see `Factory.Criteria.Suite`). Elixir comes first because this very system is an
  Elixir project with a Phoenix `package.json`.

  Not recognizing a project is not an error: `detect/1` returns `nil` and the mechanical pass
  runs without an implicit criterion.
  """

  @typedoc """
  A recognized ecosystem. `markers` starting with a dot are extensions (`.csproj` matches
  `Api.csproj`); the others are exact file names at the root.

  `lockfiles` are the files whose content fixes the installed dependencies; `setup` is the
  installer a worktree runs when `_management/ci.json` declares no `setup` stage, one
  `{lockfile, command}` per lockfile that has one (the first present at the root wins);
  `share` is what a worktree may take from the main tree instead of installing
  (`Factory.Queue.Setup`): `{:link, dirs}` (one directory link per entry), `{:copy, dirs}`, or
  `:none` (FAB-503.5).

  `installers` are the command prefixes that install what the toolchain needs and that an agent
  may run by hand: the dependencies of the manifest and, for Node, the browser a test runner
  asks for (`npx playwright install chromium`). They are matched token by token, so
  `npx playwright install` never approves `npx playwright test` (FAB-305.4).

  `provision` is what an INSTALLED dependency still asks from the machine, outside the project
  directory (the browsers of a test runner): `{path, command}` pairs, the path relative to the
  place the dependencies live (`node_modules/@playwright/test`). `Factory.Queue.Setup` runs the
  commands once per lockfile, before any agent, when `_management/ci.json` declares no
  `"provision"` list (FAB-503.5).
  """
  @type t :: %{
          id: atom(),
          label: String.t(),
          markers: [String.t()],
          test_command: String.t(),
          lockfiles: [String.t()],
          setup: [{String.t(), String.t()}],
          installers: [String.t()],
          provision: [{String.t(), String.t()}],
          share: {:link | :copy, [String.t()]} | :none
        }

  @catalog [
    %{
      id: :elixir,
      label: "Elixir / Mix",
      markers: ["mix.exs"],
      test_command: "mix test",
      lockfiles: ["mix.lock"],
      setup: [{"mix.lock", "mix deps.get"}],
      installers: ["mix deps.get"],
      provision: [],
      share: {:copy, ["deps", "_build"]}
    },
    %{
      id: :node,
      label: "Node.js / npm",
      markers: ["package.json"],
      test_command: "npm test",
      lockfiles: ["package-lock.json", "pnpm-lock.yaml", "yarn.lock"],
      setup: [
        {"package-lock.json", "npm ci --prefer-offline --no-audit --no-fund"},
        {"pnpm-lock.yaml", "pnpm install --frozen-lockfile"}
      ],
      installers: ["npm install", "npm ci", "npx playwright install"],
      provision: [
        {"node_modules/@playwright/test", "npx playwright install"},
        {"node_modules/playwright", "npx playwright install"}
      ],
      share: {:link, ["node_modules"]}
    },
    %{
      id: :python,
      label: "Python",
      markers: ["pyproject.toml", "requirements.txt", "setup.py"],
      test_command: "pytest",
      lockfiles: ["uv.lock", "poetry.lock"],
      setup: [{"uv.lock", "uv sync"}],
      installers: [],
      provision: [],
      share: :none
    },
    %{
      id: :rust,
      label: "Rust / Cargo",
      markers: ["Cargo.toml"],
      test_command: "cargo test",
      lockfiles: ["Cargo.lock"],
      setup: [],
      installers: [],
      provision: [],
      share: :none
    },
    %{
      id: :go,
      label: "Go",
      markers: ["go.mod"],
      test_command: "go test ./...",
      lockfiles: ["go.sum"],
      setup: [],
      installers: [],
      provision: [],
      share: :none
    },
    %{
      id: :dotnet,
      label: ".NET",
      markers: [".csproj", ".fsproj", ".vbproj", ".sln"],
      test_command: "dotnet test",
      lockfiles: ["packages.lock.json"],
      setup: [],
      installers: [],
      provision: [],
      share: :none
    }
  ]

  @doc "The whole catalog, in detection priority order."
  @spec catalog() :: [t()]
  def catalog, do: @catalog

  @doc "The ecosystem with this id, or `nil`."
  @spec by_id(atom()) :: t() | nil
  def by_id(id), do: Enum.find(@catalog, &(&1.id == id))

  @doc "Every lockfile of the catalog."
  @spec lockfiles() :: [String.t()]
  def lockfiles, do: Enum.flat_map(@catalog, & &1.lockfiles)

  # The same ten minutes `Factory.Queue.Setup` gives the installer of a worktree.
  @installer_timeout_ms 600_000

  @doc "The time limit of an installer, in milliseconds (ten minutes)."
  @spec installer_timeout() :: pos_integer()
  def installer_timeout, do: @installer_timeout_ms

  @doc """
  The installer prefixes of the ecosystem with this id (the atom, or the string a `ci.json`
  declares); `[]` for an ecosystem that is unknown or has none.
  """
  @spec installers(atom() | String.t()) :: [String.t()]
  def installers(id) do
    case Enum.find(@catalog, &(to_string(&1.id) == to_string(id))) do
      %{installers: installers} -> installers
      nil -> []
    end
  end

  @doc """
  Whether the command, as its list of tokens, starts with an installer of any ecosystem, token
  by token: `["npx", "playwright", "install", "chromium"]` does, `["npx", "playwright", "test"]`
  and `["npmx", "ci"]` do not.
  """
  @spec installer?([String.t()]) :: boolean()
  def installer?(tokens) do
    @catalog
    |> Enum.flat_map(& &1.installers)
    |> Enum.any?(&List.starts_with?(tokens, String.split(&1)))
  end

  @doc "Every manifest of the catalog named by its exact file name (the extensions are left out)."
  @spec manifests() :: [String.t()]
  def manifests,
    do: @catalog |> Enum.flat_map(& &1.markers) |> Enum.reject(&String.starts_with?(&1, "."))

  @doc """
  The default installers for the tree at `dir`: for each ecosystem, in catalog order, the first
  `setup` entry whose lockfile is at the root. Each is `%{id:, lockfile:, command:, share:}`.
  """
  @spec setup(Path.t()) :: [
          %{id: atom(), lockfile: String.t(), command: String.t(), share: term()}
        ]
  def setup(dir) do
    Enum.flat_map(@catalog, fn ecosystem ->
      ecosystem.setup
      |> Enum.find(fn {lockfile, _command} -> File.regular?(Path.join(dir, lockfile)) end)
      |> case do
        {lockfile, command} ->
          [%{id: ecosystem.id, lockfile: lockfile, command: command, share: ecosystem.share}]

        nil ->
          []
      end
    end)
  end

  @doc """
  The provision commands for the dependencies installed under `dir`, without repeats: for each
  ecosystem, in catalog order, the command of every `provision` pair whose path exists under
  `dir`. The condition is the installed dependency, not the manifest: no JSON is read, a hoisted
  workspace counts, and the command finds the project's own copy of the tool.
  """
  @spec provision(Path.t()) :: [String.t()]
  def provision(dir) do
    @catalog
    |> Enum.flat_map(& &1.provision)
    |> Enum.filter(fn {path, _command} -> File.exists?(Path.join(dir, path)) end)
    |> Enum.map(fn {_path, command} -> command end)
    |> Enum.uniq()
  end

  @doc """
  Detects the ecosystem from the files at the root. Returns `nil` when nothing is recognized
  or the directory cannot be listed.
  """
  @spec detect(Path.t()) :: t() | nil
  def detect(root) do
    case File.ls(root) do
      {:ok, files} -> Enum.find(@catalog, &has_marker?(&1, files))
      {:error, _reason} -> nil
    end
  end

  defp has_marker?(ecosystem, files) do
    Enum.any?(ecosystem.markers, fn marker ->
      if String.starts_with?(marker, ".") do
        Enum.any?(files, &String.ends_with?(&1, marker))
      else
        marker in files
      end
    end)
  end
end
