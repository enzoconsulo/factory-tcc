defmodule Factory.Provider.ClaudeCLI.ToolServerTest do
  use ExUnit.Case, async: true

  alias Factory.Agents.Loop
  alias Factory.Agents.Tools, as: AgentTools
  alias Factory.Provider.ClaudeCLI
  alias Factory.Provider.ClaudeCLI.ToolServer
  alias Factory.Provider.Request
  alias Factory.Provider.Response
  alias Factory.Tools.CatalogEntry
  alias Factory.Tools.Confinement
  alias Factory.Tools.Files
  alias Factory.Tools.Refusal
  alias Factory.Tools.ReportResult

  setup_all do
    {:ok, _} = Application.ensure_all_started(:inets)
    :ok
  end

  setup do
    base = Path.join(System.tmp_dir!(), "tool-server-#{System.unique_integer([:positive])}")
    root = Path.join(base, "project")
    File.mkdir_p!(root)
    File.write!(Path.join(root, "input.txt"), "the secret word is MAGENTA\n")
    {:ok, collector} = ReportResult.start_collector()

    {:ok, session} =
      ToolServer.open(root: root, tools: bound(root, collector), max_actions: 3)

    on_exit(fn ->
      ToolServer.close(session)
      File.rm_rf(base)
    end)

    %{base: base, root: root, session: session, collector: collector}
  end

  # The bound tool map, in the shape `Agents.Loop` receives. `write` goes through
  # `Confinement.resolve/2` directly, so this file does not depend on the `Files.write`
  # arity, which later stages extend.
  defp bound(root, collector) do
    %{
      "read" => fn args, _ -> Files.read(root, args["path"]) end,
      "list" => fn args, _ -> Files.list(root, args["pattern"] || "**/*") end,
      "write" => fn args, _ ->
        with {:ok, absolute} <- Confinement.resolve(root, args["path"] || ""),
             content when is_binary(content) <- args["content"] || {:error, :missing_content} do
          File.mkdir_p!(Path.dirname(absolute))
          File.write!(absolute, content)
          {:ok, absolute}
        end
      end,
      "run" => fn _args, _ -> {:error, :should_never_be_called} end,
      "report_result" => fn args, _ -> ReportResult.append(collector, args) end
    }
  end

  # Plain `:httpc` on the loopback: the suite's `Req` is wired to `Factory.NoNetwork`, and
  # this server never leaves the machine.
  defp post(session, body, timeout \\ 5_000),
    do: request(:post, session.url, Jason.encode!(body), session, timeout)

  # With a session, a failed request fails the test with where everything stood; without one
  # (a closed listener), the error is the answer the test asserts.
  defp request(method, url, body \\ nil, session \\ nil, timeout \\ 5_000) do
    http =
      if method == :post,
        do: {String.to_charlist(url), [], ~c"application/json", body},
        else: {String.to_charlist(url), []}

    case :httpc.request(method, http, [timeout: timeout], body_format: :binary) do
      {:ok, {{_, status, _}, _headers, ""}} -> %{status: status, body: nil}
      {:ok, {{_, status, _}, _headers, raw}} -> %{status: status, body: Jason.decode!(raw)}
      {:error, reason} when session == nil -> {:error, reason}
      {:error, reason} -> flunk(where_it_stopped(reason, session))
    end
  end

  # FAB-503.5: a 5 s timeout under load said nothing about who held it. This names the session's
  # agent and connections, the one `:httpc_manager` every async test shares, the file server
  # and the run queue, so the next occurrence points at the culprit.
  defp where_it_stopped(reason, %{agent: agent, listener: listener}) do
    connections =
      try do
        {:ok, pids} = ThousandIsland.connection_pids(listener)
        Enum.map(pids, &{:connection, &1})
      catch
        _kind, _dead_listener -> []
      end

    processes =
      [
        agent: agent,
        httpc_manager: Process.whereis(:httpc_manager),
        file_server_2: Process.whereis(:file_server_2)
      ] ++ connections

    lines =
      for {name, pid} <- processes do
        info = pid && Process.info(pid, [:status, :message_queue_len, :current_stacktrace])
        "#{name} #{inspect(pid)}: #{inspect(info, pretty: true, limit: :infinity)}"
      end

    Enum.join(
      [
        "tool server request failed: #{inspect(reason)}",
        "run_queue: #{:erlang.statistics(:run_queue)}" | lines
      ],
      "\n"
    )
  end

  defp call(session, name, arguments, id \\ 1) do
    response =
      post(session, %{
        "jsonrpc" => "2.0",
        "id" => id,
        "method" => "tools/call",
        "params" => %{"name" => name, "arguments" => arguments}
      })

    response.body["result"]
  end

  describe "a request that runs out of time says where it stopped (FAB-503.5)" do
    test "the failure carries the reason, the session's processes, the http client, the file server and the run queue",
         %{session: session} do
      # A connection held mid-request, so the listener has one to report.
      {:ok, held} =
        :gen_tcp.connect({127, 0, 0, 1}, URI.parse(session.url).port, [:binary, active: false])

      :ok = :gen_tcp.send(held, "POST /x HTTP/1.1\r\nHost: x\r\nContent-Length: 100\r\n\r\n{")

      assert wait_until(fn -> ThousandIsland.connection_pids(session.listener) != {:ok, []} end)

      # A port that listens but never accepts: the request connects and gets no answer.
      {:ok, silent} = :gen_tcp.listen(0, [:binary, active: false, ip: {127, 0, 0, 1}])
      {:ok, port} = :inet.port(silent)
      mute = %{session | url: "http://127.0.0.1:#{port}/mcp/x"}

      error =
        assert_raise ExUnit.AssertionError, fn ->
          post(mute, %{"jsonrpc" => "2.0", "id" => 1, "method" => "ping"}, 300)
        end

      :gen_tcp.close(silent)
      :gen_tcp.close(held)

      assert error.message =~ "tool server request failed: :timeout"
      assert error.message =~ ~r/^run_queue: \d+$/m

      for name <- ~w(agent httpc_manager file_server_2 connection) do
        assert error.message =~ ~r/^#{name} #PID<[^>]+>: \[\n?\s*status: /m, name
      end

      assert error.message =~ "message_queue_len:"
      assert error.message =~ "current_stacktrace:"
    end
  end

  describe "the MCP handshake over HTTP" do
    test "initialize answers the requested protocol version and declares tools", %{
      session: session
    } do
      body =
        post(session, %{
          "jsonrpc" => "2.0",
          "id" => 0,
          "method" => "initialize",
          "params" => %{"protocolVersion" => "2025-06-18", "capabilities" => %{}}
        }).body

      assert body["result"]["protocolVersion"] == "2025-06-18"
      assert body["result"]["capabilities"]["tools"]
      assert body["result"]["serverInfo"]["name"] == "factory"
    end

    test "a notification gets 202 with no body, a GET gets 405", %{session: session} do
      assert post(session, %{"jsonrpc" => "2.0", "method" => "notifications/initialized"}).status ==
               202

      assert request(:get, session.url).status == 405
    end

    test "a wrong path is 404: the URL carries an unguessable segment", %{session: session} do
      wrong = String.replace(session.url, ~r{/mcp/.*$}, "/mcp/guess")
      assert request(:post, wrong, "{}").status == 404
    end

    test "tools/list serves the file tools and report_result, never the shell", %{
      session: session
    } do
      body = post(session, %{"jsonrpc" => "2.0", "id" => 2, "method" => "tools/list"}).body
      names = body["result"]["tools"] |> Enum.map(& &1["name"]) |> Enum.sort()

      assert names == ~w(list read report_result write)
      refute "run" in names
      assert Enum.all?(body["result"]["tools"], &(&1["inputSchema"]["type"] == "object"))
    end

    test "report_result offers `levels`, the channel a verifier uses to fail a criterion (FAB-404.4)",
         %{
           session: session
         } do
      body = post(session, %{"jsonrpc" => "2.0", "id" => 2, "method" => "tools/list"}).body
      report = Enum.find(body["result"]["tools"], &(&1["name"] == "report_result"))

      assert report["inputSchema"]["properties"]["levels"]["type"] == "array"
      assert report["description"] =~ "levels"
    end

    test "an unknown method is a JSON-RPC error, not a crash", %{session: session} do
      body = post(session, %{"jsonrpc" => "2.0", "id" => 3, "method" => "resources/list"}).body
      assert body["error"]["code"] == -32_601
    end
  end

  describe "every action goes through the factory, judged before it happens" do
    test "read and write inside the root work and are recorded in order", %{
      session: session,
      root: root
    } do
      assert %{"isError" => false, "content" => [%{"text" => text}]} =
               call(session, "read", %{"path" => "input.txt"})

      assert text =~ "MAGENTA"

      assert %{"isError" => false} =
               call(session, "write", %{"path" => "out/output.txt", "content" => "MAGENTA"})

      assert File.read!(Path.join(root, "out/output.txt")) == "MAGENTA"
      assert Enum.map(ToolServer.calls(session), & &1.name) == ~w(read write)
    end

    test "a write outside the root is refused as an error result and nothing is written", %{
      session: session,
      base: base
    } do
      assert %{"isError" => true, "content" => [%{"text" => text}]} =
               call(session, "write", %{"path" => "../outside.txt", "content" => "escaped"})

      assert text =~ "outside_confinement"
      refute File.exists?(Path.join(base, "outside.txt"))
      assert [%{name: "write", error: true}] = ToolServer.calls(session)
    end

    test "catalog is served when bound: a body for a real id, an error for an unknown one", %{
      root: root
    } do
      {:ok, session} =
        ToolServer.open(
          root: root,
          tools: %{
            "catalog" => fn args, _ -> CatalogEntry.fetch(args["id"], nil) end
          }
        )

      on_exit(fn -> ToolServer.close(session) end)

      assert %{"isError" => false, "content" => [%{"text" => text}]} =
               call(session, "catalog", %{"id" => "node-core"})

      assert text == Factory.Catalog.get("node-core").body

      assert %{"isError" => true, "content" => [%{"text" => refusal}]} =
               call(session, "catalog", %{"id" => "nope"})

      assert refusal =~ "Valid ids"
      assert "mcp__factory__catalog" in ToolServer.cli_names(session)
    end

    test "a tool not served (the shell) is an error result, not a crash", %{session: session} do
      assert %{"isError" => true, "content" => [%{"text" => "unknown tool: run"}]} =
               call(session, "run", %{"command" => "rm -rf /"})
    end

    test "a bound tool's own refusal is an error result", %{session: session} do
      assert %{"isError" => true, "content" => [%{"text" => text}]} =
               call(session, "write", %{"path" => "x.txt"})

      assert text =~ "missing_content"
    end
  end

  describe "the action cap lives in the session, not in the prompt" do
    test "the cap is a marked field of the call, not a substring of any error", %{
      session: session
    } do
      refute function_exported?(ToolServer, :cap_hit?, 1)

      # A refusal whose text merely mentions the cap is a normal error.
      call(session, "write", %{"path" => "action_cap.txt"})
      assert [%{error: true, cap: false}] = ToolServer.calls(session)

      for n <- 1..2, do: call(session, "write", %{"path" => "f#{n}.txt", "content" => "x"})
      call(session, "write", %{"path" => "f4.txt", "content" => "x"})

      assert [%{cap: false}, %{cap: false}, %{cap: false}, %{cap: true, error: true}] =
               ToolServer.calls(session)
    end

    test "past the cap every call is refused BEFORE it runs", %{session: session, root: root} do
      for n <- 1..3, do: call(session, "write", %{"path" => "f#{n}.txt", "content" => "x"})

      assert %{"isError" => true, "content" => [%{"text" => text}]} =
               call(session, "write", %{"path" => "f4.txt", "content" => "x"})

      assert text =~ "action_cap"
      refute File.exists?(Path.join(root, "f4.txt"))
    end

    test "report_result is never capped: the refusal itself asks for the report", %{
      session: session,
      collector: collector
    } do
      for n <- 1..4, do: call(session, "list", %{}, n)

      assert %{"isError" => false} =
               call(session, "report_result", %{"summary" => "stopped at the cap"})

      assert [%{summary: "stopped at the cap"}] = ReportResult.reports(collector)
    end

    test "a system field in the report is dropped with a warning in the same answer", %{
      session: session
    } do
      assert %{"isError" => false, "content" => [%{"text" => text}]} =
               call(session, "report_result", %{"summary" => "done", "status" => "done"})

      assert text =~ "`status` was IGNORED"
    end
  end

  describe "the session dies with its owner (FAB-703.1)" do
    test "the listener stops accepting connections once the opener dies", %{root: root} do
      parent = self()

      owner =
        spawn(fn ->
          {:ok, s} = ToolServer.open(root: root, tools: bound(root, nil))
          send(parent, {:opened, s})
          Process.sleep(:infinity)
        end)

      assert_receive {:opened, dead}, 5_000
      assert is_map(post(dead, %{"jsonrpc" => "2.0", "id" => 1, "method" => "ping"}))
      refute match?({:error, _}, post(dead, %{"jsonrpc" => "2.0", "id" => 1, "method" => "ping"}))

      Process.exit(owner, :kill)

      port = URI.parse(dead.url).port

      assert wait_until(fn ->
               match?({:error, _}, :gen_tcp.connect({127, 0, 0, 1}, port, [], 500))
             end)

      assert wait_until(fn -> not Process.alive?(dead.listener) end)
      assert wait_until(fn -> not Process.alive?(dead.agent) end)
    end

    test "a connection stuck in the middle of a request does not keep the session alive", %{
      root: root
    } do
      parent = self()

      owner =
        spawn(fn ->
          {:ok, s} = ToolServer.open(root: root, tools: bound(root, nil))
          send(parent, {:opened, s})
          Process.sleep(:infinity)
        end)

      assert_receive {:opened, dead}, 5_000
      port = URI.parse(dead.url).port
      {:ok, socket} = :gen_tcp.connect({127, 0, 0, 1}, port, [:binary, active: false])
      :ok = :gen_tcp.send(socket, "POST /x HTTP/1.1\r\nHost: x\r\nContent-Length: 100\r\n\r\n{")

      Process.exit(owner, :kill)

      # The default drain of a stopping listener is 15 s: far past the deadline here.
      assert wait_until(fn -> not Process.alive?(dead.listener) end)
      assert wait_until(fn -> not Process.alive?(dead.agent) end)
      :gen_tcp.close(socket)
    end

    test "a normal close leaves no watcher and the owner may close again", %{root: root} do
      {:ok, s} = ToolServer.open(root: root, tools: bound(root, nil))
      assert :ok = ToolServer.close(s)
      assert :ok = ToolServer.close(s)
    end
  end

  # Polls `fun` every 50 ms until it is true or `deadline_ms` passes. (It used to end at the first
  # false poll: `Process.sleep/1` returns `:ok`, which is truthy, so the retry marker never came
  # out. The test passed only when the very first poll, right after the kill, already saw the
  # listener gone, and failed under load when it still saw it alive.)
  defp wait_until(fun, deadline_ms \\ 5_000) do
    poll(fun, System.monotonic_time(:millisecond) + deadline_ms)
  end

  defp poll(fun, stop) do
    cond do
      fun.() ->
        true

      System.monotonic_time(:millisecond) >= stop ->
        false

      true ->
        Process.sleep(50)
        poll(fun, stop)
    end
  end

  describe "sessions" do
    test "only the tools the caller bound are served", %{root: root} do
      read = fn args, _ -> Files.read(root, args["path"]) end
      {:ok, session} = ToolServer.open(root: root, tools: %{"read" => read, "x" => read})
      on_exit(fn -> ToolServer.close(session) end)

      assert ToolServer.cli_names(session) == ["mcp__factory__read"]
    end

    test "two dispatches get two servers that share nothing", %{root: root, session: session} do
      {:ok, other} = ToolServer.open(root: root, tools: bound(root, nil))
      on_exit(fn -> ToolServer.close(other) end)

      call(session, "read", %{"path" => "input.txt"})

      assert other.url != session.url
      assert ToolServer.calls(other) == []
    end

    test "close stops the listener", %{root: root} do
      {:ok, session} = ToolServer.open(root: root, tools: bound(root, nil))
      ToolServer.close(session)

      assert {:error, _reason} = request(:post, session.url, "{}")
    end
  end

  describe "command line with the tool server" do
    test "built-in file tools are off; the server's tools are approved by name", %{
      session: session
    } do
      served = %{session: session, config: "C:/tmp/mcp.json"}
      request = %Request{role: "reviewer", model: "haiku", messages: []}

      {:ok, line} = ClaudeCLI.command_line(request, served: served, platform: {:unix, :linux})

      assert line =~ ~s(--tools "" )
      assert line =~ "--strict-mcp-config"
      assert line =~ ~s(--mcp-config "C:/tmp/mcp.json")
      assert line =~ ~s(--allowedTools "mcp__factory__list" "mcp__factory__read")
      refute line =~ "Read"
      refute line =~ "--settings"
    end

    test "a role with the shell keeps Bash, approved and sandboxed", %{session: session} do
      served = %{session: session, config: "C:/tmp/mcp.json"}
      request = %Request{role: "builder", model: "haiku", messages: []}

      {:ok, line} = ClaudeCLI.command_line(request, served: served, platform: {:unix, :linux})

      assert line =~ ~s(--tools "Bash" )
      assert line =~ ~s("mcp__factory__write" "Bash" )
      assert line =~ "--settings"
    end
  end

  describe "the shell, served with the prefix list (native Windows)" do
    @prefixes ["mix test", "git status"]

    defp shell_session(root) do
      ran = fn args, _ ->
        {:ok,
         %{code: 0, stdout: Enum.join([args["program"] | args["args"]], " "), reason: :normal}}
      end

      {:ok, session} =
        ToolServer.open(
          root: root,
          tools: %{"run" => ran, "read" => fn _, _ -> {:ok, "x"} end},
          run_prefixes: @prefixes,
          max_actions: 2
        )

      on_exit(fn -> ToolServer.close(session) end)
      session
    end

    test "approved_command/2 judges token by token, never by substring" do
      assert {:ok, ~w(mix test test/a_test.exs)} =
               ToolServer.approved_command(@prefixes, %{
                 "program" => "mix",
                 "args" => ["test", "test/a_test.exs"]
               })

      assert {:ok, ~w(git status --short)} =
               ToolServer.approved_command(@prefixes, %{"program" => "git status --short"})

      assert :error = ToolServer.approved_command(@prefixes, %{"program" => "mix testx"})

      assert :error =
               ToolServer.approved_command(@prefixes, %{"program" => "git", "args" => "push"})

      assert :error = ToolServer.approved_command(@prefixes, %{"program" => "powershell"})
      assert :error = ToolServer.approved_command(@prefixes, %{})
    end

    test "run is served only with the prefix list", %{session: session, root: root} do
      refute ToolServer.serves?(session, "run")
      assert ToolServer.serves?(shell_session(root), "run")
    end

    test "an approved command runs with no shell; another is refused BEFORE it runs", %{
      root: root
    } do
      session = shell_session(root)

      assert %{"isError" => false, "content" => [%{"text" => text}]} =
               call(session, "run", %{"program" => "mix", "args" => ["test", "a && rm -rf /"]})

      assert text =~ "exit 0 (normal)"
      assert text =~ "mix test a && rm -rf /"

      assert %{"isError" => true, "content" => [%{"text" => refused}]} =
               call(session, "run", %{"program" => "git", "args" => ["push"]})

      assert refused =~ "not approved"
      assert refused =~ "mix test, git status"
    end

    test "a pipe in the arguments of a .cmd is refused with a sentence, nothing launched", %{
      root: root
    } do
      if match?({:win32, _}, :os.type()) do
        # Forward slashes: the line is split as a shell would, and `\` would be an escape.
        shim = root |> Path.join("shim-a7b.cmd") |> String.replace("\\", "/")
        File.write!(shim, "@echo off\r\necho ran > ran.txt\r\n")
        {:ok, collector} = Agent.start_link(fn -> [] end)
        {:ok, tools} = AgentTools.build("builder", root, [], collector)

        {:ok, session} =
          ToolServer.open(root: root, tools: tools, run_prefixes: [shim], max_actions: 2)

        on_exit(fn -> ToolServer.close(session) end)

        assert %{"isError" => true, "content" => [%{"text" => text}]} =
                 call(session, "run", %{"program" => shim, "args" => "test | tail"})

        assert text =~ "runs through cmd on Windows"
        refute File.exists?(Path.join(root, "ran.txt"))
      end
    end

    test "commands count in the action cap like any other action", %{root: root} do
      session = shell_session(root)
      call(session, "run", %{"program" => "git status"})
      call(session, "read", %{"path" => "x"})

      assert %{"isError" => true, "content" => [%{"text" => text}]} =
               call(session, "run", %{"program" => "git status"})

      assert text =~ "action_cap"
      assert Enum.map(ToolServer.calls(session), & &1.name) == ~w(run read run)
    end

    test "with run served, Bash leaves the command line", %{root: root} do
      served = %{session: shell_session(root), config: "C:/tmp/mcp.json"}
      request = %Request{role: "builder", model: "haiku", messages: []}

      {:ok, line} = ClaudeCLI.command_line(request, served: served, platform: {:win32, :nt})

      assert line =~ ~s(--tools "" )
      assert line =~ ~s("mcp__factory__read" "mcp__factory__run" )
      refute line =~ "Bash"
      refute line =~ "--settings"
    end
  end

  describe "the after-the-fact audit" do
    defp stdout(tool, path) do
      [
        %{
          "type" => "assistant",
          "message" => %{
            "content" => [
              %{
                "type" => "tool_use",
                "id" => "t1",
                "name" => tool,
                "input" => %{"file_path" => path, "path" => path, "content" => "x"}
              }
            ]
          }
        },
        %{"type" => "result", "subtype" => "success", "is_error" => false, "result" => "done"}
      ]
      |> Enum.map_join(
        "
",
        &Jason.encode!/1
      )
    end

    test "skips the server's calls: they were judged before running", %{root: root} do
      output = %{stdout: stdout("mcp__factory__write", "../outside.txt"), stderr: ""}
      assert {:ok, %{stop_reason: :end_turn}} = ClaudeCLI.parse(output, root)
    end

    test "still catches a built-in tool writing outside the root", %{root: root} do
      output = %{stdout: stdout("Write", "../outside.txt"), stderr: ""}
      assert {:error, {:outside_confinement, ["../outside.txt"]}} = ClaudeCLI.parse(output, root)
    end
  end

  describe "Agents.Loop under the :full_agent family" do
    defmodule CapturingCLI do
      @moduledoc false
      def family, do: :full_agent

      def chat(_request, opts) do
        send(opts[:needle], {:chat_opts, opts})
        {:ok, %Response{stop_reason: :end_turn}}
      end
    end

    test "hands its bound tools to the provider, so the CLI can be served them", %{
      root: root,
      collector: collector
    } do
      tools = bound(root, collector)

      {:ok, _summary} =
        Loop.run(provider: CapturingCLI, needle: self(), tools: tools, root: root)

      assert_received {:chat_opts, opts}
      assert opts[:tools] == tools
    end
  end

  describe "answers that name what to do" do
    defp session_with(root, tools, opts \\ []) do
      {:ok, session} = ToolServer.open([root: root, tools: tools] ++ opts)
      on_exit(fn -> ToolServer.close(session) end)
      session
    end

    test "a write outside the areas lists the areas", %{root: root} do
      areas = [%Factory.Tasks.Area{path: "lib/allowed.ex"}]

      session =
        session_with(root, %{
          "write" => fn args, _ ->
            Files.write(root, args["path"], args["content"], areas)
          end
        })

      assert %{"isError" => true, "content" => [%{"text" => text}]} =
               call(session, "write", %{"path" => "lib/x.ex", "content" => "x"})

      assert text == "refused: path is not one of this task's areas: lib/allowed.ex"
    end

    test "an ambiguous edit says how many times the target appears", %{root: root} do
      File.write!(Path.join(root, "x.ex"), "a a a")

      session =
        session_with(root, %{
          "edit" => fn args, _ -> Files.edit(root, "x.ex", args["target"], "b", []) end
        })

      assert %{"content" => [%{"text" => text}]} = call(session, "edit", %{"target" => "a"})
      assert text =~ "appears 3 times; include surrounding lines"

      assert %{"content" => [%{"text" => missing}]} = call(session, "edit", %{"target" => "zzz"})
      assert missing =~ "not found; read the file again, it may have changed"
    end

    test "a path outside the root names the root", %{session: session, root: root} do
      assert %{"content" => [%{"text" => text}]} =
               call(session, "write", %{"path" => "../o.txt", "content" => "x"})

      assert text =~ root
    end

    test "invalid bytes in a result are an error result, never an HTTP 500", %{root: root} do
      session = session_with(root, %{"read" => fn _, _ -> {:ok, <<255, 254, 253>>} end})

      assert %{"isError" => true, "content" => [%{"text" => text}]} =
               call(session, "read", %{"path" => "x"})

      assert text =~ "binary content, 3 bytes; not shown"
    end

    test "invalid bytes in a command output are scrubbed, never an HTTP 500", %{root: root} do
      ran = fn _, _ ->
        {:ok,
         %{code: 0, stdout: <<"ok ", 255, 254>>, stderr: "", duration_ms: 1, reason: :normal}}
      end

      session = session_with(root, %{"run" => ran}, run_prefixes: ["echo"])

      assert %{"content" => [%{"text" => text}]} = call(session, "run", %{"program" => "echo"})
      assert text =~ "ok "
    end

    test "a timeout is the sentence of the limit the machine applied, in both forms",
         %{root: root} do
      ordinary = %{duration_ms: 120_004, limit_ms: 120_000}
      installer = %{duration_ms: 600_123, limit_ms: 600_000, installer: true}

      for {fields, seconds, advice, absent} <- [
            {ordinary, 120, "run a narrower command", "kind: environment"},
            {installer, 600, "kind: environment", "narrower"}
          ] do
        result = Map.merge(%{code: nil, stdout: "", stderr: "", reason: :timeout}, fields)
        ran = fn _, _ -> {:ok, result} end

        session = session_with(root, %{"run" => ran}, run_prefixes: ["echo"])

        assert %{"isError" => true, "content" => [%{"text" => text}]} =
                 call(session, "run", %{"program" => "echo"})

        assert text == Refusal.killed(result)
        assert text =~ "the machine killed"
        assert text =~ "#{seconds} s"
        assert text =~ advice
        refute text =~ absent
      end
    end

    test "the browser installer of a Node toolchain reaches run; another npx command does not (FAB-305.4)",
         %{root: root} do
      test = self()

      ran = fn args, _ ->
        send(test, {:ran, args})
        {:ok, %{code: 0, stdout: "done", stderr: "", duration_ms: 1, reason: :normal}}
      end

      prefixes = ClaudeCLI.run_prefixes(root, run_prefixes: ["npm run e2e"])
      session = session_with(root, %{"run" => ran}, run_prefixes: prefixes)

      for args <- [
            ["playwright", "install", "chromium"],
            ["playwright", "install", "--with-deps", "chromium"]
          ] do
        assert %{"content" => [%{"text" => text}]} =
                 call(session, "run", %{"program" => "npx", "args" => args})

        assert text =~ "exit 0"
        assert_received {:ran, %{"program" => "npx", "args" => ^args}}
      end

      for args <- [["playwright", "test"], ["cowsay", "install"]] do
        assert %{"isError" => true, "content" => [%{"text" => text}]} =
                 call(session, "run", %{"program" => "npx", "args" => args})

        assert text =~ "refused: command not approved"
        refute_received {:ran, _}
      end
    end

    test "read announces offset and limit in its schema", %{session: session} do
      body = post(session, %{"jsonrpc" => "2.0", "id" => 9, "method" => "tools/list"}).body
      read = Enum.find(body["result"]["tools"], &(&1["name"] == "read"))

      assert %{"offset" => _, "limit" => _} = read["inputSchema"]["properties"]
    end
  end

  # FAB-305.7 (R-T3): the turn after `report_result` existed in 113 of 115 builder sessions and
  # cost 8.7% of the role. Nothing reads a builder's final message (`judge(:builder, ...)` ignores
  # it and the cycle row takes only the reports), so its `report_result` answer ends by telling
  # it to stop. The verifier's and the reviewer's answers do not change: the reviewer's findings
  # and conformance line ARE read from its final message.
  describe "after report_result the builder stops (FAB-305.7)" do
    defp report_session(root, opts) do
      {:ok, collector} = ReportResult.start_collector()

      {:ok, session} =
        ToolServer.open([root: root, tools: bound(root, collector)] ++ opts)

      on_exit(fn -> ToolServer.close(session) end)
      session
    end

    test "the builder's answer ends with the instruction to stop without a summary", %{
      root: root
    } do
      session = report_session(root, role: "builder")

      assert %{"isError" => false, "content" => [%{"text" => text}]} =
               call(session, "report_result", %{"summary" => "done"})

      assert String.starts_with?(text, "recorded")
      assert String.ends_with?(text, ToolServer.builder_stop())
    end

    test "the other roles' answers do not change", %{root: root} do
      for opts <- [[role: "verifier"], [role: "reviewer"], []] do
        session = report_session(root, opts)

        assert %{"isError" => false, "content" => [%{"text" => "recorded"}]} =
                 call(session, "report_result", %{"summary" => "done"})
      end
    end

    test "a builder's warning still comes back, before the instruction", %{root: root} do
      session = report_session(root, role: "builder")

      assert %{"content" => [%{"text" => text}]} =
               call(session, "report_result", %{"summary" => "done", "status" => "done"})

      assert text =~ "`status` was IGNORED"
      assert String.ends_with?(text, ToolServer.builder_stop())
    end

    test "the builder's doctrine, on both tracks, says the same in one line" do
      for file <- ["builder.md", "generic/builder.md"] do
        doctrine = File.read!(Path.join([:code.priv_dir(:factory), "doctrine", file]))

        assert Enum.any?(
                 String.split(doctrine, "\n"),
                 &(&1 =~ "report_result" and &1 =~ "no summary" and &1 =~ "end the session")
               ),
               "#{file} does not tell the builder to stop after report_result"
      end
    end
  end
end
