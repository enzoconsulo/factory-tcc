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
  `:none` (FAB-503.5). `install_dirs` is what the installer WRITES in the tree, shared or not
  (`[".venv"]` for Python, `[]` for a `:toolchain` ecosystem): what a dead install leaves behind
  and `Factory.Queue.ManagedInstall` removes before the next one; it holds every `share`
  directory (FAB-503.5). `env` is `{dir, command}` when an installer of the ecosystem installs
  into an environment of the tree that must exist before it (`.venv`, created by `uv venv --seed`:
  `--seed` so that `pip` is in it), `nil` otherwise (R-U16).

  `installers` are the command prefixes that install what the toolchain needs and that an agent
  may run by hand: the dependencies of the manifest and, for Node, the browser a test runner
  asks for (`npx playwright install chromium`). They are matched token by token, so
  `npx playwright install` never approves `npx playwright test` (FAB-305.4).

  `scaffolds` are the official generators of a new project of the stack (`npx create-expo-app`,
  `mix new`, `cargo init`), matched token by token like `installers`. Approved to a builder with
  the installers (`Factory.Provider.ClaudeCLI`), they never run in the tree:
  `Factory.Queue.ManagedScaffold` runs them in an empty directory of their own and copies into the
  tree only the files inside the task's areas (R-U15).

  `mutators` are the command prefixes that CHANGE the installed dependencies, approved to an
  agent or not (`npm install`, `npm uninstall`, `mix deps.clean`, `uv add`), matched token by
  token like `installers`: `dependency_command?/1` is the ROUTE of an agent's command (through
  `Factory.Queue.ManagedInstall`), `installer?/1` stays its APPROVAL and its limit. An installer
  that leaves the dependencies alone (`npx playwright install`) is not a mutator. `deps` says how
  the dependencies live: `:managed` (an installer writes them in the tree: `installers`, `setup`
  and `mutators` are never empty) or `:toolchain` (the build or the test downloads them: Rust,
  Go, .NET) (FAB-503.5). A one-token mutator (`yarn`) is the bare program, alone or with flags
  only: `yarn --immutable` installs, `yarn test` does not.

  `lock_check` is `{manifest, installer}` when the factory can tell that the manifest DECLARES
  dependencies (`missing_lock/2`, only Node's `package.json` today), `nil` otherwise: what it
  cannot read it never refuses (FAB-407.16).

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
          scaffolds: [String.t()],
          provision: [{String.t(), String.t()}],
          share: {:link | :copy, [String.t()]} | :none,
          install_dirs: [String.t()],
          env: {String.t(), String.t()} | nil,
          mutators: [String.t()],
          deps: :managed | :toolchain,
          lock_check: {String.t(), String.t()} | nil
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
      scaffolds: ["mix new", "mix phx.new"],
      provision: [],
      share: {:copy, ["deps", "_build"]},
      install_dirs: ["deps", "_build"],
      env: nil,
      mutators: [
        "mix deps.get",
        "mix deps.update",
        "mix deps.clean",
        "mix deps.unlock"
      ],
      deps: :managed,
      lock_check: nil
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
      scaffolds: [
        "npm create",
        "npm init",
        "npx create-expo-app",
        "npx create-next-app",
        "npx create-vite"
      ],
      provision: [
        {"node_modules/@playwright/test", "npx playwright install"},
        {"node_modules/playwright", "npx playwright install"}
      ],
      share: {:link, ["node_modules"]},
      install_dirs: ["node_modules"],
      env: nil,
      mutators: [
        "npm install",
        "npm i",
        "npm ci",
        "npm add",
        "npm remove",
        "npm rm",
        "npm uninstall",
        "npm update",
        "npm up",
        "npm upgrade",
        "npm dedupe",
        "npm prune",
        "npm rebuild",
        "npm link",
        "npm unlink",
        "pnpm install",
        "pnpm i",
        "pnpm add",
        "pnpm remove",
        "pnpm rm",
        "pnpm uninstall",
        "pnpm update",
        "pnpm up",
        "pnpm upgrade",
        "pnpm dedupe",
        "pnpm prune",
        "pnpm rebuild",
        "pnpm link",
        "pnpm unlink",
        "yarn",
        "yarn install",
        "yarn add",
        "yarn remove",
        "yarn upgrade",
        "yarn up",
        "yarn dedupe",
        "yarn rebuild",
        "yarn link",
        "yarn unlink"
      ],
      deps: :managed,
      lock_check: {"package.json", "npm install"}
    },
    %{
      id: :python,
      label: "Python",
      markers: ["pyproject.toml", "requirements.txt", "setup.py"],
      test_command: "pytest",
      lockfiles: ["uv.lock", "poetry.lock"],
      setup: [{"uv.lock", "uv sync"}],
      installers: [
        "uv sync",
        "uv lock",
        "uv add",
        "uv venv",
        "uv pip install",
        "pip install",
        "python -m pip install"
      ],
      scaffolds: ["uv init"],
      provision: [],
      share: :none,
      install_dirs: [".venv"],
      env: {".venv", "uv venv --seed"},
      mutators: [
        "uv sync",
        "uv lock",
        "uv add",
        "uv remove",
        "uv venv",
        "uv pip install",
        "pip install",
        "pip uninstall",
        "python -m pip install",
        "python -m pip uninstall",
        "poetry install",
        "poetry add",
        "poetry remove",
        "poetry update"
      ],
      deps: :managed,
      lock_check: nil
    },
    %{
      id: :rust,
      label: "Rust / Cargo",
      markers: ["Cargo.toml"],
      test_command: "cargo test",
      lockfiles: ["Cargo.lock"],
      setup: [],
      installers: [],
      scaffolds: ["cargo new", "cargo init"],
      provision: [],
      share: :none,
      install_dirs: [],
      env: nil,
      mutators: [
        "cargo add",
        "cargo remove",
        "cargo update",
        "cargo fetch"
      ],
      deps: :toolchain,
      lock_check: nil
    },
    %{
      id: :go,
      label: "Go",
      markers: ["go.mod"],
      test_command: "go test ./...",
      lockfiles: ["go.sum"],
      setup: [],
      installers: [],
      scaffolds: ["go mod init"],
      provision: [],
      share: :none,
      install_dirs: [],
      env: nil,
      mutators: [
        "go get",
        "go mod tidy",
        "go mod download"
      ],
      deps: :toolchain,
      lock_check: nil
    },
    %{
      id: :dotnet,
      label: ".NET",
      markers: [".csproj", ".fsproj", ".vbproj", ".sln"],
      test_command: "dotnet test",
      lockfiles: ["packages.lock.json"],
      setup: [],
      installers: [],
      scaffolds: ["dotnet new"],
      provision: [],
      share: :none,
      install_dirs: [],
      env: nil,
      mutators: [
        "dotnet restore",
        "dotnet add"
      ],
      deps: :toolchain,
      lock_check: nil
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

  @installer_timeout_ms 600_000

  @doc """
  The time limit of an installer, in milliseconds: `config :factory, :installer_timeout_ms`
  (ten minutes by default). The one limit of the installer a worktree runs
  (`Factory.Queue.Setup`) and of the one an agent asks for (`Factory.Queue.ManagedInstall`,
  `Factory.Agents.Tools`); the operator raises it for a heavy stack (torch, Rust).
  """
  @spec installer_timeout() :: pos_integer()
  def installer_timeout,
    do: Application.get_env(:factory, :installer_timeout_ms, @installer_timeout_ms)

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
  The scaffold prefixes of the ecosystem with this id (the atom or the string a `ci.json`
  declares), `[]` for an unknown one; without an id, every scaffold of the catalog (R-U15).
  """
  @spec scaffolds() :: [String.t()]
  def scaffolds, do: Enum.flat_map(@catalog, & &1.scaffolds)

  @spec scaffolds(atom() | String.t()) :: [String.t()]
  def scaffolds(id) do
    case Enum.find(@catalog, &(to_string(&1.id) == to_string(id))) do
      %{scaffolds: scaffolds} -> scaffolds
      nil -> []
    end
  end

  @doc """
  Whether the command, as its list of tokens, starts with a scaffold of any ecosystem, token by
  token: `["npx", "create-expo-app", "."]` does, `["npx", "expo", "start"]` does not (R-U15).
  """
  @spec scaffold?([String.t()]) :: boolean()
  def scaffold?(tokens), do: for_scaffold(tokens) != nil

  @doc "The ecosystem whose `scaffolds` the command starts with, or `nil`."
  @spec for_scaffold([String.t()]) :: t() | nil
  def for_scaffold(tokens) do
    Enum.find(@catalog, fn ecosystem ->
      Enum.any?(ecosystem.scaffolds, &List.starts_with?(tokens, String.split(&1)))
    end)
  end

  @doc """
  The id of the ecosystem a program belongs to: the first, in catalog order, with an installer
  or a test command whose first token is that program (`"uv"`, `"pytest"` → `:python`);
  `nil` for a program no ecosystem names.
  """
  @spec of_program(String.t() | nil) :: atom() | nil
  def of_program(program) do
    Enum.find_value(@catalog, fn ecosystem ->
      commands = [ecosystem.test_command | ecosystem.installers]
      if Enum.any?(commands, &(first_token(&1) == program)), do: ecosystem.id
    end)
  end

  defp first_token(command), do: command |> String.split() |> List.first()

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

  @doc """
  Whether the command, as its list of tokens, changes the installed dependencies: it starts with
  a `mutators` prefix of any ecosystem, token by token. `["npm", "i", "foo"]` and
  `["mix", "deps.get"]` do; `["npm", "test"]`, `["npx", "playwright", "install"]` (an installer
  that leaves `node_modules` alone) and `["npmx", "ci"]` do not.
  """
  @spec dependency_command?([String.t()]) :: boolean()
  def dependency_command?(tokens), do: for_command(tokens) != nil

  @doc "The ecosystem whose `mutators` the command starts with, or `nil`."
  @spec for_command([String.t()]) :: t() | nil
  def for_command(tokens) do
    Enum.find(@catalog, fn ecosystem ->
      Enum.any?(ecosystem.mutators, &mutates?(tokens, String.split(&1)))
    end)
  end

  # Flags that make an installer write outside the tree's environment (R-U16).
  @env_escapes ~w(--system --user --target -t --prefix --root --break-system-packages)
  # In the `pip` forms only: `uv venv --python 3.12` picks the interpreter of the tree's own.
  @pip_env_escapes ~w(--python -p)

  @doc """
  Whether a command of an ecosystem with an `env` carries a flag that installs outside that
  environment (`uv pip install --system x`, `pip install --user x`, `pip install -t d x`);
  `uv venv --python 3.12` and `npm install --prefix x` do not (R-U16).
  """
  @spec escapes_env?([String.t()]) :: boolean()
  def escapes_env?(tokens), do: env_escape(tokens) != nil

  @doc "The flag that makes `escapes_env?/1` true (`\"--system\"`), or `nil`."
  @spec env_escape([String.t()]) :: String.t() | nil
  def env_escape(tokens) do
    case for_command(tokens) do
      %{env: {_dir, _create}} ->
        flags = if "pip" in tokens, do: @env_escapes ++ @pip_env_escapes, else: @env_escapes

        Enum.find(flags, fn flag ->
          Enum.any?(tokens, &(&1 == flag or String.starts_with?(&1, flag <> "=")))
        end)

      _no_env ->
        nil
    end
  end

  @doc """
  The `mutators` of each ecosystem that no `installers` prefix of the same ecosystem approves,
  token by token, as `{id, phrase}`: what an agent can never run (`{:python, "poetry add"}`,
  `{:node, "npm i"}`), read by the plan review (FAB-305.9).
  """
  @spec unapproved_mutators() :: [{atom(), String.t()}]
  def unapproved_mutators do
    for %{id: id, installers: installers, mutators: mutators} <- @catalog,
        mutator <- mutators,
        not Enum.any?(installers, &List.starts_with?(String.split(mutator), String.split(&1))),
        do: {id, mutator}
  end

  # A one-token prefix would swallow every subcommand of the program (`yarn test`): it stands
  # for the bare program, followed by flags only.
  defp mutates?([program | rest], [program]), do: Enum.all?(rest, &String.starts_with?(&1, "-"))
  defp mutates?(tokens, prefix), do: List.starts_with?(tokens, prefix)

  @doc """
  The `{manifest, installer}` of the first `:managed` ecosystem whose `lock_check` manifest is
  among `changed_paths` (relative to `tree`), DECLARES dependencies, and has none of the
  ecosystem's lockfiles in `tree`; `nil` otherwise. The builder's commit is refused with the
  installer to run, so the lockfile is part of the task that declared the dependencies
  (FAB-407.16): without it every worktree after it fails by environment. A manifest without
  dependencies, unreadable or of an ecosystem with no `lock_check`, is never a refusal.
  """
  @spec missing_lock(Path.t(), [String.t()]) :: {String.t(), String.t()} | nil
  def missing_lock(tree, changed_paths) do
    Enum.find_value(@catalog, fn
      %{deps: :managed, lock_check: {manifest, installer}} = ecosystem ->
        if manifest in changed_paths and declares?(ecosystem.id, Path.join(tree, manifest)) and
             not Enum.any?(ecosystem.lockfiles, &File.regular?(Path.join(tree, &1))),
           do: {manifest, installer}

      _cannot_tell ->
        nil
    end)
  end

  defp declares?(:node, file) do
    with {:ok, text} <- File.read(file),
         {:ok, %{} = manifest} <- Jason.decode(text) do
      Enum.any?(
        ["dependencies", "devDependencies"],
        &match?(%{} = deps when map_size(deps) > 0, manifest[&1])
      )
    else
      _unreadable -> false
    end
  end

  defp declares?(_id, _file), do: false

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
