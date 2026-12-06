defmodule Factory.Milestone.ServerTest do
  @moduledoc """
  The milestone starts the app declared in `ci.json`, waits for its port and kills the whole
  tree on any exit (FAB-705.3). Real processes, no mocks: the server is an `elixir serve.exs`
  that writes its own OS pid, launches a GRANDCHILD that writes its pid too, and then (by mode)
  listens, exits with 3 or stays silent.
  """

  # Not async: each test boots an Elixir VM and kills trees with `taskkill`; next to the async
  # suites that load stretched their own 4 s deadlines (command_owner_death_test).
  use ExUnit.Case, async: false

  alias Factory.Milestone.Server
  alias Factory.Tools.Command
  alias Factory.Tools.ProcessTree

  @moduletag :capture_log

  doctest Factory.Milestone.Server

  setup do
    root =
      Path.join([
        File.cwd!(),
        "_build",
        "test",
        "tmp",
        "serve-#{System.unique_integer([:positive])}"
      ])

    File.mkdir_p!(root)
    write_server(root)
    on_exit(fn -> kill_written_pids(root) && File.rm_rf(root) end)
    {:ok, root: root}
  end

  # --- the stand-in server -------------------------------------------------------------------

  defp windows?, do: ProcessTree.platform() == :windows

  defp write_server(root) do
    child = Path.join(root, if(windows?(), do: "child.ps1", else: "child.sh"))
    grandchild_pid = Path.join(root, "grandchild.pid")

    if windows?() do
      File.write!(
        child,
        "$PID | Out-File -Encoding ascii '#{grandchild_pid}'\nStart-Sleep -Seconds 60\n"
      )
    else
      File.write!(child, "#!/bin/sh\necho $$ > \"#{grandchild_pid}\"\nsleep 60\n")
      File.chmod!(child, 0o755)
    end

    launch =
      if windows?() do
        ~s|{System.find_executable("powershell"), ["-NoProfile", "-ExecutionPolicy", "Bypass", "-File", #{inspect(String.replace(child, "/", "\\"))}]}|
      else
        ~s|{System.find_executable("sh"), [#{inspect(child)}]}|
      end

    File.write!(Path.join(root, "serve.exs"), """
    [port | rest] = System.argv()
    mode = List.first(rest) || "listen"
    File.write!(#{inspect(Path.join(root, "server.pid"))}, System.pid())
    File.write!(#{inspect(Path.join(root, "env.txt"))}, Enum.map_join(~w(TEMP TMP TMPDIR), "\n", &System.get_env/1))
    {exe, args} = #{launch}
    Port.open({:spawn_executable, exe}, [:hide, args: args])

    case mode do
      "exit3" ->
        IO.puts("about to fail")
        System.halt(3)

      "silent" ->
        IO.puts("starting, but never listening")

      "taken" ->
        IO.puts("Error: listen EADDRINUSE: address already in use 127.0.0.1:" <> port)
        System.halt(1)

      "taken_python" ->
        IO.puts("OSError: [Errno 98] Address already in use")
        System.halt(1)

      "typeerror" ->
        IO.puts("TypeError: x is not a function")
        System.halt(1)

      "listen6" ->
        {:ok, _socket} =
          :gen_tcp.listen(String.to_integer(port), [:binary, :inet6, ip: {0, 0, 0, 0, 0, 0, 0, 1}])

        IO.puts("listening on [::1]:" <> port)

      _listen ->
        {:ok, _socket} = :gen_tcp.listen(String.to_integer(port), [:binary, ip: {127, 0, 0, 1}])
        IO.puts("listening on " <> port)
    end

    Process.sleep(:infinity)
    """)
  end

  # A raw `net` server with NO `'error'` handler on the accepted socket, that opens its port only
  # after the delay in its argument: it dies of any connection cut in its face.
  defp write_raw_node_server(root) do
    File.write!(Path.join(root, "raw.js"), """
    require("fs").writeFileSync(#{inspect(Path.join(root, "server.pid"))}, String(process.pid));
    setTimeout(() => {
      require("net")
        .createServer((socket) => socket.end())
        .listen(Number(process.env.PORT), "127.0.0.1", () => console.log("listening"));
    }, Number(process.argv[2]));
    """)
  end

  # `localhost` is whatever the resolver of the machine says: `::1` with Node 24 on Windows.
  defp write_localhost_node_server(root) do
    File.write!(Path.join(root, "local.js"), """
    require("fs").writeFileSync(#{inspect(Path.join(root, "server.pid"))}, String(process.pid));
    require("net")
      .createServer((socket) => socket.end())
      .listen(Number(process.env.PORT), "localhost", () => console.log("listening"));
    """)
  end

  defp ci_json(root, stage) do
    File.mkdir_p!(Path.join(root, "_management"))

    File.write!(
      Path.join(root, "_management/ci.json"),
      Jason.encode!(%{"stages" => [%{"name" => "tests", "command" => "mix test"}, stage]})
    )
  end

  defp serve_stage(port, mode, extra \\ %{}) do
    Map.merge(
      %{"name" => "serve", "command" => "elixir serve.exs #{port} #{mode}", "port" => port},
      extra
    )
  end

  defp free_port do
    {:ok, socket} = :gen_tcp.listen(0, ip: {127, 0, 0, 1})
    {:ok, port} = :inet.port(socket)
    :gen_tcp.close(socket)
    port
  end

  defp answers?(port),
    do: connects?({127, 0, 0, 1}, port) or connects?({0, 0, 0, 0, 0, 0, 0, 1}, port)

  defp connects?(ip, port) do
    case :gen_tcp.connect(ip, port, if(tuple_size(ip) == 8, do: [:inet6], else: []), 500) do
      {:ok, socket} ->
        :gen_tcp.close(socket)
        true

      {:error, _} ->
        false
    end
  end

  defp loopback6_free_port do
    {:ok, socket} = :gen_tcp.listen(0, [:inet6, ip: {0, 0, 0, 0, 0, 0, 0, 1}])
    {:ok, port} = :inet.port(socket)
    :gen_tcp.close(socket)
    port
  end

  defp read_pid(root, name) do
    with {:ok, text} <- File.read(Path.join(root, name)),
         {pid, _} <- text |> String.trim() |> Integer.parse() do
      pid
    else
      _ -> nil
    end
  end

  defp written_pids(root),
    do: Enum.reject([read_pid(root, "server.pid"), read_pid(root, "grandchild.pid")], &is_nil/1)

  defp kill_written_pids(root) do
    Enum.each(written_pids(root), &ProcessTree.kill/1)
    true
  end

  defp eventually(fun, deadline_ms) do
    stop = System.monotonic_time(:millisecond) + deadline_ms
    do_eventually(fun, stop)
  end

  defp do_eventually(fun, stop) do
    cond do
      fun.() ->
        true

      System.monotonic_time(:millisecond) > stop ->
        false

      true ->
        Process.sleep(50)
        do_eventually(fun, stop)
    end
  end

  # Finds the pump `Command.start/4` spawned for `owner`, suspends it for `ms` and resumes it.
  defp stall_pump_of(owner, ms) do
    case Enum.find(Process.list(), &pump_of?(&1, owner)) do
      nil ->
        Process.sleep(10)
        stall_pump_of(owner, ms)

      pump ->
        true = :erlang.suspend_process(pump)
        send(owner, {:stalled, self()})
        Process.sleep(ms)
        :erlang.resume_process(pump)
    end
  end

  defp pump_of?(pid, owner) do
    with {:initial_call, {Command, :pump, 6}} <- Process.info(pid, :initial_call),
         {:monitors, monitors} <- Process.info(pid, :monitors) do
      {:process, owner} in monitors
    else
      _ -> false
    end
  end

  defp all_dead?(pids), do: Enum.all?(pids, &(not ProcessTree.alive?(&1)))

  # Every pid the server tree wrote is dead, and stays so long enough for a late writer.
  defp assert_tree_dead(root, extra_pids \\ []) do
    assert eventually(fn -> all_dead?(written_pids(root) ++ extra_pids) end, 4_000),
           "the tree outlived the server: #{inspect(written_pids(root) ++ extra_pids)}"
  end

  # --- 1. declaration ------------------------------------------------------------------------

  describe "declared/1" do
    test "no ci.json is :none", %{root: root} do
      assert Server.declared(root) == :none
    end

    test "ci.json without a serve stage is :none", %{root: root} do
      File.mkdir_p!(Path.join(root, "_management"))
      File.write!(Path.join(root, "_management/ci.json"), ~s({"stages": []}))
      assert Server.declared(root) == :none
    end

    test "a command outside the allowlist is refused", %{root: root} do
      ci_json(root, %{"name" => "serve", "command" => "curl http://x", "port" => 4173})
      assert Server.declared(root) == {:error, {:refused, :binary_not_allowed}}
    end

    test "a port above 65535 is invalid", %{root: root} do
      ci_json(root, %{"name" => "serve", "command" => "npm run start", "port" => 70_000})
      assert Server.declared(root) == {:error, :invalid_port}
    end

    # FAB-407.16: a port that is not a positive integer breaks the schema of the whole file
    # (`Factory.Management.CiFile`), which every reader takes as absent, logged.
    @tag :capture_log
    test "a port that is not a positive integer makes the file invalid: no serve stage", %{
      root: root
    } do
      for port <- ["abc", 0, 4173.5] do
        ci_json(root, %{"name" => "serve", "command" => "npm run start", "port" => port})
        assert Server.declared(root) == :none, "port #{inspect(port)}"
      end
    end

    test "ready_timeout_ms defaults to 60 000", %{root: root} do
      ci_json(root, %{"name" => "serve", "command" => "npm run start", "port" => 4173})

      assert {:ok, %{command: "npm run start", port: 4173, ready_timeout_ms: 60_000}} =
               Server.declared(root)
    end
  end

  # --- 2. Command.start/4 and stop/1 ---------------------------------------------------------

  test "start/4 leaves the tree up; stop/1 takes all of it, twice, without mail", %{root: root} do
    port = free_port()

    assert {:ok, handle} =
             Command.start(root, "elixir", ["serve.exs", "#{port}", "listen"],
               env: [{"FACTORY_MARK", "x"}]
             )

    assert %{os_pid: os_pid, port: _, log: log, guardian: guardian} = handle
    assert is_integer(os_pid) and Process.alive?(guardian)

    assert eventually(fn -> read_pid(root, "grandchild.pid") != nil end, 30_000),
           "the grandchild never started"

    grandchild = read_pid(root, "grandchild.pid")
    assert ProcessTree.alive?(grandchild)
    assert eventually(fn -> answers?(port) end, 30_000)

    assert Command.stop(handle) == :ok
    assert eventually(fn -> all_dead?([os_pid | written_pids(root)]) end, 4_000)
    assert eventually(fn -> not answers?(port) end, 4_000)
    assert eventually(fn -> not Process.alive?(guardian) end, 1_000)
    refute File.exists?(log)

    assert Command.stop(handle) == :ok
    refute_received {_, {:data, _}}
  end

  test "start/4 keeps run/4's confinement", %{root: root} do
    assert {:error, _} = Command.start(root, "elixir", ["serve.exs"], dir: "../..")
    assert {:error, {:executable_missing, _}} = Command.start(root, "no-such-binary-xyz", [])
  end

  # --- 3. the happy path ---------------------------------------------------------------------

  test "with_server/3 hands the url to fun, returns its value and kills the tree", %{root: root} do
    port = free_port()
    ci_json(root, serve_stage(port, "listen"))

    value =
      Server.with_server(root, fn %{url: url, port: ^port} ->
        assert {:ok, socket} = :gen_tcp.connect({127, 0, 0, 1}, port, [], 1_000)
        :gen_tcp.close(socket)
        {:seen, url}
      end)

    assert value == {:seen, "http://127.0.0.1:#{port}"}
    refute answers?(port)
    assert_tree_dead(root)
  end

  # R-Z37: the app runs with a temporary directory of its own tree, removed when it stops.
  describe "the temporary directory of the app" do
    defp app_temp(root) do
      port = free_port()
      ci_json(root, serve_stage(port, "listen"))
      Server.with_server(root, fn %{port: ^port} -> app_env(root) end)
    end

    defp app_env(root), do: root |> Path.join("env.txt") |> File.read!() |> String.split(~r/\R/)

    test "TEMP, TMP and TMPDIR are one directory that exists and is not the VM's", %{root: root} do
      port = free_port()
      ci_json(root, serve_stage(port, "listen"))

      Server.with_server(root, fn _server ->
        assert [dir, dir, dir] = app_env(root)
        assert File.dir?(dir)
        refute dir == Path.dirname(Command.temp_path("x", ""))
      end)
    end

    test "two roots get different directories", %{root: root} do
      other = root <> "-b"
      File.mkdir_p!(other)
      write_server(other)
      on_exit(fn -> kill_written_pids(other) && File.rm_rf(other) end)

      assert [dir_a | _] = app_temp(root)
      assert [dir_b | _] = app_temp(other)
      refute dir_a == dir_b
    end

    test "the directory is gone once with_server/3 returns", %{root: root} do
      assert [dir | _] = app_temp(root)
      refute File.exists?(dir)
    end
  end

  # FAB-503.8 (R-Z20): `localhost` resolves to `::1` on some machines, and an app that listens there
  # is up: the url carries the address that answered, literal.
  test "an app that listens only on ::1 gets http://[::1]:N and its tree dies", %{root: root} do
    port = loopback6_free_port()
    ci_json(root, serve_stage(port, "listen6"))

    assert Server.with_server(root, fn %{url: url, port: ^port} -> {:seen, url} end) ==
             {:seen, "http://[::1]:#{port}"}

    refute answers?(port)
    assert_tree_dead(root)
  end

  test "a Node app on listen(PORT, \"localhost\") gets a url whose address accepts", %{
    root: root
  } do
    write_localhost_node_server(root)
    port = free_port()
    ci_json(root, %{"name" => "serve", "command" => "node local.js", "port" => port})

    {url, accepts} =
      Server.with_server(root, fn %{url: url, port: ^port} ->
        %URI{host: host, port: ^port} = URI.parse(url)

        {:ok, ip} =
          host
          |> String.trim_leading("[")
          |> String.trim_trailing("]")
          |> to_charlist()
          |> :inet.parse_address()

        {url, connects?(ip, port)}
      end)

    assert url in ["http://127.0.0.1:#{port}", "http://[::1]:#{port}"]
    assert accepts, "#{url} does not accept a connection"
    refute answers?(port)
  end

  # FAB-503.8 (R-Z3c): on Windows a connection to a local port still closed is not refused at
  # once, the system retries it. A probe that gives up while the retry is being accepted cuts a
  # connection the app just took, and an app with no socket error handler dies of it.
  test "an app with no socket error handler that opens its port late is ready, at any delay",
       %{root: root} do
    write_raw_node_server(root)

    outcomes =
      for delay <- 100..800//100 do
        port = free_port()
        ci_json(root, %{"name" => "serve", "command" => "node raw.js #{delay}", "port" => port})
        {delay, Server.with_server(root, fn %{port: ^port} -> {:ran, delay} end)}
      end

    assert Enum.reject(outcomes, fn {delay, value} -> value == {:ran, delay} end) == []
  end

  # FAB-503.8: the pump copies the app's output to a file; with the disk stalled it answers the
  # status request late. A late answer is a busy pump, not an app that exited.
  test "a pump stalled for 3 s while waiting still reaches the app and runs fun", %{root: root} do
    port = free_port()
    ci_json(root, serve_stage(port, "listen"))
    me = self()
    staller = spawn_link(fn -> stall_pump_of(me, 3_000) end)

    value = Server.with_server(root, fn %{port: ^port} -> {:ran, port} end)

    assert_received {:stalled, ^staller}
    assert value == {:ran, port}
    assert_tree_dead(root)
  end

  test "with no serve stage, fun gets nil and nothing starts", %{root: root} do
    assert Server.with_server(root, fn ctx -> {:ran, ctx} end) == {:ran, nil}
    refute File.exists?(Path.join(root, "server.pid"))
  end

  test "a broken declaration is inconclusive, not the delivery's fault", %{root: root} do
    ci_json(root, %{"name" => "serve", "command" => "curl http://x", "port" => 4173})

    assert {:inconclusive, result} = Server.with_server(root, fn _ -> flunk("fun ran") end)
    assert %{command: "curl http://x", exit_status: nil, output: _} = result
  end

  # --- 4. the Q13 criterion: any exit kills the tree -----------------------------------------

  test "fun raising: the same exception surfaces and the tree dies", %{root: root} do
    port = free_port()
    ci_json(root, serve_stage(port, "listen"))
    me = self()

    assert_raise RuntimeError, "boom inside the milestone", fn ->
      Server.with_server(root, fn _ctx ->
        assert eventually(fn -> read_pid(root, "grandchild.pid") != nil end, 30_000)
        send(me, {:grandchild, read_pid(root, "grandchild.pid")})
        raise "boom inside the milestone"
      end)
    end

    assert_received {:grandchild, grandchild}
    assert_tree_dead(root, [grandchild])
    refute answers?(port)
  end

  test "fun returning {:failed, _}: the value passes through and the tree dies", %{root: root} do
    port = free_port()
    ci_json(root, serve_stage(port, "listen"))

    assert {:failed, %{why: :criterion}} =
             Server.with_server(root, fn _ctx ->
               assert eventually(fn -> read_pid(root, "grandchild.pid") != nil end, 30_000)
               {:failed, %{why: :criterion}}
             end)

    assert_tree_dead(root)
    refute answers?(port)
  end

  # --- 5. the app exits before the port opens -------------------------------------------------

  test "a server that exits with 3 before listening fails the delivery", %{root: root} do
    port = free_port()
    ci_json(root, serve_stage(port, "exit3"))

    assert {:failed, %{exit_status: 3} = result} =
             Server.with_server(root, fn _ -> flunk("fun ran") end)

    assert %{command: "elixir serve.exs " <> _, refusal: nil} = result
    assert result.output =~ "about to fail"
    # The app ended on its own: its OS pid may be someone else's by now, so nothing is killed.
    # (A grandchild it orphaned is out of reach of `taskkill /T` once the leader is gone.)
    assert result.reason == :exited
  end

  # --- 6. the port never opens ----------------------------------------------------------------

  test "a server that never answers fails after ready_timeout_ms", %{root: root} do
    port = free_port()
    ci_json(root, serve_stage(port, "silent", %{"ready_timeout_ms" => 500}))

    assert {:failed, result} = Server.with_server(root, fn _ -> flunk("fun ran") end)
    assert result.output =~ "the app did not answer on port #{port} within 500 ms"
    assert %{exit_status: nil, refusal: nil} = result

    # A late writer: whatever the killed tree managed to launch is dead too.
    Process.sleep(1_500)
    assert_tree_dead(root)
  end

  # --- 7. a port someone else holds -----------------------------------------------------------

  test "a port already answering is inconclusive and nothing is killed", %{root: root} do
    {:ok, socket} = :gen_tcp.listen(0, ip: {127, 0, 0, 1})
    {:ok, port} = :inet.port(socket)
    ci_json(root, serve_stage(port, "listen"))

    assert {:inconclusive, %{reason: :port_in_use}} =
             Server.with_server(root, fn _ -> flunk("fun ran") end)

    refute File.exists?(Path.join(root, "server.pid"))
    assert {:ok, ^port} = :inet.port(socket)
    assert answers?(port)
    :gen_tcp.close(socket)
  end

  test "a port already answering only on ::1 is inconclusive and nothing is killed", %{
    root: root
  } do
    {:ok, socket} = :gen_tcp.listen(0, [:inet6, ip: {0, 0, 0, 0, 0, 0, 0, 1}])
    {:ok, port} = :inet.port(socket)
    ci_json(root, serve_stage(port, "listen"))

    assert {:inconclusive, %{reason: :port_in_use}} =
             Server.with_server(root, fn _ -> flunk("fun ran") end)

    refute File.exists?(Path.join(root, "server.pid"))
    assert answers?(port)
    :gen_tcp.close(socket)
  end

  # --- 7b. a port someone else took after the check (FAB-503.8) -------------------------------

  describe "an app that exits before answering" do
    test "with EADDRINUSE in its log is inconclusive: the port was taken", %{root: root} do
      port = free_port()
      ci_json(root, serve_stage(port, "taken"))

      assert {:inconclusive, %{reason: :port_in_use, exit_status: 1} = result} =
               Server.with_server(root, fn _ -> flunk("fun ran") end)

      assert result.output =~ "EADDRINUSE"
      assert %{command: "elixir serve.exs " <> _, refusal: nil} = result
    end

    test "with Python's busy-port wording is inconclusive too", %{root: root} do
      port = free_port()
      ci_json(root, serve_stage(port, "taken_python"))

      assert {:inconclusive, %{reason: :port_in_use, exit_status: 1}} =
               Server.with_server(root, fn _ -> flunk("fun ran") end)
    end

    test "with any other message still fails the delivery", %{root: root} do
      port = free_port()
      ci_json(root, serve_stage(port, "typeerror"))

      assert {:failed, %{reason: :exited, exit_status: 1} = result} =
               Server.with_server(root, fn _ -> flunk("fun ran") end)

      assert result.output =~ "TypeError: x is not a function"
    end

    test "with EADDRINUSE: the needs_app criteria are inconclusive, :environment", %{root: root} do
      port = free_port()
      ci_json(root, serve_stage(port, "taken"))

      criteria = [
        %{text: "the app answers", command: "elixir -e \"IO.puts(1)\"", needs_app: true},
        %{text: "the page loads", command: "elixir -e \"IO.puts(2)\"", needs_app: true}
      ]

      results = Server.run_criteria(criteria, root, probe_ms: 50, stop_wait_ms: 500)

      assert Enum.map(results, &{&1.state, &1.class}) == [
               {:inconclusive, :environment},
               {:inconclusive, :environment}
             ]

      assert Enum.all?(results, &(&1.output =~ "EADDRINUSE"))
    end
  end

  # --- 8. the owner dies in the middle of fun -------------------------------------------------

  test "an owner killed inside fun takes the tree with it (the guardian)", %{root: root} do
    port = free_port()
    ci_json(root, serve_stage(port, "listen"))
    me = self()

    owner =
      spawn(fn ->
        Server.with_server(root, fn _ctx ->
          send(me, :ready)
          Process.sleep(:infinity)
        end)
      end)

    assert_receive :ready, 60_000
    assert eventually(fn -> read_pid(root, "grandchild.pid") != nil end, 30_000)
    pids = written_pids(root)
    assert Enum.all?(pids, &ProcessTree.alive?/1)

    Process.exit(owner, :kill)

    # 10 s, not 4: under a loaded machine `taskkill` and `tasklist` each take seconds.
    assert eventually(fn -> all_dead?(pids) end, 10_000), "the tree outlived its owner"
    assert eventually(fn -> not answers?(port) end, 4_000)
  end
end
