defmodule Factory.Queue.Setup do
  @moduledoc """
  The dependencies of a worktree (a task's tree or the integration bench): installed when the
  tree is born and again only when its lockfiles change (FAB-503.5).

  **What installs.** The `setup` stage of `_management/ci.json` when the project declares one;
  otherwise the default installer of each ecosystem whose lockfile is at the root of the tree
  (`Factory.Ecosystems.setup/1`: `npm ci`, `pnpm install --frozen-lockfile`, `uv sync`,
  `mix deps.get`). Each command has a 10 minute limit; a failure only warns (the builder can
  run the installer itself), and the next dispatch tries again.

  **When.** `refresh/4` computes a fingerprint of the commands and of the lockfiles of the tree
  and compares it with the one kept on git's side of the worktree
  (`git rev-parse --git-path factory-setup`, never in the tree itself): the same fingerprint is
  nothing to do; a different one (a new tree, a rebase that brought a new lockfile, a lot whose
  top carries one) installs again, and the fingerprint is written only after a success.

  **Sharing instead of installing**, when it is safe (`config :factory, :worktree_share_deps`,
  default `true`; option `:share`): the setup is the DEFAULT one, the work (`:touched`, the
  task's areas or the paths a lot changed) touches no manifest nor lockfile, and the lockfiles
  of the main tree are the very same. Then:

    * Node: `node_modules` of the worktree is a real directory with one directory link
      (`mklink /J` on Windows, a symlink elsewhere) per entry of the main's `node_modules`,
      EXCEPT `.cache` and `.vite`, which each worktree keeps its own (the battery and the
      rehearsals write there, and the battery slot does not serialise a stray `vite`); the
      loose files of `node_modules` are copied. Deleting the worktree deletes the links, never
      what they point to.
    * Elixir: `deps` and `_build` of the main are COPIED (never shared: compiling writes there).
    * Python (`uv`): nothing to share, `uv sync` runs (its cache already hardlinks).

  The work that owns a manifest or a lockfile installs its own. Before installing in a tree
  whose `node_modules` holds links, the links are removed, so an installer that empties
  `node_modules` never reaches the main's.

  Options: `:touched` (paths, or `:unknown`, which counts as owning the manifest), `:share`,
  `:runner` (a `(tree, program, args -> Command.run/4 result)` double; the default runs the
  command through `Factory.Tools.Command`).
  """

  require Logger

  alias Factory.Ecosystems
  alias Factory.Publishing.Git
  alias Factory.Tasks.AreaPath
  alias Factory.Tools.Command

  @timeout_ms 600_000
  @state_file "factory-setup"
  # Written by the battery and the rehearsals: never shared with the main.
  @private_dirs [".cache", ".vite"]

  @type outcome :: :none | :fresh | :installed | :shared | :failed

  @doc """
  Brings the dependencies of `tree` up to date with its lockfiles (see the moduledoc). `root` is
  the project's main tree (where `ci.json` is read and the dependencies to share live), `code`
  names the tree in the logs. Returns what it did; never raises for a failed install.
  """
  @spec refresh(Path.t(), Path.t(), String.t(), keyword()) :: outcome()
  def refresh(root, tree, code, opts \\ []) do
    case steps(root, tree) do
      {_kind, []} ->
        :none

      {kind, steps} ->
        fingerprint = fingerprint(tree, steps)

        if stored(tree) == fingerprint,
          do: :fresh,
          else: renew(kind, steps, fingerprint, root, tree, code, opts)
    end
  end

  # The declared stage, or the defaults of the ecosystems present in the tree.
  defp steps(root, tree) do
    case declared(root) do
      {:ok, command} -> {:declared, [%{id: :declared, command: command, share: :none}]}
      :none -> {:default, Ecosystems.setup(tree)}
    end
  end

  defp declared(root) do
    with {:ok, text} <- File.read(Path.join(root, "_management/ci.json")),
         {:ok, %{"stages" => stages}} when is_list(stages) <- Jason.decode(text),
         %{"command" => command} when is_binary(command) <-
           Enum.find(stages, &match?(%{"name" => "setup"}, &1)),
         true <- String.trim(command) != "" do
      {:ok, command}
    else
      _not_declared -> :none
    end
  end

  defp renew(kind, steps, fingerprint, root, tree, code, opts) do
    shareable? =
      kind == :default and share?(opts) and not owner?(Keyword.get(opts, :touched, :unknown)) and
        lock_digest(root) == lock_digest(tree)

    runner = Keyword.get(opts, :runner) || (&default_runner/3)
    results = Enum.map(steps, &step(&1, shareable?, root, tree, code, runner))

    if :failed in results do
      :failed
    else
      store(tree, fingerprint)
      if Enum.all?(results, &(&1 == :shared)), do: :shared, else: :installed
    end
  end

  defp share?(opts) do
    case Keyword.get(opts, :share) do
      nil -> Application.get_env(:factory, :worktree_share_deps, true) != false
      value -> value != false
    end
  end

  defp step(%{share: {mode, [first | _] = dirs}} = step, true, root, tree, code, runner) do
    with true <- File.dir?(Path.join(root, first)),
         :ok <- share(mode, dirs, root, tree) do
      Logger.info("setup: #{code} takes #{Enum.join(dirs, ", ")} from the main (#{mode})")
      :shared
    else
      false ->
        install(step, tree, code, runner)

      {:error, reason} ->
        Logger.warning("setup: #{code} could not share the dependencies: #{inspect(reason)}")
        install(step, tree, code, runner)
    end
  end

  defp step(step, _shareable?, _root, tree, code, runner), do: install(step, tree, code, runner)

  defp install(%{command: command} = step, tree, code, runner) do
    unlink(step, tree)

    with [program | args] <- String.split(command, " ", trim: true),
         {:ok, %{code: 0}} <- runner.(tree, program, args) do
      :installed
    else
      other ->
        Logger.warning("setup: setup of #{code} failed (#{command}): #{inspect(other)}")
        :failed
    end
  end

  defp default_runner(tree, program, args),
    do: Command.run(tree, program, args, timeout: @timeout_ms)

  # An installer that empties `node_modules` must not walk into the main's through a link.
  defp unlink(%{share: {:link, dirs}}, tree) do
    for dir <- dirs, target = Path.join(tree, dir), links?(target), do: _ = File.rm_rf(target)
    :ok
  end

  defp unlink(_step, _tree), do: :ok

  defp links?(dir) do
    case File.ls(dir) do
      {:ok, names} -> Enum.any?(names, &link?(Path.join(dir, &1)))
      {:error, _} -> false
    end
  end

  defp link?(path), do: match?({:ok, %File.Stat{type: :symlink}}, File.lstat(path))

  defp share(:copy, dirs, root, tree) do
    Enum.reduce_while(dirs, :ok, fn dir, :ok ->
      source = Path.join(root, dir)
      target = Path.join(tree, dir)

      with true <- File.dir?(source),
           _ = File.rm_rf(target),
           {:error, reason, file} <- File.cp_r(source, target) do
        {:halt, {:error, {reason, file}}}
      else
        _copied_or_absent -> {:cont, :ok}
      end
    end)
  end

  defp share(:link, dirs, root, tree) do
    Enum.reduce_while(dirs, :ok, fn dir, :ok ->
      case link_entries(Path.join(root, dir), Path.join(tree, dir), tree) do
        :ok -> {:cont, :ok}
        error -> {:halt, error}
      end
    end)
  end

  defp link_entries(source, target, tree) do
    _ = File.rm_rf(target)

    with :ok <- File.mkdir_p(target),
         {:ok, names} <- File.ls(source) do
      {dirs, files} =
        names
        |> Enum.reject(&(&1 in @private_dirs))
        |> Enum.split_with(&File.dir?(Path.join(source, &1)))

      Enum.each(files, &File.cp(Path.join(source, &1), Path.join(target, &1)))
      link_all(Enum.map(dirs, &{Path.join(target, &1), Path.join(source, &1)}), tree)
    end
  end

  defp link_all([], _tree), do: :ok

  defp link_all(pairs, tree) do
    case :os.type() do
      {:win32, _} -> junctions(pairs, tree)
      _ -> symlinks(pairs)
    end
  end

  defp symlinks(pairs) do
    Enum.reduce_while(pairs, :ok, fn {link, target}, :ok ->
      case File.ln_s(target, link) do
        :ok -> {:cont, :ok}
        {:error, reason} -> {:halt, {:error, {reason, link}}}
      end
    end)
  end

  # One `cmd` for every junction (hundreds of entries would be hundreds of processes).
  defp junctions(pairs, tree) do
    script = Command.temp_path("factory-link", ".cmd")

    lines =
      for {link, target} <- pairs,
          do: ~s(mklink /J "#{windows(link)}" "#{windows(target)}" >nul || exit /b 1)

    File.write!(
      script,
      Enum.join(["@echo off", "chcp 65001 >nul" | lines] ++ ["exit /b 0"], "\r\n")
    )

    try do
      case Command.run(tree, script, [], timeout: @timeout_ms) do
        {:ok, %{code: 0}} -> :ok
        other -> {:error, {:mklink, other}}
      end
    after
      File.rm(script)
    end
  end

  defp windows(path), do: path |> Path.expand() |> String.replace("/", "\\")

  # A path or area that covers a manifest or a lockfile: the work may change the dependencies.
  # `:unknown` (the areas were not given) is treated as owning them.
  defp owner?(:unknown), do: true

  defp owner?(paths) when is_list(paths) do
    names =
      Enum.uniq(
        Ecosystems.manifests() ++
          Ecosystems.lockfiles() ++
          Map.keys(Git.lockfiles()) ++ Enum.concat(Map.values(Git.lockfiles()))
      )

    Enum.any?(paths, fn path ->
      String.trim(path) in ["", ".", "./", "/"] or Path.basename(path) in names or
        Enum.any?(names, &AreaPath.covers?(path, &1))
    end)
  end

  @doc """
  The hash of the lockfiles at the root of `dir` (every lockfile of `Factory.Ecosystems`, by name
  and content, line endings normalised). Two trees with the same value have the same dependencies.
  """
  @spec lock_digest(Path.t()) :: String.t()
  def lock_digest(dir) do
    Ecosystems.lockfiles()
    |> Enum.uniq()
    |> Enum.sort()
    |> Enum.flat_map(fn name ->
      case File.read(Path.join(dir, name)) do
        # A checkout may turn line endings (autocrlf): the same lockfile, the same digest.
        {:ok, content} -> [name, 0, String.replace(content, "\r\n", "\n"), 0]
        {:error, _} -> []
      end
    end)
    |> sha256()
  end

  defp fingerprint(tree, steps),
    do: sha256([Enum.map_join(steps, "\n", & &1.command), 0, lock_digest(tree)])

  defp sha256(iodata), do: :sha256 |> :crypto.hash(iodata) |> Base.encode16(case: :lower)

  defp stored(tree) do
    with {:ok, file} <- state_file(tree),
         {:ok, content} <- File.read(file) do
      String.trim(content)
    else
      _ -> nil
    end
  end

  defp store(tree, fingerprint) do
    with {:ok, file} <- state_file(tree),
         :ok <- File.write(file, fingerprint) do
      :ok
    else
      other ->
        Logger.warning("setup: could not keep the fingerprint of #{tree}: #{inspect(other)}")
    end
  end

  defp state_file(tree) do
    case Command.run(tree, "git", ["rev-parse", "--git-path", @state_file]) do
      {:ok, %{code: 0, stdout: out}} -> {:ok, Path.expand(String.trim(out), tree)}
      other -> {:error, other}
    end
  end
end
