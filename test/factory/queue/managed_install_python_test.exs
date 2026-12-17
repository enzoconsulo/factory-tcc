defmodule Factory.Queue.ManagedInstallPythonTest do
  @moduledoc """
  `Factory.Queue.ManagedInstall` with the real `uv` and `python` (R-U16): a `python -m pip`
  asked in a tree with no `.venv` creates the tree's environment first (`uv venv --seed`; the
  seed downloads `pip` the first time, then it comes from `uv`'s cache), and the tree's `python`,
  activated, is the one inside the tree, never the system's.
  """

  use ExUnit.Case, async: true

  @moduletag :uv
  @moduletag timeout: 300_000

  if is_nil(System.find_executable("uv")) do
    @moduletag skip: "uv is not in the PATH: the tree's environment cannot be created"
  end

  alias Factory.Queue.ManagedInstall
  alias Factory.Tools.Command

  @prefix ["-c", "import sys; print(sys.prefix)"]

  setup do
    tree =
      Path.join(
        System.tmp_dir!(),
        "minst-py-#{System.pid()}-#{System.unique_integer([:positive])}"
      )

    File.mkdir_p!(tree)
    on_exit(fn -> File.rm_rf(tree) end)
    {:ok, %{code: 0}} = Command.run(tree, "git", ["init", "-b", "main"])
    %{tree: tree}
  end

  test "i. pip asked in a tree with no .venv lands in the tree's own environment", %{tree: tree} do
    test = self()

    # The real runner; for `python` it also asks, with the options the installer got, which
    # interpreter that is (the system's one would answer `--help` just as well).
    runner = fn dir, program, args, opts ->
      if program == "python", do: send(test, {:prefix, Command.run(dir, "python", @prefix, opts)})
      Command.run(dir, program, args, opts)
    end

    assert {:ok, %{code: 0}} =
             ManagedInstall.run(tree, "python", ["-m", "pip", "install", "--help"],
               runner: runner
             )

    assert_received {:prefix, {:ok, %{code: 0, stdout: installer_prefix}}}
    assert inside?(installer_prefix, tree), "the installer's python was #{installer_prefix}"

    assert {:ok, %{code: 0, stdout: prefix}} =
             Command.run(tree, "python", @prefix, activate: true)

    assert inside?(prefix, tree), "python ran from #{prefix}"
  end

  defp inside?(prefix, tree), do: String.starts_with?(fold(prefix), fold(tree))

  defp fold(path),
    do: path |> String.trim() |> Path.expand() |> String.replace("\\", "/") |> String.downcase()
end
