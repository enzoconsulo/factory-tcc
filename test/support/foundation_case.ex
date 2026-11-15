defmodule Factory.FoundationCase do
  @moduledoc """
  The helpers of the foundation proof (`test/factory/foundation/`, FAB-506.2): the cell a test
  proves (`cell/2`, `record!/3`), the installer doubles a sheet of `Factory.Foundation`
  describes, the blocks of a scripted builder, the local npm packages and the census of a
  dependency directory.

  Imported by the scenario files, which `use Factory.QueueWorkerCase` (not a case template of
  its own: the queue's is the ground of every scenario that goes through the worker).

  `record!/3` appends the cell to the file named by `FACTORY_FOUNDATION_LEDGER`, when it is set:
  that is how `mix factory.foundation` prints the degree of each cell it ran.
  """

  import ExUnit.Callbacks, only: [on_exit: 1]

  alias Factory.Foundation
  alias Factory.Provider.Fake
  alias Factory.Tools.Command

  @ledger "FACTORY_FOUNDATION_LEDGER"

  @doc "The name of a cell in a test title: `P1 [node, double]`."
  @spec cell(Foundation.sheet() | :any, Foundation.scenario()) :: String.t()
  def cell(:any, scenario), do: "#{label(scenario)} [any ecosystem, double]"

  def cell(sheet, scenario),
    do: "#{label(scenario)} [#{sheet.id}, #{degree_name(Foundation.degree(sheet, scenario))}]"

  defp label(scenario), do: scenario |> Atom.to_string() |> String.upcase()

  defp degree_name(:real), do: "real"
  defp degree_name(:double), do: "double"
  defp degree_name({:na, _}), do: "n/a"

  @doc "Writes the passed cell in the ledger of `mix factory.foundation` (a no-op without it)."
  @spec record!(Foundation.scenario(), atom(), :real | :double) :: :ok
  def record!(scenario, ecosystem, degree) do
    case System.get_env(@ledger) do
      nil -> :ok
      "" -> :ok
      file -> File.write!(file, "#{scenario}\t#{ecosystem}\t#{degree}\n", [:append])
    end
  end

  @doc "Puts the queue's `TestProvider` as the configured provider until the test ends."
  @spec test_provider!() :: :ok
  def test_provider! do
    before = Application.get_env(:factory, :provider)
    Application.put_env(:factory, :provider, Factory.QueueWorkerCase.TestProvider)

    on_exit(fn ->
      case before do
        nil -> Application.delete_env(:factory, :provider)
        module -> Application.put_env(:factory, :provider, module)
      end

      Application.delete_env(:factory, :test_needle)
    end)
  end

  @doc "Sets the application env `key` to `value` until the test ends."
  @spec put_env!(atom(), term()) :: :ok
  def put_env!(key, value) do
    previous = Application.fetch_env(:factory, key)
    Application.put_env(:factory, key, value)

    on_exit(fn ->
      case previous do
        {:ok, old} -> Application.put_env(:factory, key, old)
        :error -> Application.delete_env(:factory, key)
      end
    end)
  end

  @doc "A fresh directory under the temp dir, removed when the test ends."
  @spec base!(String.t()) :: Path.t()
  def base!(prefix) do
    base =
      Path.join(
        System.tmp_dir!(),
        "fnd-#{prefix}-#{System.pid()}-#{System.unique_integer([:positive])}"
      )

    File.mkdir_p!(base)
    on_exit(fn -> File.rm_rf(base) end)
    base
  end

  @doc "A real repository at `root`, committed with `files`."
  @spec repo!(Path.t(), %{String.t() => String.t()}) :: Path.t()
  def repo!(root, files) do
    File.mkdir_p!(root)
    git!(root, ["init", "-b", "main"])
    git!(root, ["config", "user.email", "factory@test.local"])
    git!(root, ["config", "user.name", "Factory Test"])
    Enum.each(files, fn {path, content} -> write!(root, path, content) end)
    git!(root, ["add", "-A"])
    git!(root, ["commit", "-m", "initial"])
    root
  end

  @doc "Runs git in `dir`; raises unless it exits 0. Returns the trimmed output."
  @spec git!(Path.t(), [String.t()]) :: String.t()
  def git!(dir, args) do
    {:ok, %{code: 0, stdout: out}} = Command.run(dir, "git", args)
    String.trim(out)
  end

  @doc "Writes `content` at `path` under `root`, creating the directories."
  @spec write!(Path.t(), String.t(), String.t()) :: :ok
  def write!(root, path, content) do
    absolute = Path.join(root, path)
    File.mkdir_p!(Path.dirname(absolute))
    File.write!(absolute, content)
  end

  @doc "The options of a dispatch in `:worktree` under `base`."
  @spec wt_opts(Path.t(), keyword()) :: keyword()
  def wt_opts(base, extra \\ []) do
    [
      isolation: :worktree,
      worktree_base: Path.join(base, "wt"),
      free_mb: fn _ -> {:ok, 100_000} end,
      gate_attempts: 1,
      gate_sleep_ms: 1
    ] ++ extra
  end

  @doc """
  The installer double of the MACHINE (`:setup_runner`, three arguments) for `sheet`: writes the
  sheet's `double` files in the directory it is called in. Returns `{runner, calls}`.
  """
  @spec setup_double(Foundation.sheet()) :: {function(), (-> non_neg_integer())}
  def setup_double(sheet) do
    {:ok, calls} = Agent.start_link(fn -> 0 end)

    runner = fn dir, _program, _args ->
      Agent.update(calls, &(&1 + 1))
      Enum.each(sheet.double, fn {path, content} -> write!(dir, path, content) end)
      {:ok, %{code: 0, stdout: "", stderr: "", duration_ms: 1, reason: :normal}}
    end

    {runner, fn -> Agent.get(calls, & &1) end}
  end

  @doc """
  The installer double of the AGENT (`:run_runner`, four arguments, what `Command.run/4` takes)
  for `sheet`: writes the sheet's lockfile and `double` files in the tree and tells `test`
  `{:installed, tokens, timeout, marked?}`, where `marked?` says whether the mark of a managed
  install (`factory-installing`, on git's side of the tree) was there while it ran.
  """
  @spec run_double(Foundation.sheet(), pid()) :: function()
  def run_double(sheet, test) do
    fn tree, program, args, opts ->
      send(test, {:installed, [program | args], opts[:timeout], installing?(tree)})
      {lockfile, content} = sheet.lockfile
      write!(tree, lockfile, content)
      Enum.each(sheet.double, fn {path, text} -> write!(tree, path, text) end)
      {:ok, %{code: 0, stdout: "installed", stderr: "", duration_ms: 1, reason: :normal}}
    end
  end

  @doc "Is the mark of a managed install on git's side of `tree`?"
  @spec installing?(Path.t()) :: boolean()
  def installing?(tree) do
    case Command.run(tree, "git", ["rev-parse", "--git-path", "factory-installing"]) do
      {:ok, %{code: 0, stdout: out}} -> File.exists?(Path.expand(String.trim(out), tree))
      _other -> false
    end
  end

  @doc "A `write` tool call of a scripted agent."
  @spec write_block(String.t(), String.t(), String.t()) :: map()
  def write_block(id, path, content),
    do: %{
      type: :tool_use,
      id: id,
      name: "write",
      arguments: %{"path" => path, "content" => content}
    }

  @doc "A `run` tool call of a scripted agent, `[program | args]`."
  @spec run_block(String.t(), [String.t()]) :: map()
  def run_block(id, [program | args]),
    do: %{
      type: :tool_use,
      id: id,
      name: "run",
      arguments: %{"program" => program, "args" => args}
    }

  @doc "A whole builder session: the `blocks` in one turn, then the end of the turn."
  @spec builder_script(list()) :: [term()]
  def builder_script(blocks),
    do: [Fake.response(blocks: blocks, stop_reason: :tool_use), Fake.response()]

  @doc """
  Packs the local packages `names` (each with a `bin` of its own name) with the real `npm pack`
  into `base/pkgs`, and points npm's cache at `base/cache`, offline, until the test ends.
  Returns the directory of the tarballs.
  """
  @spec npm_packages!(Path.t(), [String.t()]) :: Path.t()
  def npm_packages!(base, names) do
    env = %{
      "npm_config_cache" => Path.join(base, "cache"),
      "npm_config_update_notifier" => "false",
      "npm_config_offline" => "true"
    }

    previous = Map.new(env, fn {name, _} -> {name, System.get_env(name)} end)
    System.put_env(env)

    on_exit(fn ->
      Enum.each(previous, fn
        {name, nil} -> System.delete_env(name)
        {name, value} -> System.put_env(name, value)
      end)
    end)

    pkgs = Path.join(base, "pkgs")
    File.mkdir_p!(pkgs)

    for name <- names do
      src = Path.join([base, "src", name])

      write!(
        src,
        "package.json",
        ~s({"name": "#{name}", "version": "1.0.0", "bin": {"#{name}": "cli.js"}})
      )

      write!(src, "cli.js", "#!/usr/bin/env node\nconsole.log('#{name} ok')\n")
      {:ok, %{code: 0}} = Command.run(src, "npm", ["pack", "--pack-destination", pkgs])
    end

    pkgs
  end

  @doc "Copies the tarballs `pkgs` to `dir/pkgs` (where a `file:../pkgs/` reference resolves)."
  @spec beside!(Path.t(), Path.t()) :: :ok
  def beside!(pkgs, dir) do
    File.mkdir_p!(dir)
    {:ok, _} = File.cp_r(pkgs, Path.join(dir, "pkgs"))
    :ok
  end

  @doc """
  The census of a dependency directory: every regular file under it (links not followed, so a
  tree's junction counts as nothing) and the names in its `.bin`, if any.
  """
  @spec census(Path.t()) :: %{files: [String.t()], bin: [String.t()]}
  def census(dir) do
    bin =
      case File.ls(Path.join(dir, ".bin")) do
        {:ok, names} -> Enum.sort(names)
        {:error, _} -> []
      end

    %{files: dir |> files("") |> Enum.sort(), bin: bin}
  end

  defp files(dir, prefix) do
    case File.ls(dir) do
      {:ok, names} -> Enum.flat_map(names, &entry(Path.join(dir, &1), prefix <> &1))
      {:error, _} -> []
    end
  end

  defp entry(path, name) do
    case File.lstat(path) do
      {:ok, %File.Stat{type: :directory}} -> files(path, name <> "/")
      {:ok, %File.Stat{type: :regular}} -> [name]
      _link -> []
    end
  end
end
