defmodule Factory.Queue.InstallerTimeoutTest do
  @moduledoc """
  One installer limit (FAB-503.5): `config :factory, :installer_timeout_ms` is what both the
  installer an agent asks for (`Factory.Queue.ManagedInstall`) and the one of a worktree
  (`Factory.Queue.Setup`) run with. Not async: it changes the application environment.
  """

  use ExUnit.Case, async: false

  alias Factory.Ecosystems
  alias Factory.Queue.ManagedInstall
  alias Factory.Queue.Setup
  alias Factory.Tools.Command

  setup do
    previous = Application.fetch_env(:factory, :installer_timeout_ms)
    Application.put_env(:factory, :installer_timeout_ms, 1234)

    on_exit(fn ->
      case previous do
        {:ok, value} -> Application.put_env(:factory, :installer_timeout_ms, value)
        :error -> Application.delete_env(:factory, :installer_timeout_ms)
      end
    end)

    dir =
      Path.join(
        System.tmp_dir!(),
        "itimeout-#{System.pid()}-#{System.unique_integer([:positive])}"
      )

    File.mkdir_p!(dir)
    on_exit(fn -> File.rm_rf(dir) end)
    %{dir: dir}
  end

  test "6. the agent's installer and the worktree's run with the configured limit", %{dir: dir} do
    assert Ecosystems.installer_timeout() == 1234
    test = self()

    runner = fn _dir, program, _args, opts ->
      send(test, {:ran, program, opts[:timeout]})
      {:ok, %{code: 0, stdout: "", stderr: "", duration_ms: 1, reason: :normal}}
    end

    assert {:ok, %{code: 0}} = ManagedInstall.run(dir, "npm", ["install"], runner: runner)
    # What is left of the request's limit: the lock and the git calls before it spent a little.
    assert_received {:ran, "npm", limit}
    assert limit <= 1234 and limit > 617

    {:ok, %{code: 0}} = Command.run(dir, "git", ["init", "-b", "main"])
    File.write!(Path.join(dir, "mix.exs"), "")
    File.write!(Path.join(dir, "mix.lock"), "%{}\n")

    assert Setup.refresh(dir, dir, "main", touched: :unknown, runner: runner) == :installed
    assert_received {:ran, "mix", 1234}
  end
end
