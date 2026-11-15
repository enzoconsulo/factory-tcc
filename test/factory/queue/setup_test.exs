defmodule Factory.Queue.SetupTest do
  @moduledoc """
  `Factory.Queue.Setup.refresh/4` on the project's main tree itself (FAB-503.5): the tree IS the
  root, so an Elixir tree must not "copy" `deps` and `_build` from itself (the copy removes the
  target first, which is the source). Git is real; the installer is a double.
  """

  use ExUnit.Case, async: true

  alias Factory.Queue.Setup
  alias Factory.Tools.Command

  setup do
    root = Path.join(System.tmp_dir!(), "setup-#{System.unique_integer([:positive])}")
    File.mkdir_p!(root)
    on_exit(fn -> File.rm_rf(root) end)

    git!(root, ["init", "-b", "main"])
    git!(root, ["config", "user.email", "factory@test.local"])
    git!(root, ["config", "user.name", "Factory Test"])
    write(root, ".gitignore", "deps/\n_build/\n")
    write(root, "mix.exs", "defmodule X.MixProject do\nend\n")
    write(root, "mix.lock", "%{}\n")
    git!(root, ["add", "-A"])
    git!(root, ["commit", "-m", "elixir project"])

    %{root: root}
  end

  defp git!(dir, args) do
    {:ok, %{code: 0, stdout: out}} = Command.run(dir, "git", args)
    String.trim(out)
  end

  defp write(root, path, content) do
    absolute = Path.join(root, path)
    File.mkdir_p!(Path.dirname(absolute))
    File.write!(absolute, content)
  end

  test "4. the root does not copy its deps from itself: they stay and the installer runs",
       %{root: root} do
    write(root, "deps/jason/mix.exs", "jason\n")
    write(root, "_build/test/lib/jason/ebin/x.beam", "beam\n")
    {:ok, log} = Agent.start_link(fn -> [] end)

    runner = fn dir, program, args ->
      Agent.update(log, &(&1 ++ [{dir, program, args}]))
      {:ok, %{code: 0, stdout: ""}}
    end

    # The same directory spelt another way (a trailing slash) is still the root.
    assert Setup.refresh(root, root <> "/", "main", touched: [], runner: runner) == :installed

    assert [{_dir, "mix", ["deps.get"]}] = Agent.get(log, & &1)
    assert File.read!(Path.join(root, "deps/jason/mix.exs")) == "jason\n"
    assert File.read!(Path.join(root, "_build/test/lib/jason/ebin/x.beam")) == "beam\n"
  end
end
