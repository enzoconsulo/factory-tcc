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
  default `true`; option `:share`): the setup is the DEFAULT one and the work (`:touched`, the
  task's areas or the paths a lot changed) touches no manifest nor lockfile. Then:

    * Node: the origin is the STORE of the tree's lockfiles, `_deps/<lock_digest>` beside the
      worktrees of the project (option `:stores`), never the main tree (which, in a project born
      in `:worktree`, has no `node_modules`). The first tree that needs a digest with no store
      installs it THERE (the manifests, lockfiles and install settings the tree tracks are copied
      to it, the default installer runs in it, and only a success marks it ready: a failed install
      leaves no store and the tree installs its own; a store with no mark, left by a dead install,
      is installed again); a tree
      asking for the same digest meanwhile waits for it (a lock per digest, outside the project
      gate). A store is never written after that. `node_modules` of the worktree is then a real
      directory with one directory link (`mklink /J` on Windows, a symlink elsewhere) per entry
      of the store's, except:
        - the PRIVATE entries, `.cache`, `.vite`, `.tmp`, `.prisma` and the `"private_deps"` of
          `_management/ci.json` (paths from the root of the tree, e.g.
          `node_modules/<lib>/android`): COPIED from the store as real directories (the battery,
          `prisma generate`, `tsc -b` and native builds write there). An entry that holds a
          deeper private one is a real directory whose other children are linked one by one;
        - an entry that is a link into the store outside its `node_modules` (a package of a
          monorepo workspace) is linked to the same path in the worktree, so the task tests ITS
          package; the `@scope` directories are real, their children linked, for the same reason;
        - the loose files are copied.
      A store with a nested `node_modules` (`packages/*/node_modules`) is not shared: the tree
      installs its own and the result says why (`{:installed, {:nested_node_modules, paths}}`).
      Deleting the worktree deletes the links, never what they point to; `Factory.Queue.Workspace`
      sweeps the stores no live worktree uses (the one of the main's lockfiles stays).
    * Elixir: `deps` and `_build` of the main are COPIED when its lockfiles are the very same
      (never shared: compiling writes there).
    * Python (`uv`): nothing to share, `uv sync` runs (its cache already hardlinks).

  The work that owns a manifest or a lockfile installs its own. Before installing in a tree
  whose `node_modules` was shared, it is removed, so an installer that empties `node_modules`
  never reaches the store's.

  Options: `:touched` (paths, or `:unknown`, which counts as owning the manifest), `:share`,
  `:stores` (the directory of the stores; by default `_deps` beside `tree`), `:runner` (a `(tree, program, args -> Command.run/4 result)` double; the default runs the
  command through `Factory.Tools.Command`).
  """

  require Logger

  alias Factory.Ecosystems
  alias Factory.Publishing.Git
  alias Factory.Tasks.AreaPath
  alias Factory.Tools.Command

  @timeout_ms 600_000
  @state_file "factory-setup"
  # Written by the battery, the rehearsals, `prisma generate` and `tsc -b`: copied, never linked.
  @private_dirs [".cache", ".vite", ".tmp", ".prisma"]
  @stores "_deps"
  # Written last in a store: without it the directory is a store half made.
  @ready ".factory-ready"
  # In a shared `node_modules`: what says it holds links (removed before an install).
  @shared_marker ".factory-shared"
  # What a store install needs besides the manifests and lockfiles of `Factory.Ecosystems`.
  @install_settings [".npmrc", ".yarnrc.yml", "pnpm-workspace.yaml"]

  @type outcome ::
          :none
          | :fresh
          | :installed
          | :shared
          | :failed
          | {:installed, {:nested_node_modules, [Path.t()]}}

  @doc """
  Brings the dependencies of `tree` up to date with its lockfiles (see the moduledoc). `root` is
  the project's main tree (where `ci.json` is read, and the `deps`/`_build` an Elixir tree copies
  live), `code` names the tree in the logs. Returns what it did; never raises for a failed install.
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
      kind == :default and share?(opts) and not owner?(Keyword.get(opts, :touched, :unknown))

    ctx = %{
      root: root,
      tree: tree,
      code: code,
      runner: Keyword.get(opts, :runner) || (&default_runner/3),
      stores: Keyword.get(opts, :stores) || stores_dir(Path.dirname(tree))
    }

    results = Enum.map(steps, &step(&1, shareable?, ctx))

    if :failed in results do
      :failed
    else
      store(tree, fingerprint)
      summary(results)
    end
  end

  defp summary(results) do
    cond do
      Enum.all?(results, &(&1 == :shared)) -> :shared
      reason = Enum.find_value(results, &why_not_shared/1) -> {:installed, reason}
      true -> :installed
    end
  end

  defp why_not_shared({:installed, reason}), do: reason
  defp why_not_shared(_result), do: nil

  @doc "The directory of the dependency stores of the worktrees in `trees_dir`."
  @spec stores_dir(Path.t()) :: Path.t()
  def stores_dir(trees_dir), do: Path.join(trees_dir, @stores)

  @doc "The name of the stores directory among the worktrees (never a worktree itself)."
  @spec stores_name() :: String.t()
  def stores_name, do: @stores

  defp share?(opts) do
    case Keyword.get(opts, :share) do
      nil -> Application.get_env(:factory, :worktree_share_deps, true) != false
      value -> value != false
    end
  end

  defp step(%{share: {:link, dirs}} = step, true, ctx), do: from_store(step, dirs, ctx)

  defp step(%{share: {:copy, [first | _] = dirs}} = step, true, %{root: root, tree: tree} = ctx) do
    with true <- lock_digest(root) == lock_digest(tree) and File.dir?(Path.join(root, first)),
         :ok <- share(:copy, dirs, root, tree) do
      Logger.info("setup: #{ctx.code} takes #{Enum.join(dirs, ", ")} from the main (copy)")
      :shared
    else
      false ->
        install(step, tree, ctx)

      {:error, reason} ->
        Logger.warning("setup: #{ctx.code} could not copy the dependencies: #{inspect(reason)}")
        install(step, tree, ctx)
    end
  end

  defp step(step, _shareable?, ctx), do: install(step, ctx.tree, ctx)

  # The store of the tree's lockfiles: found, or installed now (once per digest).
  defp from_store(step, [first | _] = dirs, ctx) do
    store = Path.join(ctx.stores, lock_digest(ctx.tree))

    with {:ok, how} <- ensure_store(step, store, ctx),
         true <- File.dir?(Path.join(store, first)) || {:error, {:empty_store, first}},
         :ok <- nested_check(store, dirs),
         :ok <- link_from_store(dirs, store, ctx) do
      Logger.info("setup: #{ctx.code} takes #{Enum.join(dirs, ", ")} from the store #{store}")
      if how == :installed, do: :installed, else: :shared
    else
      {:nested, paths} ->
        Logger.info("setup: #{ctx.code} installs its own: nested #{Enum.join(paths, ", ")}")

        case install(step, ctx.tree, ctx) do
          :installed -> {:installed, {:nested_node_modules, paths}}
          other -> other
        end

      {:error, reason} ->
        Logger.warning("setup: #{ctx.code} could not share the dependencies: #{inspect(reason)}")
        install(step, ctx.tree, ctx)
    end
  end

  # One install per digest: whoever finds no store installs it, the others wait for the lock.
  defp ensure_store(step, store, ctx) do
    lock = {{:factory_deps_store, normalize(store)}, self()}

    :global.trans(
      lock,
      fn -> if ready?(store), do: {:ok, :found}, else: install_store(step, store, ctx) end,
      [node()],
      :infinity
    )
  end

  defp ready?(store), do: File.regular?(Path.join(store, @ready))

  # Installed IN PLACE and marked ready at the end; a failure removes it: never a store half made
  # that a tree links to. Not installed beside and renamed: the installer's links are absolute (the
  # junctions of a workspace on Windows) and a rename would leave them dangling.
  defp install_store(step, store, ctx) do
    _ = File.rm_rf(store)

    result =
      with :ok <- copy_install_inputs(ctx.tree, store),
           :installed <- install(step, store, ctx),
           :ok <- File.write(Path.join(store, @ready), "") do
        {:ok, :installed}
      else
        other -> {:error, {:store_install, other}}
      end

    _ = if match?({:error, _}, result), do: File.rm_rf(store)
    result
  end

  # What the tree tracks that an installer reads: the manifests and lockfiles at any depth (the
  # packages of a workspace), the install settings and `patches/`.
  defp copy_install_inputs(tree, staging) do
    names = Ecosystems.manifests() ++ Ecosystems.lockfiles() ++ @install_settings

    with {:ok, %{code: 0, stdout: out}} <-
           Command.run(tree, "git", ["-c", "core.quotepath=off", "ls-files", "-z"]),
         :ok <- File.mkdir_p(staging) do
      out
      |> String.split(<<0>>, trim: true)
      |> Enum.filter(&(Path.basename(&1) in names or String.starts_with?(&1, "patches/")))
      |> Enum.reduce_while(:ok, &copy_input(tree, staging, &1, &2))
    else
      other -> {:error, {:inputs, other}}
    end
  end

  defp copy_input(tree, staging, path, :ok) do
    target = Path.join(staging, path)

    with :ok <- File.mkdir_p(Path.dirname(target)),
         :ok <- File.cp(Path.join(tree, path), target) do
      {:cont, :ok}
    else
      error -> {:halt, {:error, {path, error}}}
    end
  end

  # A `node_modules` below the root of the store (a workspace package that did not hoist): the
  # links of the root's would leave it out.
  defp nested_check(store, dirs) do
    case nested(store, "", dirs) do
      [] -> :ok
      paths -> {:nested, Enum.sort(paths)}
    end
  end

  defp nested(dir, rel, skip) do
    case File.ls(dir) do
      {:ok, names} -> Enum.flat_map(names, &nested_entry(dir, rel, &1, skip))
      {:error, _} -> []
    end
  end

  defp nested_entry(dir, rel, name, skip) do
    path = Path.join(dir, name)
    child = if rel == "", do: name, else: rel <> "/" <> name

    cond do
      rel == "" and name in skip -> []
      not real_dir?(path) -> []
      name == "node_modules" -> [child]
      true -> nested(path, child, [])
    end
  end

  defp install(%{command: command} = step, dir, %{code: code, runner: runner}) do
    unlink(step, dir)

    with [program | args] <- String.split(command, " ", trim: true),
         {:ok, %{code: 0}} <- runner.(dir, program, args) do
      :installed
    else
      other ->
        Logger.warning("setup: setup of #{code} failed (#{command}): #{inspect(other)}")
        :failed
    end
  end

  defp default_runner(tree, program, args),
    do: Command.run(tree, program, args, timeout: @timeout_ms)

  # An installer that empties `node_modules` must not walk into the store's through a link.
  defp unlink(%{share: {:link, dirs}}, tree) do
    for dir <- dirs, target = Path.join(tree, dir), shared?(target), do: _ = File.rm_rf(target)
    :ok
  end

  defp unlink(_step, _tree), do: :ok

  defp shared?(dir), do: File.exists?(Path.join(dir, @shared_marker)) or links?(dir)

  defp links?(dir) do
    case File.ls(dir) do
      {:ok, names} -> Enum.any?(names, &link?(Path.join(dir, &1)))
      {:error, _} -> false
    end
  end

  defp link?(path), do: match?({:ok, %File.Stat{type: :symlink}}, File.lstat(path))

  defp real_dir?(path), do: match?({:ok, %File.Stat{type: :directory}}, File.lstat(path))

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

  defp link_from_store(dirs, store, ctx) do
    deep = deep_privates(ctx.root)

    Enum.reduce_while(dirs, :ok, fn dir, :ok ->
      privates = privates(dir) ++ for([^dir | rest] <- deep, rest != [], do: rest)

      case link_entries(Path.join(store, dir), Path.join(ctx.tree, dir), privates, store, ctx) do
        :ok -> {:cont, :ok}
        error -> {:halt, error}
      end
    end)
  end

  # The built-in private entries of a shared directory (each one a path, split).
  defp privates("node_modules"), do: Enum.map(@private_dirs, &[&1])
  defp privates(_dir), do: []

  # `"private_deps"` of `_management/ci.json`: paths from the root of the tree, split.
  defp deep_privates(root) do
    with {:ok, text} <- File.read(Path.join(root, "_management/ci.json")),
         {:ok, %{"private_deps" => paths}} when is_list(paths) <- Jason.decode(text) do
      for path when is_binary(path) <- paths,
          parts = path |> String.replace("\\", "/") |> String.trim("/") |> Path.split(),
          parts not in [[], ["."]],
          do: parts
    else
      _none -> []
    end
  end

  defp link_entries(source, target, privates, store, ctx) do
    _ = File.rm_rf(target)

    with :ok <- File.mkdir_p(target),
         {:ok, {copies, links}} <- plan(source, target, privates, {store, ctx.tree}, {[], []}),
         :ok <- copy_all(copies),
         :ok <- link_all(links, ctx.tree) do
      File.write(Path.join(target, @shared_marker), "")
    end
  end

  # What each entry of `source` becomes in `target`: a copy (private, or a loose file), a real
  # directory planned entry by entry (it holds a deeper private, or it is an `@scope`), or a link
  # (to the store's entry, or, for a workspace package, to the same path in the tree).
  defp plan(source, target, privates, trees, acc) do
    case File.ls(source) do
      {:ok, names} ->
        Enum.reduce_while(names, {:ok, acc}, fn name, {:ok, acc} ->
          planned(entry(name, source, target, privates, trees, acc))
        end)

      {:error, reason} ->
        {:error, {reason, source}}
    end
  end

  defp planned({:error, _} = error), do: {:halt, error}
  defp planned(acc), do: {:cont, {:ok, acc}}

  defp entry(name, source, target, privates, trees, {copies, links} = acc) do
    src = Path.join(source, name)
    dst = Path.join(target, name)
    inner = for [^name | rest] <- privates, do: rest

    cond do
      [] in inner ->
        {[{src, dst} | copies], links}

      (inner != [] or String.starts_with?(name, "@")) and real_dir?(src) ->
        with :ok <- File.mkdir_p(dst),
             {:ok, acc} <- plan(src, dst, inner, trees, acc),
             do: acc

      link?(src) ->
        {copies, [{dst, aim(src, trees)} | links]}

      File.dir?(src) ->
        {copies, [{dst, src} | links]}

      true ->
        {[{src, dst} | copies], links}
    end
  end

  # A link of the store into the store itself, outside its `node_modules` (a workspace package):
  # the same path in the tree. Any other link: the store's entry, as a directory.
  defp aim(src, {store, tree}) do
    with {:ok, target} <- File.read_link(src),
         {:ok, rel} <- inside(Path.expand(target, Path.dirname(src)), store),
         false <- rel == "node_modules" or String.starts_with?(rel, "node_modules/") do
      Path.join(tree, rel)
    else
      _other -> src
    end
  end

  # `path` relative to the store, if inside it.
  defp inside(path, store) do
    prefix = fold(normalize(store)) <> "/"
    path = normalize(path)

    if String.starts_with?(fold(path), prefix),
      do: {:ok, binary_part(path, byte_size(prefix), byte_size(path) - byte_size(prefix))},
      else: :outside
  end

  defp normalize(path), do: path |> Path.expand() |> String.replace("\\", "/")

  # Windows paths compare without case (ASCII only, so the byte offsets stay the same).
  defp fold(path) do
    case :os.type() do
      {:win32, _} -> String.downcase(path, :ascii)
      _ -> path
    end
  end

  defp copy_all(copies) do
    Enum.reduce_while(copies, :ok, fn {src, dst}, :ok ->
      case File.cp_r(src, dst) do
        {:ok, _} -> {:cont, :ok}
        {:error, reason, file} -> {:halt, {:error, {reason, file}}}
      end
    end)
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
