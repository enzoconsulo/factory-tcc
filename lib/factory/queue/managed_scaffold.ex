defmodule Factory.Queue.ManagedScaffold do
  @moduledoc """
  The one way an official scaffold asked by a builder runs (`Factory.Ecosystems.scaffold?/1`:
  `npx create-expo-app`, `mix new`, `cargo init`...), from the `run` tool of
  `Factory.Agents.Tools` (R-U15). A scaffold cannot run in the tree: the Node ones refuse a
  directory that is not empty (`_management/`), and it would write outside the task's areas. So:

    1. **The tree's lock and one limit**, those of `Factory.Queue.ManagedInstall`
       (`ManagedInstall.exclusive/3`, `Factory.Ecosystems.installer_timeout/0` counted from the
       request's start and spent by the wait for the lock too, the heavy slot of
       `Factory.Capacity.heavy/2`): with less than 30 s left
       (half the limit, if that is less) nothing runs and the request returns
       `{:error, :install_busy}`.
    2. **An empty directory of its own**, `<parent of the tree>/_scaffold/<tree name>`; a leftover
       of a previous run is set aside first (`Factory.Queue.Setup.set_aside/3`, swept later), and
       so is the directory at the end, success or not. The command runs there with `CI=1`.
    3. **Only the task's files reach the tree.** A failed or killed command copies nothing and its
       result comes back. Otherwise the scaffold's root (its one directory, if it made only one;
       the directory itself if not) is walked, without `.git/` nor the `install_dirs` of the
       command's ecosystem, and each regular file whose path passes the area rule of the `write`
       tool (`Factory.Tools.Files.allow/2`) and that the tree does not have yet is copied with
       `File.cp/2` (binary assets included). Nothing in the tree is overwritten.
    4. **The agent reads what happened**, after the command's own output: the files copied, the
       ones kept because the tree had them, the ones outside its areas (up to 40 names each), and
       what to do next.

  Options for tests: `:runner`, a `(dir, program, args, opts -> Command.run/4 result)` double;
  `:limit_ms` and `:floor_ms`, as in `Factory.Queue.ManagedInstall`.
  """

  alias Factory.Capacity
  alias Factory.Ecosystems
  alias Factory.Queue.ManagedInstall
  alias Factory.Queue.Setup
  alias Factory.Tools.Command
  alias Factory.Tools.Files

  @floor_ms 30_000
  @names 40
  @next "run the installer now; a file you need outside your areas is asked as a scope blocker"

  @doc "Runs the scaffold `program argv` for `tree`, confined to `areas` (see the moduledoc)."
  @spec run(Path.t(), String.t(), [String.t()] | String.t(), [Factory.Tasks.Area.t()], keyword()) ::
          {:ok, Command.result()} | {:error, term()}
  def run(tree, program, argv, areas, opts \\ []) do
    runner = Keyword.get(opts, :runner) || (&Command.run/4)
    limit = Keyword.get(opts, :limit_ms) || Ecosystems.installer_timeout()
    floor = Keyword.get(opts, :floor_ms) || min(@floor_ms, div(limit, 2))
    deadline = System.monotonic_time(:millisecond) + limit
    command = {program, argv, areas, runner}

    ManagedInstall.exclusive(tree, deadline - floor, fn ->
      locked(tree, command, {deadline, floor})
    end)
  end

  defp locked(tree, command, {deadline, floor}) do
    own = Path.join([Path.dirname(tree), "_scaffold", Path.basename(tree)])
    set_aside(own, tree)

    try do
      File.mkdir_p!(own)
      work = fn -> scaffold(tree, own, command, {deadline, floor}) end

      case Capacity.heavy(work, deadline: deadline - floor) do
        :deadline -> {:error, :install_busy}
        result -> result
      end
    after
      set_aside(own, tree)
    end
  end

  defp scaffold(tree, own, {program, argv, areas, runner}, {deadline, floor}) do
    left = deadline - System.monotonic_time(:millisecond)

    if left < floor do
      {:error, :install_busy}
    else
      case runner.(own, program, argv, timeout: left, env: [{"CI", "1"}]) do
        {:ok, %{code: 0, reason: :normal, stdout: out} = result} ->
          tokens = split(program) ++ split(argv)
          {:ok, %{result | stdout: out <> "\n" <> copy(tree, own, tokens, areas)}}

        # Killed by the limit: the sentence the agent reads is the installer's.
        {:ok, %{reason: :timeout} = result} ->
          {:ok, Map.put(result, :installer, true)}

        other ->
          other
      end
    end
  end

  defp copy(tree, own, tokens, areas) do
    root = root(own)
    skip = [".git" | install_dirs(tokens)]
    {inside, outside} = Enum.split_with(files(root, "", skip), &(Files.allow(areas, &1) == :ok))
    {kept, copied} = Enum.split_with(inside, &File.exists?(Path.join(tree, &1)))

    for path <- copied do
      target = Path.join(tree, path)
      File.mkdir_p!(Path.dirname(target))
      File.cp!(Path.join(root, path), target)
    end

    list("copied into the tree", copied) <>
      list("kept, already in the tree", kept) <>
      list("outside your areas, not copied", outside) <> @next <> "\n"
  end

  # The scaffold's own directory when it made only one entry and that is a directory
  # (`create-expo-app app`); the directory itself otherwise (`mix new .`).
  defp root(own) do
    case File.ls!(own) do
      [only] -> if File.dir?(Path.join(own, only)), do: Path.join(own, only), else: own
      _many -> own
    end
  end

  defp install_dirs(tokens) do
    case Ecosystems.for_scaffold(tokens) do
      %{install_dirs: dirs} -> dirs
      nil -> []
    end
  end

  # The regular files under `dir/rel`, relative to `dir`, never following a link; `skip` only at
  # the top (`node_modules/`, `.git/`).
  defp files(dir, rel, skip) do
    dir
    |> Path.join(rel)
    |> File.ls!()
    |> Enum.sort()
    |> Enum.reject(&(rel == "" and &1 in skip))
    |> Enum.flat_map(fn name ->
      path = Path.join(rel, name)

      case File.lstat(Path.join(dir, path)) do
        {:ok, %{type: :directory}} -> files(dir, path, skip)
        {:ok, %{type: :regular}} -> [path]
        _other -> []
      end
    end)
  end

  defp list(title, names) do
    {shown, rest} = Enum.split(names, @names)
    more = if rest == [], do: [], else: ["- ... and #{length(rest)} more"]

    Enum.join(["#{title} (#{length(names)}):" | Enum.map(shown, &("- " <> &1)) ++ more], "\n") <>
      "\n"
  end

  defp set_aside(own, tree) do
    _ = if File.exists?(own), do: Setup.set_aside(own, Path.dirname(tree), Path.basename(tree))
    :ok
  end

  defp split(text) when is_binary(text), do: OptionParser.split(text)
  defp split(list) when is_list(list), do: Enum.map(list, &to_string/1)
end
