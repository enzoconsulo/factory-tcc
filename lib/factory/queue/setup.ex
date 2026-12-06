defmodule Factory.Queue.Setup do
  @moduledoc """
  The dependencies of a worktree (a task's tree or the integration bench): installed when the
  tree is born and again only when its lockfiles change (FAB-503.5).

  **What installs.** The `setup` stage of `_management/ci.json` when the project declares one (the
  tree's file, or the root's when the tree has none);
  otherwise the default installer of each ecosystem whose lockfile is at the root of the tree
  (`Factory.Ecosystems.setup/1`: `npm ci`, `pnpm install --frozen-lockfile`, `uv sync`,
  `mix deps.get`). Each command has the installer's limit (`Factory.Ecosystems.installer_timeout/0`,
  ten minutes unless configured); a failure only warns (the builder can
  run the installer itself), and the next dispatch tries again.

  **When.** `refresh/4` computes a fingerprint of the commands and of the lockfiles of the tree
  (a declared setup also covers the files it names and, with no lockfile of its ecosystem, the
  root manifests: R-U17) and compares it with the one kept on git's side of the worktree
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
      gate). A store is never written after that, but for its provision mark (below). Its ready
      mark holds its SEAL: a hash of the top entries of `node_modules` (each child of an
      `@scope`), whether each has a `package.json`, and the names in `.bin` (the private entries
      and the factory's marks left out). The seal is checked under the digest's lock whenever a
      tree links to the store, and on a fresh tree that is linked to it before every dispatch; a
      different one (an installer that wrote through a junction) is logged as an error, emits
      `[:factory, :deps_store, :corrupt]`, and the store is installed again IN PLACE, so the live
      links of the other trees point at a sound store again; if that install fails, the tree
      installs its own. An empty mark (a store made before the seal) is sealed as it is.
      `node_modules` of the worktree is then a real directory with one directory link (`mklink /J` on Windows, a symlink elsewhere) per entry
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
      (never shared: compiling writes there). The main tree itself (`tree` is `root`) installs.
    * Python (`uv`): nothing to share, `uv sync` runs (its cache already hardlinks).

  The work that owns a manifest or a lockfile installs its own. Before installing in a tree
  whose `node_modules` was shared, it is removed, so an installer that empties `node_modules`
  never reaches the store's.

  **What the dependencies ask from the machine** (`provision/4`, called by `refresh/4` after the
  dependencies, whenever they did not fail): what an installed dependency still needs OUTSIDE the
  project directory, the browsers of a test runner. The commands are the `"provision"` list of
  `_management/ci.json` of the tree (of the root when the tree has none), when it is a list of
  non-empty strings (an empty one provides nothing); otherwise the catalog,
  `Factory.Ecosystems.provision/1` (`npx playwright install` when `node_modules/@playwright/test`
  or `node_modules/playwright` is installed). They run where the dependencies live: the store of
  the tree's lockfiles when its `node_modules` is the one linked to it, otherwise the tree itself;
  so it is once per lockfile for every tree of the store, and the browser cache keeps a link to
  the store, which outlives the tree of a task. The key is the hash of the lock digest and of the
  commands, kept in `.factory-provisioned` at the root of the store or in `factory-provision` on
  git's side of the tree: the same key runs nothing; another one runs the commands, split on
  spaces and with no shell, through the installer's runner, under a lock per key, stopping at the
  first that fails. A failure only warns and keeps no key; after two failures of the same key in
  the same place, this VM stops trying until the key changes. It never changes what `refresh/4`
  returns.

  Options: `:touched` (paths, or `:unknown`, which counts as owning the manifest), `:share`,
  `:stores` (the directory of the stores; by default `_deps` beside `tree`), `:runner` (a
  `(tree, program, args -> Command.run/4 result)` double, or one of four arguments that also
  receives `[timeout: installer_timeout, activate: true]`: the tree's `.venv` and
  `node_modules/.bin` first on the PATH, for the installers and the provision; the default
  runs the command through `Factory.Tools.Command`).
  """

  require Logger

  alias Factory.Capacity
  alias Factory.Ecosystems
  alias Factory.Events
  alias Factory.Management.CiFile
  alias Factory.Publishing.Git
  alias Factory.Tasks.AreaPath
  alias Factory.Tools.Command
  alias Factory.Tools.Refusal

  @state_file "factory-setup"
  # Written by the battery, the rehearsals, `prisma generate` and `tsc -b`: copied, never linked.
  @private_dirs [".cache", ".vite", ".tmp", ".prisma"]
  @stores "_deps"
  # Written last in a store: without it the directory is a store half made. It holds the seal of
  # the store (`seal/2`), checked whenever a tree links to it or runs linked to it.
  @ready ".factory-ready"
  # In a shared `node_modules`: what says it holds links (removed before an install).
  @shared_marker ".factory-shared"
  # What a store install needs besides the manifests and lockfiles of `Factory.Ecosystems`.
  @install_settings [".npmrc", ".yarnrc.yml", "pnpm-workspace.yaml"]
  # The key of the last provision that succeeded: at the root of a store, or on git's side.
  @provisioned ".factory-provisioned"
  @provision_file "factory-provision"
  # Failures of the same key in the same place after which this VM stops trying.
  @provision_tries 2

  @type outcome ::
          :none
          | :fresh
          | :installed
          | :shared
          | :failed
          | {:installed, {:nested_node_modules, [Path.t()]}}

  @type provision_outcome :: :none | :fresh | :provisioned | :failed

  @doc """
  Brings the dependencies of `tree` up to date with its lockfiles (see the moduledoc). `root` is
  the project's main tree (where the `deps`/`_build` an Elixir tree copies live, and whose `ci.json`
  is read when the tree has none), `code` names the tree in the logs. Returns what it did; never raises for a failed install.
  """
  @spec refresh(Path.t(), Path.t(), String.t(), keyword()) :: outcome()
  def refresh(root, tree, code, opts \\ []) do
    digest = lock_digest(tree)

    {result, file} =
      case steps(root, tree) do
        {_kind, []} ->
          {:none, nil}

        {kind, steps} ->
          state = %{
            fingerprint: fingerprint(digest, steps, covered(kind, steps, tree)),
            file: state_file(tree),
            digest: digest
          }

          if stored(state.file) == state.fingerprint,
            do: {fresh(kind, steps, ctx(root, tree, code, digest, opts)), state.file},
            else: {renew(kind, steps, state, root, tree, code, opts), state.file}
      end

    _ = if result != :failed, do: provide(root, tree, code, opts, digest, file)
    result
  end

  # The declared stage, or the defaults of the ecosystems present in the tree.
  defp steps(root, tree) do
    case declared(root, tree) do
      {:ok, command} -> {:declared, [%{id: :declared, command: command, share: :none}]}
      :none -> {:default, Ecosystems.setup(tree)}
    end
  end

  # Through the one reader of `ci.json` (FAB-407.16): a file that breaks the schema is absent. The
  # tree's own file first: a foundation declares its setup before the root has it.
  defp declared(root, tree) do
    case root |> ci_file(tree) |> CiFile.stage("setup") do
      %{"command" => command} -> {:ok, command}
      nil -> :none
    end
  end

  defp renew(kind, steps, state, root, tree, code, opts) do
    shareable? =
      kind == :default and share?(opts) and not owner?(Keyword.get(opts, :touched, :unknown))

    ctx = ctx(root, tree, code, state.digest, opts)

    results = Enum.map(steps, &step(&1, shareable?, ctx))

    if :failed in results do
      :failed
    else
      store(state.file, tree, state.fingerprint)
      summary(results)
    end
  end

  defp ctx(root, tree, code, digest, opts) do
    %{
      root: root,
      tree: tree,
      code: code,
      digest: digest,
      runner: runner(opts),
      stores: Keyword.get(opts, :stores) || stores_dir(Path.dirname(tree))
    }
  end

  # The fingerprint is the same; a tree whose dependencies are linked to the store still has the
  # store's seal checked (a listing), so a store written through a junction is installed again
  # before the dispatch. A store that cannot be installed again: the tree installs its own.
  defp fresh(:default, steps, ctx) do
    results = for %{share: {:link, dirs}} = step <- steps, do: fresh_link(step, dirs, ctx)

    cond do
      :failed in results -> :failed
      :installed in results -> :installed
      true -> :fresh
    end
  end

  defp fresh(_declared, _steps, _ctx), do: :fresh

  defp fresh_link(step, [first | _], ctx) do
    store = Path.join(ctx.stores, ctx.digest)

    with true <- shared?(Path.join(ctx.tree, first)),
         {:corrupt, _kept, _now} <- check(store, ctx.root),
         {:error, reason} <- ensure_store(step, store, ctx) do
      Logger.warning("setup: #{ctx.code} installs its own: #{inspect(reason)}")
      install(step, ctx.tree, ctx)
    else
      _sound_or_not_linked -> :fresh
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

  # A tree that IS the root (the main tree's own setup) installs: the copy removes the target
  # first, which would be the source itself.
  defp step(%{share: {:copy, [first | _] = dirs}} = step, true, %{root: root, tree: tree} = ctx) do
    with true <-
           not same_dir?(root, tree) and lock_digest(root) == ctx.digest and
             File.dir?(Path.join(root, first)),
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
    store = Path.join(ctx.stores, ctx.digest)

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

  # One install per digest: whoever finds no store installs it, the others wait for the lock. A
  # store whose seal no longer matches is reported and installed again in the same place.
  defp ensure_store(step, store, ctx) do
    lock = {{:factory_deps_store, normalize(store)}, self()}

    :global.trans(
      lock,
      fn ->
        case check(store, ctx.root) do
          :ready ->
            {:ok, :found}

          :absent ->
            install_store(step, store, ctx)

          {:corrupt, kept, now} ->
            corrupt(store, ctx, kept, now)
            install_store(step, store, ctx)
        end
      end,
      [node()],
      :infinity
    )
  end

  # The mark alone: a store finished once (what the provision asks).
  defp marked?(store), do: File.regular?(Path.join(store, @ready))

  # A store is ready when its mark holds the seal of what it holds now. An empty mark (a store
  # made before the seal) is sealed as it is.
  defp check(store, root) do
    mark = Path.join(store, @ready)

    with {:ok, text} <- File.read(mark),
         now = seal_items(store, root),
         ["seal " <> hash | kept] <- String.split(text, "\n", trim: true) do
      if hash == seal_hash(now), do: :ready, else: {:corrupt, kept, now}
    else
      {:error, _absent} ->
        :absent

      [] ->
        _ = File.write(mark, seal(store, root))
        :ready

      _unreadable ->
        {:corrupt, [], seal_items(store, root)}
    end
  end

  # What a write through a junction changes, one line per thing: each top entry of a shared
  # directory (each child of an `@scope`), with whether it has a `package.json`, and each name in
  # `.bin`. The private entries (copied to every tree) and the marks of the factory are left out.
  defp seal_items(store, root) do
    skip =
      MapSet.new(
        @private_dirs ++
          [@shared_marker, @ready, @provisioned] ++
          for([_dir, name] <- deep_privates(root), do: name)
      )

    dirs = for %{share: {:link, dirs}} <- Ecosystems.catalog(), dir <- dirs, uniq: true, do: dir

    dirs
    |> Enum.flat_map(&top_items(Path.join(store, &1), &1, skip))
    |> Enum.sort()
  end

  defp top_items(dir, rel, skip) do
    for name <- ls(dir),
        not MapSet.member?(skip, name),
        item <- top_item(dir, rel, name),
        do: item
  end

  defp top_item(dir, rel, ".bin"),
    do: for(name <- ls(Path.join(dir, ".bin")), do: "#{rel}/.bin/#{name}")

  defp top_item(dir, rel, "@" <> _ = scope) do
    path = Path.join(dir, scope)

    if real_dir?(path),
      do: for(name <- ls(path), do: package_item(path, "#{rel}/#{scope}", name)),
      else: [package_item(dir, rel, scope)]
  end

  defp top_item(dir, rel, name), do: [package_item(dir, rel, name)]

  defp package_item(dir, rel, name) do
    path = Path.join(dir, name)

    cond do
      not File.dir?(path) -> "#{rel}/#{name}"
      File.regular?(Path.join(path, "package.json")) -> "#{rel}/#{name}"
      true -> "#{rel}/#{name} (no package.json)"
    end
  end

  defp ls(dir) do
    case File.ls(dir) do
      {:ok, names} -> names
      {:error, _} -> []
    end
  end

  defp seal(store, root) do
    items = seal_items(store, root)
    Enum.join(["seal " <> seal_hash(items) | items], "\n") <> "\n"
  end

  defp seal_hash(items), do: sha256(Enum.join(items, "\n"))

  # The seal no longer matches: said loudly, with what changed, before the store is installed
  # again.
  defp corrupt(store, ctx, kept, now) do
    {added, removed} = {sorted_diff(now, kept), sorted_diff(kept, now)}
    {bin_added, entries_added} = Enum.split_with(added, &bin?/1)
    {bin_removed, entries_removed} = Enum.split_with(removed, &bin?/1)

    Logger.error(
      "setup: the dependency store #{ctx.digest} changed after it was sealed (#{store}, " <>
        "seen by #{ctx.code}): entries more #{sample(entries_added)}, less " <>
        "#{sample(entries_removed)}; .bin more #{sample(bin_added)}, less " <>
        "#{sample(bin_removed)}; installing it again in place"
    )

    Events.emit(
      [:factory, :deps_store, :corrupt],
      %{added: length(added), removed: length(removed)},
      %{digest: ctx.digest, store: store, tree: ctx.tree, added: added, removed: removed}
    )
  end

  defp sorted_diff(a, b) do
    b = MapSet.new(b)
    Enum.reject(a, &MapSet.member?(b, &1))
  end

  defp bin?(item), do: String.contains?(item, "/.bin/")

  defp sample([]), do: "0"

  defp sample(items) do
    shown = items |> Enum.take(5) |> Enum.join(", ")
    more = if length(items) > 5, do: ", ...", else: ""
    "#{length(items)} (#{shown}#{more})"
  end

  # Installed IN PLACE and marked ready at the end; a failure removes it: never a store half made
  # that a tree links to. Not installed beside and renamed: the installer's links are absolute (the
  # junctions of a workspace on Windows) and a rename would leave them dangling.
  defp install_store(step, store, ctx) do
    _ = File.rm_rf(store)

    result =
      with :ok <- copy_install_inputs(ctx.tree, store),
           :installed <- install(step, store, ctx),
           :ok <- File.write(Path.join(store, @ready), seal(store, ctx.root)) do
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
         :ok <- ensure_env(dir, [program | args], &runner.(dir, &1, &2)),
         {:ok, %{code: 0}} <- runner.(dir, program, args) do
      :installed
    else
      {:error, {:outside_env, _flag} = reason} ->
        Logger.warning("setup: setup of #{code} failed (#{command}): #{Refusal.message(reason)}")
        :failed

      other ->
        Logger.warning("setup: setup of #{code} failed (#{command}): #{inspect(other)}")
        :failed
    end
  end

  @doc false
  # The one place an installer of an ecosystem with an environment of the tree (`.venv`) is made
  # to install in it (R-U16), for `install/3` and `Factory.Queue.ManagedInstall`: a flag that
  # installs outside it is refused before anything runs; a missing environment is created first
  # through `run` (`(program, args -> Command.run/4 result)`, the caller's lock and limit). `:ok`
  # means the command may run; anything else is what the caller returns instead of running it.
  @spec ensure_env(Path.t(), [String.t()], (String.t(), [String.t()] -> term())) :: term()
  def ensure_env(tree, tokens, run) do
    with %{env: {dir, create}} <- Ecosystems.for_command(tokens),
         nil <- Ecosystems.env_escape(tokens),
         false <- File.dir?(Path.join(tree, dir)),
         [program | args] = creator <- String.split(create),
         false <- List.starts_with?(tokens, Enum.reject(creator, &String.starts_with?(&1, "-"))) do
      case run.(program, args) do
        {:ok, %{code: 0}} -> :ok
        failed -> failed
      end
    else
      flag when is_binary(flag) -> {:error, {:outside_env, flag}}
      _no_env_to_create -> :ok
    end
  end

  # A double of three arguments, or one of four that also sees the limit (the default is
  # `Command.run/4`): both always called as `(tree, program, args)`, under the machine's gate of
  # heavy commands (`Factory.Capacity.heavy/2`, FAB-503.7).
  defp runner(opts) do
    case Keyword.get(opts, :runner) || (&Command.run/4) do
      run when is_function(run, 4) ->
        fn tree, program, args -> heavy_install(run, tree, program, args) end

      run ->
        fn tree, program, args -> heavy_install(run, tree, program, args) end
    end
  end

  defp heavy_install(run, tree, program, args) when is_function(run, 4),
    do:
      Capacity.heavy(fn ->
        run.(tree, program, args, timeout: Ecosystems.installer_timeout(), activate: true)
      end)

  defp heavy_install(run, tree, program, args),
    do: Capacity.heavy(fn -> run.(tree, program, args) end)

  # An installer that empties `node_modules` must not walk into the store's through a link.
  defp unlink(%{share: {:link, dirs}}, tree), do: unlink_dirs(tree, dirs)
  defp unlink(_step, _tree), do: :ok

  @doc """
  Unlinks `tree` from the dependency stores: each `{:link, dirs}` directory of the catalog
  (`node_modules`) that is shared (it holds the `.factory-shared` mark or entries that are links)
  is removed. Removing it removes the links, never what they point to; a directory of the tree's
  own is left alone. What `Factory.Queue.ManagedInstall` does before an agent's installer.
  """
  @spec detach(Path.t()) :: :ok
  def detach(tree) do
    dirs = for %{share: {:link, dirs}} <- Ecosystems.catalog(), dir <- dirs, uniq: true, do: dir
    unlink_dirs(tree, dirs)
  end

  defp unlink_dirs(tree, dirs) do
    for dir <- dirs, target = Path.join(tree, dir), shared?(target), do: _ = File.rm_rf(target)
    :ok
  end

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
    for path <- root |> CiFile.load() |> CiFile.private_deps(),
        parts = path |> String.replace("\\", "/") |> String.trim("/") |> Path.split(),
        parts not in [[], ["."]],
        do: parts
  end

  defp link_entries(source, target, privates, store, ctx) do
    _ = clear(target, ctx)

    with :ok <- File.mkdir_p(target),
         {:ok, {copies, links}} <- plan(source, target, privates, {store, ctx.tree}, {[], []}),
         :ok <- copy_all(copies),
         :ok <- link_all(links, ctx.tree) do
      File.write(Path.join(target, @shared_marker), "")
    end
  end

  # The tree's own directory (an agent's install: tens of thousands of files) is set aside, not
  # deleted here: deleting it would hold the dispatch for minutes.
  defp clear(target, ctx) do
    if real_dir?(target) and not shared?(target),
      do: set_aside(target, Path.dirname(ctx.stores), ctx.code),
      else: File.rm_rf(target)
  end

  @doc """
  Renames `dir`, a directory of the tree `code`, to `<trees_dir>/<code>-<name>.removing-<pid>-<n>`,
  among the worktrees, where the sweep (`Worktree.discard_leftovers/2`) deletes it later. A
  refused rename (a file held open) deletes it now (`File.rm_rf/1`). Also the cleaning of a dead
  install in `Factory.Queue.ManagedInstall`.
  """
  @spec set_aside(Path.t(), Path.t(), String.t()) ::
          :ok | {:ok, [binary()]} | {:error, term(), binary()}
  def set_aside(dir, trees_dir, code) do
    aside =
      Path.join(
        trees_dir,
        "#{code}-#{Path.basename(dir)}.removing-#{System.pid()}-" <>
          "#{System.unique_integer([:positive])}"
      )

    with {:error, reason} <- File.rename(dir, aside) do
      Logger.info("setup: #{code} deletes its own #{dir} now: #{inspect(reason)}")
      File.rm_rf(dir)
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

  defp same_dir?(a, b), do: fold(normalize(a)) == fold(normalize(b))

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
      case Command.run(tree, script, [], timeout: Ecosystems.installer_timeout()) do
        {:ok, %{code: 0}} -> :ok
        other -> {:error, {:mklink, other}}
      end
    after
      File.rm(script)
    end
  end

  # The drive letter in the case the commands run in (`Command.child_dir/1`): a lower-case target
  # makes Metro build `C:\c:\...`.
  defp windows(path),
    do: path |> Path.expand() |> Command.child_dir() |> String.replace("/", "\\")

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
    |> entries(dir)
    |> sha256()
  end

  # Each file of `names` in `dir`, by name and content; a missing one is nothing.
  defp entries(names, dir) do
    Enum.flat_map(names, fn name ->
      # Raw (FAB-503.5): a digest per dispatch and per live tree, never queued on file_server_2.
      case :file.read_file(Path.join(dir, name), [:raw]) do
        # A checkout may turn line endings (autocrlf): the same lockfile, the same digest.
        {:ok, content} -> [name, 0, String.replace(content, "\r\n", "\n"), 0]
        {:error, _} -> []
      end
    end)
  end

  # Nothing covered: the fingerprint of before R-U17, so no live tree installs again for it.
  defp fingerprint(digest, steps, []),
    do: sha256([Enum.map_join(steps, "\n", & &1.command), 0, digest])

  defp fingerprint(digest, steps, covered),
    do: sha256([Enum.map_join(steps, "\n", & &1.command), 0, digest, 0, covered])

  # What a declared setup reads beyond the lockfiles (R-U17): each argument that is a file of the
  # tree (`-r requirements-dev.txt`), and the root manifests of its ecosystem when none of that
  # ecosystem's lockfiles is at the root (`pip install -e .` reads `pyproject.toml`). Bytes only.
  defp covered(:declared, [%{command: command}], tree) do
    tokens = String.split(command, " ", trim: true)

    (Enum.filter(tokens, &tree_file?(tree, &1)) ++ manifests(tokens, tree))
    |> Enum.uniq()
    |> Enum.sort()
    |> entries(tree)
  end

  defp covered(_default, _steps, _tree), do: []

  defp tree_file?(tree, arg),
    do:
      Path.type(arg) == :relative and ".." not in Path.split(arg) and
        File.regular?(Path.join(tree, arg))

  defp manifests(tokens, tree) do
    case Ecosystems.for_command(tokens) do
      %{markers: markers, lockfiles: locks} ->
        if Enum.any?(locks, &File.regular?(Path.join(tree, &1))),
          do: [],
          else: Enum.reject(markers, &String.starts_with?(&1, "."))

      nil ->
        []
    end
  end

  defp sha256(iodata), do: :sha256 |> :crypto.hash(iodata) |> Base.encode16(case: :lower)

  # `state_file` is `{:ok, path}` or an error (kept as nothing kept).
  defp stored(state_file) do
    with {:ok, file} <- state_file,
         {:ok, content} <- File.read(file) do
      String.trim(content)
    else
      _ -> nil
    end
  end

  defp store(state_file, tree, fingerprint) do
    with {:ok, file} <- state_file,
         :ok <- File.write(file, fingerprint) do
      :ok
    else
      other ->
        Logger.warning("setup: could not keep the fingerprint of #{tree}: #{inspect(other)}")
    end
  end

  @doc """
  Forgets the fingerprint of `tree` (removes its `factory-setup` on git's side; none is not an
  error): the next `refresh/4` of the tree sets it up again, whatever its lockfiles. What
  `Factory.Queue.ManagedInstall` does before an agent's installer.
  """
  @spec forget(Path.t()) :: :ok
  def forget(tree) do
    with {:ok, file} <- state_file(tree),
         {:error, reason} when reason != :enoent <- File.rm(file) do
      Logger.warning("setup: could not forget the fingerprint of #{tree}: #{inspect(reason)}")
    else
      _removed_or_not_git -> :ok
    end
  end

  defp state_file(tree) do
    case Command.run(tree, "git", ["rev-parse", "--git-path", @state_file]) do
      {:ok, %{code: 0, stdout: out}} -> {:ok, Path.expand(String.trim(out), tree)}
      other -> {:error, other}
    end
  end

  @doc """
  Provides what the dependencies installed for `tree` still ask from the machine (see the
  moduledoc), with the arguments of `refresh/4`. Returns `:none` (no command), `:fresh` (the same
  key already provided), `:provisioned` or `:failed`; never raises.
  """
  @spec provision(Path.t(), Path.t(), String.t(), keyword()) :: provision_outcome()
  def provision(root, tree, code, opts \\ []),
    do: provide(root, tree, code, opts, lock_digest(tree), nil)

  # `state_file` is the one `refresh/4` already asked git for (or `nil`).
  defp provide(root, tree, code, opts, digest, state_file) do
    store = Path.join(Keyword.get(opts, :stores) || stores_dir(Path.dirname(tree)), digest)
    in_store? = marked?(store) and shared?(Path.join(tree, "node_modules"))
    place = if in_store?, do: store, else: tree

    case provision_commands(root, tree, place) do
      [] ->
        :none

      commands ->
        key = sha256([digest, 0, Enum.join(commands, "\n")])

        mark =
          if in_store?,
            do: {:ok, Path.join(store, @provisioned)},
            else: provision_mark(state_file || state_file(tree))

        if stored(mark) == key,
          do: :fresh,
          else: provide_locked(%{place: place, mark: mark, key: key, code: code}, commands, opts)
    end
  end

  # Beside the fingerprint, on git's side of the tree.
  defp provision_mark({:ok, file}), do: {:ok, Path.join(Path.dirname(file), @provision_file)}
  defp provision_mark(error), do: error

  # The declared list (the tree's `ci.json`, or the root's when the tree has none), or the
  # catalog evaluated where the dependencies live.
  defp provision_commands(root, tree, place) do
    case declared_provision(root, tree) do
      {:ok, commands} -> commands
      :none -> Ecosystems.provision(place)
    end
  end

  defp declared_provision(root, tree) do
    case root |> ci_file(tree) |> CiFile.provision() do
      nil -> :none
      commands -> {:ok, commands}
    end
  end

  # The tree's `ci.json` when it has one (an invalid one is read as absent, not as the root's),
  # the root's otherwise.
  defp ci_file(root, tree) do
    case CiFile.read(tree) do
      :none -> CiFile.load(root)
      _present -> CiFile.load(tree)
    end
  end

  # One provision per key at a time: whoever comes second finds the key already kept.
  defp provide_locked(%{key: key, mark: mark, place: place} = job, commands, opts) do
    memo = {__MODULE__, :provision_failures, normalize(place), key}

    :global.trans(
      {{:factory_provision, key}, self()},
      fn ->
        cond do
          stored(mark) == key -> :fresh
          :persistent_term.get(memo, 0) >= @provision_tries -> :failed
          true -> run_provision(job, commands, memo, runner(opts))
        end
      end,
      [node()],
      :infinity
    )
  end

  defp run_provision(job, commands, memo, runner) do
    started = System.monotonic_time(:millisecond)

    case run_commands(commands, job.place, runner) do
      :ok ->
        _ = :persistent_term.erase(memo)
        keep_provision(job)
        ms = System.monotonic_time(:millisecond) - started

        Logger.info(
          "setup: #{job.code} provisioned (#{Enum.join(commands, "; ")}) in #{ms} ms at #{job.place}"
        )

        :provisioned

      {:error, command, other} ->
        # Written only on a failure: rare, so the cost of a persistent term update is paid rarely.
        :persistent_term.put(memo, :persistent_term.get(memo, 0) + 1)
        Logger.warning("setup: provision of #{job.code} failed (#{command}): #{tail(other)}")
        :failed
    end
  end

  defp run_commands(commands, dir, runner) do
    Enum.reduce_while(commands, :ok, fn command, :ok ->
      with [program | args] <- String.split(command, " ", trim: true),
           {:ok, %{code: 0}} <- runner.(dir, program, args) do
        {:cont, :ok}
      else
        other -> {:halt, {:error, command, other}}
      end
    end)
  end

  defp keep_provision(%{mark: mark, key: key, place: place}) do
    with {:ok, file} <- mark,
         :ok <- File.write(file, key) do
      :ok
    else
      other ->
        Logger.warning("setup: could not keep the provision of #{place}: #{inspect(other)}")
    end
  end

  # The end of what the command printed: where a failed installer says why.
  defp tail({:ok, %{code: code} = result}) do
    out = result |> Map.get(:stdout, "") |> to_string() |> String.trim()
    size = String.length(out)
    "exit #{code}: " <> if(size > 800, do: String.slice(out, size - 800, 800), else: out)
  end

  defp tail(other), do: inspect(other)
end
