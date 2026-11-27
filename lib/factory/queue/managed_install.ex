defmodule Factory.Queue.ManagedInstall do
  @moduledoc """
  The one way a dependency command asked by an agent runs (`Factory.Ecosystems.
  dependency_command?/1`: `npm install`, `npm ci`, `mix deps.get`, `uv add`...), from the `run`
  tool of `Factory.Agents.Tools` (FAB-503.5). The request stays the agent's, inside its session;
  what this module adds is HOW it runs:

    1. **One per tree.** A lock per tree (a `:global` lock owned by the caller, so its death
       frees it): two requests for the same tree run one after the other, never side by side on
       the same `node_modules`. The one that waits tries the lock every 100 ms, within its own
       limit (step 4): not taken by then, nothing runs (no mark, no `forget`, no `detach`) and it
       returns `{:error, :install_busy}`.
    2. **Unlinked from the store BEFORE.** `Factory.Queue.Setup.detach/1` removes a shared
       dependency directory of the tree (its links, never what they point to): the installer
       runs on a directory of the tree's own, from scratch. Otherwise `npm install` with a
       manifest that has fewer packages than the store prunes the store's `.bin` through the
       junction, and every tree of that digest loses its binaries.
    3. **A dead install leaves nothing that blocks the next one.** The mark `factory-installing`
       is written on git's side of the tree (`git rev-parse --git-path`, like `factory-setup`)
       before the command and removed after a success, or after a command refused before its
       process opened (`{:error, _}`: nothing ran). Found at the entry (the previous one was
       killed, cut or failed half way): what the installer of the command's ecosystem writes in
       the tree (its `install_dirs`: `.venv` too, which is never shared) is set aside by a
       rename (`Factory.Queue.Setup.set_aside/3`, which the sweep deletes later) before running.
       The agent never needs a cleaning command.
    4. **One limit per request**, `Factory.Ecosystems.installer_timeout/0`, counted from the
       request's own start: the wait for the lock, the cleaning and the wait for the heavy slot
       spend it, and the installer gets what is left. With less than 30 s left (half the limit,
       if that is less) the installer is not run, no mark is written, and the request returns
       `{:error, :install_busy}`; the wait for the lock itself gives up at that same point. So
       every request ends within the limit of its own start, whoever is ahead, below the
       client's (`ToolServer.call_timeout_ms/0`), and the agent reads an answer. On expiry
       `Factory.Tools.Command` kills the process tree and the result says `:timeout`, with the `limit_ms` applied; this
       module adds `installer: true` to it, so the sentence the agent reads
       (`Factory.Tools.Refusal.killed/1`) is the installer's, not the narrower-command one.
    5. **The tree is set up again after it.** `Factory.Queue.Setup.forget/1` removes the
       fingerprint of the tree BEFORE the command (so a killed, cut or failed install counts too):
       the next `Setup.refresh/4` of the tree, whoever asks (verifier, reviewer, builder in
       rework), runs its setup again, from the committed lockfile. A tree that can share is
       linked to the store again (the agent's own `node_modules` goes); a declared setup runs once
       more.

  In a tree that is not shared, steps 2 and 3 find nothing and the command runs as before, only
  with the lock and the limit. Returns what `Command.run/4` returns (a killed one marked as
  above). Options for tests: `:runner`, a `(tree, program, args, opts -> Command.run/4 result)`
  double; `:limit_ms` and `:floor_ms`, the limit and the 30 s floor of step 4.
  """

  alias Factory.Capacity
  alias Factory.Ecosystems
  alias Factory.Queue.Setup
  alias Factory.Tools.Command

  @mark "factory-installing"
  # Less than this left of the request's limit: the installer is not started.
  @floor_ms 30_000
  # How often a request waiting for its tree tries the tree's lock again.
  @poll_ms 100

  @doc "Runs the dependency command `program args` in `tree` (see the moduledoc)."
  @spec run(Path.t(), String.t(), [String.t()], keyword()) ::
          {:ok, Command.result()} | {:error, term()}
  def run(tree, program, args, opts \\ []) do
    runner = Keyword.get(opts, :runner) || (&Command.run/4)
    limit = Keyword.get(opts, :limit_ms) || Ecosystems.installer_timeout()
    # A limit configured under a minute (tests) keeps half of it for the installer.
    floor = Keyword.get(opts, :floor_ms) || min(@floor_ms, div(limit, 2))
    deadline = System.monotonic_time(:millisecond) + limit

    exclusive(tree, deadline - floor, fn ->
      locked(tree, program, args, runner, {deadline, floor})
    end)
  end

  @doc """
  Runs `fun` holding the tree's lock of step 1, the one `Factory.Queue.ManagedScaffold` takes too:
  an install and a scaffold of the same tree never run side by side. The lock is tried every
  #{@poll_ms} ms until `until` (a `System.monotonic_time(:millisecond)`); not taken by then,
  `fun` does not run and the answer is `{:error, :install_busy}`. A caller that already holds the
  tree's lock enters without waiting and leaves it held.
  """
  @spec exclusive(Path.t(), integer(), (-> result)) :: result | {:error, :install_busy}
        when result: term()
  def exclusive(tree, until, fun) do
    lock = {{:factory_managed_install, key(tree)}, self()}

    cond do
      Process.get(lock) ->
        fun.()

      take(lock, until) ->
        Process.put(lock, true)

        try do
          fun.()
        after
          Process.delete(lock)
          :global.del_lock(lock, [node()])
        end

      true ->
        {:error, :install_busy}
    end
  end

  # One try at a time (`:global.trans` would sleep a random, growing while between tries, up to
  # 8 s, and wake past the limit): a fixed step, the last try at `until`.
  defp take(lock, until) do
    left = until - System.monotonic_time(:millisecond)

    cond do
      :global.set_lock(lock, [node()], 0) ->
        true

      left <= 0 ->
        false

      true ->
        Process.sleep(min(@poll_ms, left))
        take(lock, until)
    end
  end

  defp locked(tree, program, args, runner, {deadline, floor}) do
    :ok = Setup.forget(tree)
    :ok = Setup.detach(tree)
    mark = mark(tree)
    _ = if mark && File.exists?(mark), do: clean(tree, program, args)

    # An installer is a heavy command of the machine: it waits its turn when memory is tight
    # (`Factory.Capacity.heavy/2`, FAB-503.7), within what is left of the request's limit.
    install = fn -> install(tree, program, args, runner, {deadline, floor, mark}) end

    case Capacity.heavy(install, deadline: deadline - floor) do
      :deadline -> {:error, :install_busy}
      result -> mark_killed(result)
    end
  end

  defp install(tree, program, args, runner, {deadline, floor, mark}) do
    left = deadline - System.monotonic_time(:millisecond)

    if left < floor do
      {:error, :install_busy}
    else
      _ = if mark, do: File.write(mark, "")
      # With the tree's tools first on the PATH, the verifier's (R-U16); the environment an
      # installer needs is created first, against the same limit.
      run = fn p, a -> runner.(tree, p, a, timeout: left(deadline), activate: true) end

      result =
        with :ok <- Setup.ensure_env(tree, split(program) ++ split(args), run),
             do: run.(program, args)

      # A success, or a command refused before its process opened: nothing is half installed.
      _ = if mark && (success?(result) or match?({:error, _}, result)), do: File.rm(mark)
      result
    end
  end

  defp left(deadline), do: max(deadline - System.monotonic_time(:millisecond), 1)

  defp mark_killed({:ok, %{reason: :timeout} = result}),
    do: {:ok, Map.put(result, :installer, true)}

  defp mark_killed(other), do: other

  # What the installer of the command's ecosystem writes in the tree, left by an install that
  # died. Not its `share` directories: those answer what the factory shares, and Python shares
  # nothing while `uv` leaves a half `.venv`.
  defp clean(tree, program, args) do
    tokens = split(program) ++ split(args)

    case Ecosystems.for_command(tokens) do
      %{install_dirs: dirs} ->
        # The installer runs next over what is left, and its exit code is what speaks.
        for dir <- dirs,
            path = Path.join(tree, dir),
            File.exists?(path),
            do: _ = Setup.set_aside(path, Path.dirname(tree), Path.basename(tree))

        :ok

      _none ->
        :ok
    end
  end

  defp success?({:ok, %{code: 0} = result}), do: Map.get(result, :reason, :normal) == :normal
  defp success?(_other), do: false

  # On git's side of the tree; `nil` outside a repository (nothing to keep, nothing to clean).
  defp mark(tree) do
    case Command.run(tree, "git", ["rev-parse", "--git-path", @mark]) do
      {:ok, %{code: 0, stdout: out}} -> Path.expand(String.trim(out), tree)
      _other -> nil
    end
  end

  defp split(nil), do: []
  defp split(text) when is_binary(text), do: OptionParser.split(text)
  defp split(list) when is_list(list), do: Enum.map(list, &to_string/1)

  # The same tree under any spelling (separators, and case on Windows).
  defp key(tree) do
    path = tree |> Path.expand() |> String.replace("\\", "/") |> String.trim_trailing("/")

    case :os.type() do
      {:win32, _} -> String.downcase(path, :ascii)
      _ -> path
    end
  end
end
