defmodule Factory.Queue.ManagedInstall do
  @moduledoc """
  The one way a dependency command asked by an agent runs (`Factory.Ecosystems.
  dependency_command?/1`: `npm install`, `npm ci`, `mix deps.get`, `uv add`...), from the `run`
  tool of `Factory.Agents.Tools` (FAB-503.5). The request stays the agent's, inside its session;
  what this module adds is HOW it runs:

    1. **One per tree.** A lock per tree (`:global.trans`, owned by the caller): two requests for
       the same tree run one after the other, never side by side on the same `node_modules`.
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
    4. **The machine's limit**, `Factory.Ecosystems.installer_timeout/0`: on expiry
       `Factory.Tools.Command` kills the process tree and the result says `:timeout`, with the
       `limit_ms` applied; this module adds `installer: true` to it, so the sentence the agent
       reads (`Factory.Tools.Refusal.killed/1`) is the installer's, not the narrower-command one.
    5. **The tree is set up again after it.** `Factory.Queue.Setup.forget/1` removes the
       fingerprint of the tree BEFORE the command (so a killed, cut or failed install counts too):
       the next `Setup.refresh/4` of the tree, whoever asks (verifier, reviewer, builder in
       rework), runs its setup again, from the committed lockfile. A tree that can share is
       linked to the store again (the agent's own `node_modules` goes); a declared setup runs once
       more.

  In a tree that is not shared, steps 2 and 3 find nothing and the command runs as before, only
  with the lock and the limit. Returns what `Command.run/4` returns (a killed one marked as
  above). Option `:runner`, a
  `(tree, program, args, opts -> Command.run/4 result)` double for tests.
  """

  alias Factory.Capacity
  alias Factory.Ecosystems
  alias Factory.Queue.Setup
  alias Factory.Tools.Command

  @mark "factory-installing"

  @doc "Runs the dependency command `program args` in `tree` (see the moduledoc)."
  @spec run(Path.t(), String.t(), [String.t()], keyword()) ::
          {:ok, Command.result()} | {:error, term()}
  def run(tree, program, args, opts \\ []) do
    runner = Keyword.get(opts, :runner) || (&Command.run/4)

    :global.trans(
      {{:factory_managed_install, key(tree)}, self()},
      fn -> locked(tree, program, args, runner) end,
      [node()],
      :infinity
    )
  end

  defp locked(tree, program, args, runner) do
    :ok = Setup.forget(tree)
    :ok = Setup.detach(tree)
    mark = mark(tree)
    _ = if mark && File.exists?(mark), do: clean(tree, program, args)
    _ = if mark, do: File.write(mark, "")

    # An installer is a heavy command of the machine: it waits its turn when memory is tight
    # (`Factory.Capacity.heavy/2`, FAB-503.7).
    result =
      Capacity.heavy(fn ->
        runner.(tree, program, args, timeout: Ecosystems.installer_timeout())
      end)

    # A success, or a command refused before its process opened: nothing is half installed.
    _ = if mark && (success?(result) or match?({:error, _}, result)), do: File.rm(mark)
    mark_killed(result)
  end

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
        for dir <- dirs,
            path = Path.join(tree, dir),
            File.exists?(path),
            do: Setup.set_aside(path, Path.dirname(tree), Path.basename(tree))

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
