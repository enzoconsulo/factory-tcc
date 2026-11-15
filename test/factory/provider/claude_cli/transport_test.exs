defmodule Factory.Provider.ClaudeCLI.TransportTest do
  # FAB-305.4 (R-F1): no tool call is cut by the client before the machine's own limit.
  #
  # The `claude` CLI gives every POST to an MCP HTTP server its own timer: the `timeout` of the
  # server's entry in `--mcp-config` (when >= 1000 ms), else `MCP_TOOL_TIMEOUT`, else 60 000 ms.
  # These tests never wait 60 s of clock: they read the limit a CLI-like client would take from
  # the configuration and check the machine-side guarantees around it.
  use ExUnit.Case, async: false

  alias Factory.Ecosystems
  alias Factory.Provider.ClaudeCLI
  alias Factory.Provider.ClaudeCLI.ToolServer
  alias Factory.Provider.Request
  alias Factory.Provider.Usage
  alias Factory.Tools.Command

  @moduletag :capture_log

  # The proven default of CLI 2.1.325 (`ja = 60000`) when the server entry has no `timeout`.
  @cli_default_ms 60_000

  setup_all do
    {:ok, _} = Application.ensure_all_started(:inets)
    :ok
  end

  setup do
    base = Path.join(System.tmp_dir!(), "transport-#{System.unique_integer([:positive])}")
    root = Path.join(base, "project")
    File.mkdir_p!(root)
    on_exit(fn -> File.rm_rf(base) end)
    %{root: root}
  end

  defp open!(root, tools, opts \\ []) do
    {:ok, session} = ToolServer.open([root: root, tools: tools] ++ opts)
    on_exit(fn -> ToolServer.close(session) end)
    session
  end

  defp machine_max, do: max(Command.default_timeout(), Ecosystems.installer_timeout())

  # A client that behaves like the CLI: the limit of one `tools/call` POST is the `timeout` of
  # the server entry when it is >= 1000, else the CLI default.
  defp cli_like_limit(config_json) do
    entry = config_json |> Jason.decode!() |> get_in(["mcpServers", ToolServer.server_name()])

    case entry["timeout"] do
      limit when is_integer(limit) and limit >= 1000 -> limit
      _missing -> @cli_default_ms
    end
  end

  defp cli_like_call(session, name, arguments) do
    limit = cli_like_limit(ToolServer.mcp_config(session))

    body =
      Jason.encode!(%{
        "jsonrpc" => "2.0",
        "id" => 1,
        "method" => "tools/call",
        "params" => %{"name" => name, "arguments" => arguments}
      })

    http = {String.to_charlist(session.url), [], ~c"application/json", body}
    {:ok, {{_, 200, _}, _, raw}} = :httpc.request(:post, http, [timeout: limit], [])
    {limit, raw |> to_string() |> Jason.decode!() |> get_in(["result"])}
  end

  describe "the client's limit comes from the machine's (contract 1)" do
    test "mcp_config/1 carries an integer timeout above every limit the machine gives", %{
      root: root
    } do
      session = open!(root, %{"read" => fn _, _ -> {:ok, "x"} end})

      entry =
        session
        |> ToolServer.mcp_config()
        |> Jason.decode!()
        |> get_in(["mcpServers", ToolServer.server_name()])

      assert entry["type"] == "http"
      assert entry["url"] == session.url
      assert is_integer(entry["timeout"])
      assert entry["timeout"] > machine_max()
      assert entry["timeout"] == ToolServer.call_timeout_ms()
      assert ToolServer.call_timeout_ms() == machine_max() + 30_000
    end

    test "a CLI-like client reads the contract's limit, not 60 s, and a call runs through it",
         %{root: root} do
      session = open!(root, %{"read" => fn args, _ -> {:ok, "read #{args["path"]}"} end})

      {limit, result} = cli_like_call(session, "read", %{"path" => "a.txt"})

      refute limit == @cli_default_ms
      assert limit == ToolServer.call_timeout_ms()
      assert limit > machine_max()
      assert %{"isError" => false, "content" => [%{"text" => "read a.txt"}]} = result
    end
  end

  describe "one `run` at a time per root (contract 3)" do
    defp post_call(session, id, name, arguments) do
      body =
        Jason.encode!(%{
          "jsonrpc" => "2.0",
          "id" => id,
          "method" => "tools/call",
          "params" => %{"name" => name, "arguments" => arguments}
        })

      http = {String.to_charlist(session.url), [], ~c"application/json", body}
      {:ok, {{_, 200, _}, _, raw}} = :httpc.request(:post, http, [timeout: 20_000], [])
      raw |> to_string() |> Jason.decode!()
    end

    defp now, do: System.monotonic_time(:millisecond)

    test "two simultaneous runs never overlap; a read in the middle does not wait", %{
      root: root
    } do
      {:ok, log} = Agent.start_link(fn -> [] end)

      ran = fn args, _ ->
        start = now()
        Process.sleep(400)
        Agent.update(log, &[{:run, args["args"], start, now()} | &1])
        {:ok, %{code: 0, stdout: "ok", reason: :normal}}
      end

      read = fn _, _ ->
        Agent.update(log, &[{:read, now()} | &1])
        {:ok, "x"}
      end

      session =
        open!(root, %{"run" => ran, "read" => read},
          run_prefixes: ["probe"],
          max_actions: 10
        )

      t0 = now()
      first = Task.async(fn -> post_call(session, 1, "run", %{"program" => "probe a"}) end)
      second = Task.async(fn -> post_call(session, 2, "run", %{"program" => "probe b"}) end)
      Process.sleep(100)

      assert %{"result" => %{"isError" => false}} =
               post_call(session, 3, "read", %{"path" => "x"})

      read_back = now()

      assert %{"result" => %{"isError" => false}} = Task.await(first, 20_000)
      assert %{"result" => %{"isError" => false}} = Task.await(second, 20_000)

      entries = Agent.get(log, & &1)
      runs = for {:run, _args, start, stop} <- entries, do: {start, stop}
      assert [{s1, e1}, {s2, e2}] = Enum.sort(runs)
      assert e1 <= s2, "the two runs overlapped: #{inspect(runs)}"
      assert s1 < e1 and s2 < e2

      # The read came back while the first run was still running.
      assert read_back < e1, "the read waited for the run (t0=#{t0}): #{inspect(entries)}"
    end
  end

  describe "an answer the client did not receive is recorded (contract 4)" do
    def forward(name, measurements, metadata, pid),
      do: send(pid, {:telemetry, name, measurements, metadata})

    setup do
      id = "transport-abandoned-#{System.unique_integer([:positive])}"

      :telemetry.attach(
        id,
        [:factory, :tool_server, :abandoned],
        &__MODULE__.forward/4,
        self()
      )

      on_exit(fn -> :telemetry.detach(id) end)
      :ok
    end

    # Sends a `tools/call` over a raw socket and closes it before the answer: what the CLI does
    # when its own timer fires.
    defp call_and_hang_up(%{url: url}, name, arguments) do
      %URI{host: host, port: port, path: path} = URI.parse(url)

      body =
        Jason.encode!(%{
          "jsonrpc" => "2.0",
          "id" => 9,
          "method" => "tools/call",
          "params" => %{"name" => name, "arguments" => arguments}
        })

      request =
        "POST #{path} HTTP/1.1\r\nHost: #{host}:#{port}\r\n" <>
          "Content-Type: application/json\r\nContent-Length: #{byte_size(body)}\r\n\r\n" <> body

      {:ok, socket} = :gen_tcp.connect(String.to_charlist(host), port, [:binary, active: false])
      :ok = :gen_tcp.send(socket, request)
      :ok = :gen_tcp.close(socket)
    end

    defp wait_until(fun, deadline_ms \\ 5_000) do
      stop = System.monotonic_time(:millisecond) + deadline_ms
      poll(fun, stop)
    end

    defp poll(fun, stop) do
      cond do
        fun.() -> :ok
        System.monotonic_time(:millisecond) > stop -> flunk("condition never held")
        true -> Process.sleep(50) && poll(fun, stop)
      end
    end

    test "the call is marked abandoned, the event goes out; a delivered call is not", %{
      root: root
    } do
      slow = fn args, _ ->
        if args["path"] == "slow", do: Process.sleep(600)
        {:ok, "late answer"}
      end

      session = open!(root, %{"read" => slow})

      assert %{"isError" => false} =
               elem(cli_like_call(session, "read", %{"path" => "fast"}), 1)

      call_and_hang_up(session, "read", %{"path" => "slow"})

      wait_until(fn -> Enum.any?(ToolServer.calls(session), & &1.abandoned) end)

      assert [delivered, abandoned] = ToolServer.calls(session)
      assert delivered.abandoned == false
      assert delivered.arguments == %{"path" => "fast"}
      assert abandoned.abandoned == true
      assert abandoned.arguments == %{"path" => "slow"}
      refute Map.has_key?(abandoned, :ref)

      assert_receive {:telemetry, [:factory, :tool_server, :abandoned], %{duration_ms: ms},
                      %{tool: "read", root: ^root}},
                     2_000

      assert ms >= 500
    end
  end

  describe "chat/2 with an abandoned call returns a transport error (contract 4)" do
    setup %{root: root} do
      original = Application.get_env(:factory, :claude_cli)

      on_exit(fn ->
        if original,
          do: Application.put_env(:factory, :claude_cli, original),
          else: Application.delete_env(:factory, :claude_cli)
      end)

      %{root: root}
    end

    @result ~s({"type":"result","subtype":"success","is_error":false,"duration_ms":10,) <>
              ~s("result":"done","usage":{"input_tokens":10,"cache_creation_input_tokens":0,) <>
              ~s("cache_read_input_tokens":0,"output_tokens":5}})

    # A fake CLI that calls `read` on the server named by `--mcp-config`, hangs up before the
    # answer (the CLI's own timer), waits for the server to finish, and ends the session normally.
    defp hanging_up_cli(root) do
      if match?({:win32, _}, :os.type()) do
        script = Path.join(root, "hangup.ps1")

        File.write!(script, """
        $all = $args
        $i = [Array]::IndexOf($all, '--mcp-config')
        $cfg = Get-Content -Raw $all[$i + 1] | ConvertFrom-Json
        $url = [Uri]$cfg.mcpServers.factory.url
        $body = '{"jsonrpc":"2.0","id":7,"method":"tools/call","params":{"name":"read","arguments":{"path":"slow"}}}'
        $req = "POST $($url.AbsolutePath) HTTP/1.1`r`nHost: $($url.Authority)`r`nContent-Type: application/json`r`nContent-Length: $($body.Length)`r`n`r`n$body"
        $c = New-Object Net.Sockets.TcpClient($url.Host, $url.Port)
        $s = $c.GetStream()
        $b = [Text.Encoding]::ASCII.GetBytes($req)
        $s.Write($b, 0, $b.Length)
        $s.Flush()
        $c.Close()
        Start-Sleep -Seconds 2
        [Console]::Out.WriteLine('#{@result}')
        """)

        ~s(powershell -NoProfile -ExecutionPolicy Bypass -File "#{String.replace(script, "/", "\\")}")
      else
        exs = Path.join(root, "hangup.exs")

        File.write!(exs, """
        args = System.argv()
        i = Enum.find_index(args, &(&1 == "--mcp-config"))
        cfg = args |> Enum.at(i + 1) |> File.read!() |> :json.decode()
        %URI{host: host, port: port, path: path} = URI.parse(cfg["mcpServers"]["factory"]["url"])
        body = ~s({"jsonrpc":"2.0","id":7,"method":"tools/call","params":{"name":"read","arguments":{"path":"slow"}}})
        req = "POST \#{path} HTTP/1.1\\r\\nHost: \#{host}:\#{port}\\r\\nContent-Type: application/json\\r\\nContent-Length: \#{byte_size(body)}\\r\\n\\r\\n" <> body
        {:ok, s} = :gen_tcp.connect(String.to_charlist(host), port, [:binary, active: false])
        :ok = :gen_tcp.send(s, req)
        :gen_tcp.close(s)
        Process.sleep(2_000)
        IO.puts(~S(#{@result}))
        """)

        script = Path.join(root, "hangup.sh")
        File.write!(script, "#!/bin/sh\nexec elixir \"#{exs}\" \"$@\"\n")
        File.chmod!(script, 0o755)
        script
      end
    end

    test "the session's answer is replaced by {:tool_transport, _}, with its usage kept", %{
      root: root
    } do
      Application.put_env(:factory, :claude_cli, hanging_up_cli(root))

      slow = fn _args, _ ->
        Process.sleep(800)
        {:ok, "late answer"}
      end

      request = %Request{role: "reviewer", model: "haiku", vocabulary: ["read"], messages: []}

      assert {:error, {:with_usage, {:tool_transport, text}, %Usage{output_tokens: 5}}} =
               ClaudeCLI.chat(request, root: root, tools: %{"read" => slow}, timeout: 60_000)

      assert text =~ "read"
      assert text =~ "#{div(ToolServer.call_timeout_ms(), 1000)} s"
    end
  end

  describe "the session that may install has the installer's time on top (contract 2)" do
    defp served(root, prefixes) do
      run = fn _, _ -> {:ok, %{code: 0, stdout: "", reason: :normal}} end
      session = open!(root, %{"run" => run}, run_prefixes: prefixes)
      %{session: session, config: "unused.json"}
    end

    test "with run served and an installer among the prefixes, the wall adds the installer's",
         %{root: root} do
      base = ClaudeCLI.default_timeout()
      installer = Ecosystems.installer_timeout()

      assert ClaudeCLI.session_timeout([], served(root, ["npm test", "npm ci"])) ==
               base + installer

      assert ClaudeCLI.session_timeout([], served(root, ["npm test", "git status"])) == base
      assert ClaudeCLI.session_timeout([], nil) == base

      assert ClaudeCLI.session_timeout([timeout: 5_000], served(root, ["npm ci"])) == 5_000
    end

    test "an installer prefix with run NOT served does not lengthen the session", %{root: root} do
      session = open!(root, %{"read" => fn _, _ -> {:ok, "x"} end}, run_prefixes: ["npm ci"])

      assert ClaudeCLI.session_timeout([], %{session: session, config: "unused.json"}) ==
               ClaudeCLI.default_timeout()
    end
  end
end
