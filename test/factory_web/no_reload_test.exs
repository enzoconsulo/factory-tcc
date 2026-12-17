defmodule FactoryWeb.NoReloadTest do
  @moduledoc """
  R-F8b / FAB-704.7: `FACTORY_NO_RELOAD=1` brings the dev app up WITHOUT recompiling by hand.

  `code_reloader` is compile env of the endpoint (`Application.compile_env`): a value that
  changes between the compile and the boot stops the boot (`has a different value set ...
  during runtime compared to compile time`), and touching the endpoint does not help, the check
  runs before. So `code_reloader` stays `true` in dev, and what the variable turns off is read at
  RUNTIME: the watchers, the live reload, and the `:reload_requests` switch of
  `FactoryWeb.CodeReloaderSwitch`, the plug the endpoint mounts in the place of
  `Phoenix.CodeReloader`.

  The first describe proves the switch in this process; the second boots the real dev build in a
  temporary `MIX_BUILD_PATH`, compiled without the variable, alternating it, and reads on the
  call stack whether a request reaches `Phoenix.CodeReloader.call/2`: with the reloader's server
  suspended, a request that goes through the reloader hangs inside it, and one that does not
  finishes.
  """

  use ExUnit.Case, async: false

  alias Factory.Canary
  alias Factory.RawFile
  alias FactoryWeb.CodeReloaderSwitch

  describe "CodeReloaderSwitch" do
    setup do
      previous = Application.fetch_env(:factory, :reload_requests)

      on_exit(fn ->
        case previous do
          {:ok, value} -> Application.put_env(:factory, :reload_requests, value)
          :error -> Application.delete_env(:factory, :reload_requests)
        end
      end)
    end

    # The `:reloader` option is called by `Phoenix.CodeReloader.call/2` and by nothing else, so
    # its message says whether the request went through the reloader.
    defp request_through_switch do
      test = self()
      reloader = fn endpoint, _opts -> send(test, {:reloaded, endpoint}) && :ok end
      opts = CodeReloaderSwitch.init(reloader: reloader)

      Plug.Test.conn(:get, "/")
      |> Plug.Conn.put_private(:phoenix_endpoint, FactoryWeb.Endpoint)
      |> CodeReloaderSwitch.call(opts)
    end

    test "reload_requests false: the request never reaches Phoenix.CodeReloader" do
      Application.put_env(:factory, :reload_requests, false)

      conn = request_through_switch()

      refute conn.halted
      refute_received {:reloaded, _}
    end

    test "reload_requests true, or absent: the request goes through Phoenix.CodeReloader" do
      for setting <- [true, :absent] do
        if setting == :absent,
          do: Application.delete_env(:factory, :reload_requests),
          else: Application.put_env(:factory, :reload_requests, setting)

        request_through_switch()

        assert_received {:reloaded, FactoryWeb.Endpoint}
      end
    end
  end

  describe "the dev build, compiled without FACTORY_NO_RELOAD" do
    @describetag timeout: 600_000

    setup do
      build = Path.join(System.tmp_dir!(), "no_reload_#{System.unique_integer([:positive])}")
      # Raw (FAB-503.5): the dev build is thousands of files; through file_server_2 the copy and
      # the removal queued every other test. The canary's raw walk skips only `_build`, `deps`,
      # `.git` and `node_modules`, names a build does not hold.
      :ok = Canary.copy_tree(Path.expand("../../_build/dev", __DIR__), build)
      probe = Path.join(build, "no_reload_probe.exs")
      File.write!(probe, probe_script())
      on_exit(fn -> RawFile.rm_rf(build) end)
      %{build: build, probe: probe}
    end

    test "boots with and without the variable, alternating, with no --force", ctx do
      assert {_, 0} = mix(ctx, ["compile"], nil)

      assert {with_var, 0} = mix(ctx, ["run", "--no-start", ctx.probe], "1")
      assert with_var =~ "request=finished"

      assert {without_var, 0} = mix(ctx, ["run", "--no-start", ctx.probe], nil)
      assert without_var =~ "request=blocked_in_reloader"

      assert {again, 0} = mix(ctx, ["run", "--no-start", ctx.probe], "1")
      assert again =~ "request=finished"
    end
  end

  defp mix(ctx, args, no_reload) do
    env = [
      {"MIX_ENV", "dev"},
      {"MIX_BUILD_PATH", ctx.build},
      {"FACTORY_NO_RELOAD", no_reload}
    ]

    System.cmd(System.find_executable("mix"), args,
      cd: Path.expand("../..", __DIR__),
      env: env,
      stderr_to_stdout: true
    )
  end

  # Runs in the dev build: starts the endpoint alone (no Repo, no Oban, no server), suspends
  # `Phoenix.CodeReloader.Server` and makes one request. Through the reloader it hangs in the
  # server's `GenServer.call`, with `Phoenix.CodeReloader.call/2` on its stack; without it, it
  # finishes (a 404 here, rescued: the route does not matter, the path through the plugs does).
  defp probe_script do
    """
    {:ok, _} = Application.ensure_all_started(:phoenix)
    {:ok, _} = FactoryWeb.Endpoint.start_link()
    :ok = :sys.suspend(Phoenix.CodeReloader.Server)

    task =
      Task.async(fn ->
        try do
          FactoryWeb.Endpoint.call(Plug.Test.conn(:get, "/__no_reload_probe"), [])
        rescue
          _ -> :ok
        catch
          _, _ -> :ok
        end

        :done
      end)

    verdict =
      case Task.yield(task, 5_000) do
        {:ok, :done} ->
          "finished"

        nil ->
          {:current_stacktrace, stack} = Process.info(task.pid, :current_stacktrace)

          if Enum.any?(stack, &match?({Phoenix.CodeReloader, :call, 2, _}, &1)),
            do: "blocked_in_reloader",
            else: "blocked_elsewhere \#{inspect(stack)}"
      end

    IO.puts("request=\#{verdict}")
    """
  end
end
