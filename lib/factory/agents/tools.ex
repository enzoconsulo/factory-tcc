defmodule Factory.Agents.Tools do
  @moduledoc """
  Builds the real tool map an agent receives.

  `Factory.Tools.Catalog.for_role/1` decides WHICH tool names each role gets; this module
  only binds each name to the function the loop calls, in the shape `Factory.Agents.Loop`
  expects: `%{"name" => fn args, root -> result end}`.

  The closures capture `root` and the task `areas` at build time. `write`, `edit` and `delete` refuse
  any path outside the task areas (the rule itself lives in `Factory.Tools.Files`). `read`,
  `list` and `search` also read through the tree's links into its dependency store
  (`Factory.Queue.Setup.stores_dir/1` of the tree's parent), never `write` or `edit`.
  `catalog` is read-only and goes to every role, the gates included; `opts[:catalog_log]`
  (`Factory.Tools.CatalogEntry.start_log/0`) records which ids the agent asked for. With
  `opts[:hints]` and lever L3 on, read/write/edit results also carry the contextual hint
  of `Factory.Tools.CatalogHint`.
  `report_result` captures a collector (`Factory.Tools.ReportResult.start_collector/0`)
  instead: the caller reads `ReportResult.reports/1` from the same collector after the loop
  ends, and persists it together with the cycle.

  `run` executes programs, but `Factory.Tools.Guards.check_git/2` refuses `git` (and a shell
  wrapper around it) unless it is read-only (`status`, `diff`, `log`, `show`): a builder
  cannot bypass `Factory.Publishing.Git.commit/3` and its area confinement. The system's own
  commit runs `git` through `Command`, not through this tool, so it is unaffected. This is
  not a full command allowlist: other programs can still be launched. A command that changes the
  installed dependencies (`Factory.Ecosystems.dependency_command?/1`: `npm install`, `npm ci`,
  `mix deps.get`) runs through `Factory.Queue.ManagedInstall` (one per tree, unlinked from the
  dependency store first, with the installer's limit); another installer of `Factory.Ecosystems`
  (`npx playwright install`) runs with the installer's limit; every other one keeps `Command`'s
  default limit (FAB-503.5). An official scaffold (`Factory.Ecosystems.scaffold?/1`: `npx
  create-expo-app`, `mix new`) runs through `Factory.Queue.ManagedScaffold`, in a directory of its
  own, and only the files inside the task `areas` reach the tree; a role other than the builder is
  refused (R-U15).
  `opts[:runner]` is a `(root, program, argv, opts -> Command.run/4 result)` double for tests.
  """

  alias Factory.Catalog.Levers
  alias Factory.Ecosystems
  alias Factory.Queue.ManagedInstall
  alias Factory.Queue.ManagedScaffold
  alias Factory.Queue.Setup
  alias Factory.Tasks.Area
  alias Factory.Tools.Catalog
  alias Factory.Tools.CatalogEntry
  alias Factory.Tools.CatalogHint
  alias Factory.Tools.Command
  alias Factory.Tools.Files
  alias Factory.Tools.Guards
  alias Factory.Tools.Output
  alias Factory.Tools.Refusal
  alias Factory.Tools.ReportResult

  @typedoc "A tool ready for `Factory.Agents.Loop.run(tools: ...)`."
  @type tool :: (map(), Path.t() -> term())

  @doc """
  Builds `%{"name" => tool}` for `role`, confined to `root` and `areas`.

  `collector` is the pid from `Factory.Tools.ReportResult.start_collector/0`. An unknown role
  returns `{:error, :unknown_role}`, never an empty map: an agent with no tools would run
  silently until it hit the turn cap.
  """
  @spec build(String.t(), Path.t(), [Area.t()], pid(), keyword()) ::
          {:ok, %{String.t() => tool()}} | {:error, :unknown_role}
  def build(role, root, areas, collector, opts \\ []) do
    with {:ok, role_tools} <- Catalog.for_role(role) do
      # `run` routes a scaffold by the role (R-U15).
      opts = Keyword.put(opts, :role, role)

      map =
        role_tools
        |> Map.keys()
        |> Map.new(&{&1, build_tool(&1, root, areas, collector, opts) |> hinted(&1, opts)})

      {:ok, map}
    end
  end

  # Lever L3 (FAB-707.23): read/write/edit results carry the contextual catalog hint when
  # `opts[:hints]` (`%{injected: ids, stack: labels}`, optionally `surface:`) is given, the lever is on and the
  # role has the `catalog` tool. Without them the tool is exactly the bound function.
  defp hinted(tool, name, opts) do
    hints = Keyword.get(opts, :hints)
    log = Keyword.get(opts, :catalog_log)

    if name in ~w(read write edit) and is_map(hints) and log != nil and
         Levers.on?(:l3, opts) do
      CatalogHint.wrap(tool, %{
        log: log,
        injected: Map.get(hints, :injected, []),
        stack: Map.get(hints, :stack, []),
        opts: Keyword.take(opts, [:directory]) ++ surface(hints)
      })
    else
      tool
    end
  end

  # The project's surface (FAB-707.37), for the screen rules; absent (the canary), `:web`.
  defp surface(%{surface: surface}), do: [surface: surface]
  defp surface(_hints), do: []

  defp build_tool("read", root, _areas, _collector, _opts) do
    fn args, _root ->
      Files.read(root, fetch(args, "path"),
        offset: fetch(args, "offset"),
        limit: fetch(args, "limit"),
        read_roots: read_roots(root)
      )
    end
  end

  defp build_tool("list", root, _areas, _collector, _opts) do
    fn args, _root ->
      Files.list(root, fetch(args, "pattern", "**/*"), read_roots: read_roots(root))
    end
  end

  defp build_tool("search", root, _areas, _collector, _opts) do
    fn args, _root ->
      opts = [
        pattern: fetch(args, "pattern", "**/*"),
        limit: fetch(args, "limit", 200),
        read_roots: read_roots(root)
      ]

      Files.search(root, fetch(args, "text"), opts)
    end
  end

  defp build_tool("write", root, areas, _collector, _opts) do
    fn args, _root ->
      Files.write(
        root,
        fetch(args, "path"),
        fetch(args, "content", ""),
        areas
      )
    end
  end

  defp build_tool("edit", root, areas, _collector, _opts) do
    fn args, _root ->
      Files.edit(
        root,
        fetch(args, "path"),
        fetch(args, "target"),
        fetch(args, "new", ""),
        areas
      )
    end
  end

  defp build_tool("delete", root, areas, _collector, _opts) do
    fn args, _root -> Files.delete(root, fetch(args, "path"), areas) end
  end

  defp build_tool("catalog", _root, _areas, _collector, opts) do
    log = Keyword.get(opts, :catalog_log)
    catalog_opts = Keyword.take(opts, [:directory])
    fn args, _root -> CatalogEntry.fetch(fetch(args, "id"), log, catalog_opts) end
  end

  defp build_tool("run", root, areas, _collector, opts) do
    battery = Keyword.get(opts, :battery)
    runner = Keyword.get(opts, :runner) || (&Command.run/4)
    scaffold = {Keyword.get(opts, :role), areas}
    execute = fn root, program, argv -> execute(runner, root, program, argv, scaffold) end

    fn args, _root ->
      program = fetch(args, "program")
      argv = fetch(args, "args", [])

      case Guards.check_git(program, argv) do
        :allowed ->
          in_battery(battery, program, argv, execute, root)

        {:refused, _reason, explanation} ->
          {:error, "refused: " <> explanation}
      end
    end
  end

  defp build_tool("report_result", _root, _areas, collector, _opts) do
    fn args, _root -> ReportResult.append(collector, args) end
  end

  # `opts[:battery]` (`%{commands:, enter:, leave:}`, `:worktree` only): a command the verifier
  # also runs takes the project's battery slot for its whole run; any other command does not wait.
  defp in_battery(nil, program, argv, run, root), do: run.(root, program, argv)

  defp in_battery(%{commands: commands} = battery, program, argv, run, root) do
    tokens = split(program) ++ split(argv)

    if Enum.any?(commands, &prefix?(String.split(&1), tokens)) do
      case battery.enter.() do
        :ok ->
          try do
            run.(root, program, argv)
          after
            battery.leave.()
          end

        {:busy, _reason} ->
          {:error, Refusal.message(:battery_busy)}
      end
    else
      run.(root, program, argv)
    end
  end

  defp prefix?(prefix, tokens), do: prefix != [] and List.starts_with?(tokens, prefix)

  defp split(nil), do: []
  defp split(text) when is_binary(text), do: OptionParser.split(text)
  defp split(list) when is_list(list), do: Enum.map(list, &to_string/1)

  defp execute(runner, root, program, argv, {role, areas}) do
    tokens = split(program) ++ split(argv)

    cond do
      Ecosystems.scaffold?(tokens) and role != "builder" ->
        {:error, "refused: only a builder runs a scaffold"}

      Ecosystems.scaffold?(tokens) ->
        root |> ManagedScaffold.run(program, argv, areas, runner: runner) |> for_model()

      Ecosystems.dependency_command?(tokens) ->
        root |> ManagedInstall.run(program, argv, runner: runner) |> for_model()

      true ->
        root |> runner.(program, argv, limit(program, argv)) |> for_model()
    end
  end

  # An installer downloads: the two minutes of a rehearsal would kill it on a slow network and
  # hand the agent the same blocker the approval was meant to remove (FAB-305.4). What is left
  # here is the installer that does not change the dependencies (`npx playwright install`).
  # Every command runs with the tree's tools first on the PATH, as the verifier's criteria do: the
  # builder rehearses with what the verifier runs (R-U16).
  defp limit(program, argv) do
    if Ecosystems.installer?(split(program) ++ split(argv)),
      do: [timeout: Ecosystems.installer_timeout(), activate: true],
      else: [activate: true]
  end

  # Only what goes back to the model is capped; `Command.run/4` itself is untouched.
  defp for_model({:ok, %{stdout: stdout} = result}),
    do: {:ok, %{result | stdout: Output.for_model(stdout)}}

  defp for_model(other), do: other

  # A tree linked to the dependency store has `node_modules/<pkg>` pointing into
  # `<trees>/_deps/...`: reading it there is reading the tree's own packages.
  defp read_roots(root), do: [Setup.stores_dir(Path.dirname(root))]

  defp fetch(args, key, default \\ nil)

  defp fetch(args, key, default) when is_map(args),
    do: Map.get(args, key, default)

  defp fetch(_args, _key, default), do: default
end
