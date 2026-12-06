defmodule Factory.Provider.ClaudeCLI.ToolServer do
  @moduledoc """
  The factory's own tools, served to the CLI over MCP, so a `:full_agent` session acts only
  through the factory.

  Without it the CLI runs its own file tools and the factory can only audit the paths
  afterwards: a write outside the root is found when the session has already run and been
  paid for. With it, the CLI's built-in file tools are off (`--tools` lists none of them) and
  every read, write and report is a call into this server, which runs the SAME bound tool
  functions the loop receives on the `:model_endpoint` path (`state.tools`): the same
  `Factory.Tools.Files`, `Confinement` and `ReportResult` judge the action BEFORE it happens,
  with whatever the caller captured in them. The loop rules come back to this path:

    * a refused or failing tool returns `isError: true` with the reason, never disappears;
    * the action cap lives here, in the session state: past `max_actions` every call is
      refused with `action_cap`, whatever the prompt says;
    * every call is recorded in order, as it happens, not parsed from the output afterwards.

  One session per dispatch: `open/1` starts a listener on `127.0.0.1` on a free port, with an
  unguessable path segment, and `close/1` stops it. Nothing is shared between dispatches.

  Transport: the MCP Streamable HTTP subset the CLI needs, answered with plain JSON (the spec
  allows it): `initialize`, `ping`, `tools/list`, `tools/call`; notifications get `202`; `GET`
  (server-initiated stream) gets `405`. Four methods did not justify a dependency: the Hex
  libraries for it were pre-1.0 when this was written.

  The shell (`run`) is served only when the caller passes `:run_prefixes`, which
  `Factory.Provider.ClaudeCLI` does on native Windows, where the CLI's `Bash` has no OS sandbox
  and was already limited to `Bash(<prefix>:*)` rules. A command cannot be judged by path, so
  it is judged by the SAME prefix list, token by token, and it runs through
  `Factory.Tools.Command` with no shell in between (`&&`, `|` and `>` are plain arguments).
  The one exception is a `.cmd`/`.bat` (`npm`, `npx`, `mix.bat`), which Windows can only run
  through `cmd`: there an argument with `& | < > ^ %`, a quote or a line break is refused.
  What serving adds is the cap and the record: every command counts against `max_actions`
  and is in `calls/1`. Elsewhere the shell stays the CLI's `Bash`, inside the OS sandbox,
  which `Factory.Tools.Command` does not have.

  ## The client's limit is above the machine's (FAB-305.4)

  The CLI gives every POST to an MCP HTTP server its own timer: the `timeout` of the server
  entry when it is at least 1000 ms, else `MCP_TOOL_TIMEOUT`, else 60 s. When it fires the CLI
  closes the connection and the model reads "The operation timed out.", while the call goes on
  here with nobody to answer. So `mcp_config/1` writes `call_timeout_ms/0`, which is above the
  longest limit the machine gives a command: a slow command is killed by `Factory.Tools.Command`
  (the whole process tree, with `Factory.Tools.Refusal.killed/1`), never cut by the client.

  Two more guarantees around a call:

    * **one `run` at a time per root.** A command runs under a lock on the normalised root, held
      by the connection process (released when it dies). Two `run` calls at once (parallel tool
      use, or a client that gave up on one and sent another) run one after the other, never side
      by side in the same tree. The other tools do not wait.
    * **an answer the client did not receive is recorded.** When the connection was already
      closed by the client at answer time, the call's entry in `calls/1` gets `abandoned: true`,
      a `Logger.error` names the tool, the seconds and the client's limit, and the event
      `[:factory, :tool_server, :abandoned]` goes out (`%{duration_ms: ...}`,
      `%{tool: ..., root: ...}`). `Factory.Provider.ClaudeCLI.chat/2` turns it into
      `{:tool_transport, text}`.
  """

  require Logger

  alias Factory.Ecosystems
  alias Factory.Tools.Command
  alias Factory.Tools.Refusal

  @server_name "factory"
  @protocol_versions ~w(2025-11-25 2025-06-18 2025-03-26 2024-11-05)
  # Calibrated, not guessed: 605 real dispatches (Sep–Oct 2026 job logs) used, in file actions,
  # p95 <= 14 for verifier and reviewer, 18 for documenter, 25 for planner, 33 for builder;
  # the builder's p99 was
  # 53 and only 1 of the 605 went past 60 (65). The cap catches a runaway loop, not normal work.
  @default_max_actions 60
  # How long a closing listener lets an open connection finish before dropping it.
  @shutdown_drain_ms 1_000
  # Above the longest limit the machine gives a command, so the machine kills it first.
  @client_slack_ms 30_000
  # How often a `run` waiting for the lock of its root looks again.
  @run_lock_poll_ms 25

  # FAB-305.7: the turn a builder spends after `report_result` (a summary, in 113 of 115 real
  # sessions, 8.7% of the role's cost) is read by nobody: `judge(:builder, ...)` ignores the final
  # message and the cycle row takes the reports. Only the builder's answer carries it; the
  # reviewer's findings and conformance line ARE read from its final message. The process is not
  # killed here: that would lose the CLI's `result` event, which carries the usage.
  @builder_stop "Done: end the session now, with no summary and no closing message; " <>
                  "nobody reads it."

  # Catalogue name -> MCP tool definition. `run` is served only with `:run_prefixes`.
  @tools %{
    "run" => %{
      description:
        "Runs a command in the project directory, with no shell: `program` plus `args`. " <>
          "Only the approved command prefixes run; anything else is refused.",
      schema: %{"program" => "string", "args" => "array"},
      required: ["program"]
    },
    "read" => %{
      description:
        "Reads a project file. `path` is relative to the project root. Long files come back " <>
          "in windows of 800 lines: `offset` (first line, 1-based) and `limit` (number of " <>
          "lines) read any part, and the last line says which offset continues.",
      schema: %{"path" => "string", "offset" => "integer", "limit" => "integer"},
      required: ["path"]
    },
    "list" => %{
      description:
        "Lists project files matching a glob (default `**/*`). Build and dependency " <>
          "directories (`deps`, `_build`, `node_modules`, ...) are skipped unless the glob " <>
          "names them; at most 400 paths.",
      schema: %{"pattern" => "string"},
      required: []
    },
    "search" => %{
      description:
        "Searches literal text in project text files (binaries and dependency directories " <>
          "are skipped); optional glob `pattern`. Long lines are cut.",
      schema: %{"text" => "string", "pattern" => "string", "limit" => "integer"},
      required: ["text"]
    },
    "catalog" => %{
      description:
        "Returns the body of ONE catalog entry announced in the <catalog-index> of the " <>
          "prompt, by `id`. Has no side effects; an unknown id is refused with the valid ids.",
      schema: %{"id" => "string"},
      required: ["id"]
    },
    "write" => %{
      description: "Writes a whole project file, creating missing directories.",
      schema: %{"path" => "string", "content" => "string"},
      required: ["path", "content"]
    },
    "edit" => %{
      description:
        "Replaces ONE exact occurrence of `target` with `new` in a project file. " <>
          "Refused when `target` appears zero times or more than once.",
      schema: %{"path" => "string", "target" => "string", "new" => "string"},
      required: ["path", "target", "new"]
    },
    "delete" => %{
      description:
        "Deletes ONE regular file inside the task's areas (never a directory); " <>
          "the removal travels in the task's commit.",
      schema: %{"path" => "string"},
      required: ["path"]
    },
    "report_result" => %{
      description:
        "Reports what was done: summary, files, commands, commit, blocker, levels " <>
          "(a verifier's per-criterion labels). It does NOT change the task status: the " <>
          "system does.",
      schema: %{
        "summary" => "string",
        "files" => "array",
        "commands" => "array",
        "commit" => "string",
        "blocker" => "string",
        "levels" => "array"
      },
      required: ["summary"]
    }
  }

  @typedoc "A served call, recorded as it happened."
  @type call :: %{
          name: String.t(),
          arguments: map(),
          error: boolean(),
          content: String.t(),
          cap: boolean(),
          abandoned: boolean()
        }

  @typedoc "An open session."
  @type session :: %{agent: pid(), listener: pid(), url: String.t()}

  @doc "The MCP server name; the CLI exposes its tools as `mcp__factory__<tool>`."
  @spec server_name() :: String.t()
  def server_name, do: @server_name

  @typedoc "A bound tool, in the shape `Factory.Agents.Loop` calls: `fun.(arguments, root)`."
  @type tool :: (map(), Path.t() -> term())

  @doc "The catalogue tools this server can serve."
  @spec servable() :: [String.t()]
  def servable, do: @tools |> Map.keys() |> Enum.sort()

  @doc """
  Opens a session for one dispatch.

  Options: `:root` (required), `:tools` (the bound tool map `%{name => fun}`, as in
  `Factory.Agents.Loop.run(tools: ...)`; names this server does not serve are dropped),
  `:max_actions` (default #{@default_max_actions}), `:run_prefixes` (the approved command
  prefixes; without it `run` is not served even when bound) and `:role` (the dispatched role;
  `"builder"` gets `builder_stop/0` at the end of a recorded `report_result`).
  """
  @spec open(keyword()) :: {:ok, session()} | {:error, term()}
  def open(opts) do
    root = Keyword.fetch!(opts, :root)
    run_prefixes = Keyword.get(opts, :run_prefixes)
    servable = if run_prefixes, do: Map.keys(@tools), else: Map.keys(@tools) -- ["run"]
    tools = opts |> Keyword.get(:tools, %{}) |> Map.take(servable)

    {:ok, agent} =
      Agent.start(fn ->
        %{
          root: root,
          tools: tools,
          max_actions: Keyword.get(opts, :max_actions, @default_max_actions),
          run_prefixes: run_prefixes || [],
          role: Keyword.get(opts, :role),
          calls: []
        }
      end)

    secret = Base.url_encode64(:crypto.strong_rand_bytes(18), padding: false)

    plug = {__MODULE__.Plug, agent: agent, path: ["mcp", secret]}

    case Bandit.start_link(
           plug: plug,
           ip: {127, 0, 0, 1},
           port: 0,
           startup_log: false,
           # A stopping listener gives open connections this long to finish (default 15 s). A
           # request stuck mid-way (the CLI killed during a call) would keep the listener and the
           # session state alive that long after the owner died.
           thousand_island_options: [shutdown_timeout: @shutdown_drain_ms]
         ) do
      {:ok, listener} ->
        Process.unlink(listener)
        {:ok, {_ip, port}} = ThousandIsland.listener_info(listener)

        session = %{
          agent: agent,
          listener: listener,
          url: "http://127.0.0.1:#{port}/mcp/#{secret}"
        }

        spawn(__MODULE__, :watch, [self(), session])
        {:ok, session}

      {:error, reason} ->
        Agent.stop(agent)
        {:error, reason}
    end
  end

  @doc "What a builder's recorded `report_result` answer ends with: stop, no summary."
  @spec builder_stop() :: String.t()
  def builder_stop, do: @builder_stop

  @doc "The served tool names in the CLI's own naming (`mcp__factory__read`, ...)."
  @spec cli_names(session()) :: [String.t()]
  def cli_names(%{agent: agent}) do
    agent |> Agent.get(&served_names/1) |> Enum.map(&"mcp__#{@server_name}__#{&1}")
  end

  @doc "Tells whether the session serves the catalogue tool `name`."
  @spec serves?(session(), String.t()) :: boolean()
  def serves?(%{agent: agent}, name), do: Agent.get(agent, &Map.has_key?(&1.tools, name))

  @doc """
  The command `run` would execute, as `[program | args]`, when it starts with one of
  `prefixes` token by token (`"mix test"` approves `mix test test/a_test.exs`, never
  `mix testx`); `:error` otherwise. A `program` that carries the whole line, or `args` sent as
  one string, are split as a shell would quote them (`OptionParser.split/1`), then judged.
  """
  @spec approved_command([String.t()], map()) :: {:ok, [String.t()]} | :error
  def approved_command(prefixes, arguments) do
    command = split(arguments["program"]) ++ split(arguments["args"])

    if command != [] and Enum.any?(prefixes, &prefix_of?(String.split(&1), command)),
      do: {:ok, command},
      else: :error
  end

  defp split(nil), do: []
  defp split(text) when is_binary(text), do: OptionParser.split(text)
  defp split(list) when is_list(list), do: Enum.map(list, &to_string/1)
  defp split(_other), do: []

  defp prefix_of?(prefix, command), do: prefix != [] and List.starts_with?(command, prefix)

  @doc """
  The limit, in milliseconds, of ONE call as the client sees it: the longest limit the machine
  gives a command (`Factory.Tools.Command.default_timeout/0`, an installer's
  `Factory.Ecosystems.installer_timeout/0`) plus a margin. The single source of the `timeout`
  in `mcp_config/1`.
  """
  @spec call_timeout_ms() :: pos_integer()
  def call_timeout_ms,
    do: max(Command.default_timeout(), Ecosystems.installer_timeout()) + @client_slack_ms

  @doc "The `--mcp-config` JSON for this session; `timeout` is `call_timeout_ms/0`."
  @spec mcp_config(session()) :: String.t()
  def mcp_config(%{url: url}) do
    entry = %{"type" => "http", "url" => url, "timeout" => call_timeout_ms()}
    Jason.encode!(%{"mcpServers" => %{@server_name => entry}})
  end

  @doc "Every call served so far, in order."
  @spec calls(session()) :: [call()]
  def calls(%{agent: agent}),
    do: Agent.get(agent, fn state -> state.calls |> Enum.reverse() |> Enum.map(&public/1) end)

  defp public(entry), do: Map.drop(entry, [:ref, :started_ms])

  @doc "The approved command prefixes of the session (`[]` when none were given)."
  @spec run_prefixes(session()) :: [String.t()]
  def run_prefixes(%{agent: agent}), do: Agent.get(agent, & &1.run_prefixes)

  # The watcher and an explicit `close/1` may race; the loser finds the process already gone.
  defp stop_quietly(stop, pid) do
    if Process.alive?(pid), do: stop.()
    :ok
  catch
    :exit, _ -> :ok
  end

  @doc false
  # Closes the session when the process that opened it dies without closing it (the Stop
  # button kills the loop): otherwise the listener stays up and the CLI keeps acting through it.
  # A normal `close/1` stops the agent, which ends the watcher.
  @spec watch(pid(), session()) :: :ok
  def watch(owner, %{agent: agent} = session) do
    owner_ref = Process.monitor(owner)
    agent_ref = Process.monitor(agent)

    receive do
      {:DOWN, ^owner_ref, :process, _pid, _reason} -> close(session)
      {:DOWN, ^agent_ref, :process, _pid, _reason} -> :ok
    end
  end

  @doc "Stops the listener and the session state. Idempotent."
  @spec close(session()) :: :ok
  def close(%{agent: agent, listener: listener}) do
    stop_quietly(fn -> Supervisor.stop(listener, :normal) end, listener)
    stop_quietly(fn -> Agent.stop(agent) end, agent)
    :ok
  end

  @doc false
  # The JSON-RPC answer for one decoded message; `nil` for notifications (no reply).
  @spec handle(pid(), map()) :: map() | nil
  def handle(agent, message), do: agent |> serve_message(message) |> elem(0)

  @doc false
  # `handle/2` plus the reference of the recorded call (`nil` when nothing was recorded), which
  # the HTTP side gives to `abandon/2` when the answer could not be delivered.
  @spec serve_message(pid(), map()) :: {map() | nil, reference() | nil}
  def serve_message(agent, %{"method" => method} = message) do
    id = message["id"]

    if is_nil(id) do
      {nil, nil}
    else
      {result, ref} = traced(agent, method, message["params"] || %{})
      {reply(id, result), ref}
    end
  end

  def serve_message(_agent, %{"id" => id}),
    do: {reply(id, {:error, -32_600, "invalid request"}), nil}

  def serve_message(_agent, _other), do: {nil, nil}

  defp traced(agent, "tools/call", %{"name" => _} = params), do: tools_call(agent, params)
  defp traced(agent, method, params), do: {dispatch(agent, method, params), nil}

  @doc false
  # The answers of the recorded calls `refs` never reached the client (it had closed the
  # connection): the entries get `abandoned: true`, an error is logged and the event emitted.
  @spec abandon(pid(), [reference()]) :: :ok
  def abandon(_agent, []), do: :ok

  def abandon(agent, refs) do
    now = System.monotonic_time(:millisecond)

    {root, abandoned} = Agent.get_and_update(agent, &mark_abandoned(&1, refs))
    Enum.each(abandoned, &report_abandoned(&1, root, now - &1.started_ms))
  catch
    # The session was closed while the answer was being sent: nobody left to record it in.
    :exit, _ -> :ok
  end

  defp mark_abandoned(state, refs) do
    {calls, marked} = Enum.map_reduce(state.calls, [], &mark_entry(&1, &2, refs))
    {{state.root, marked}, %{state | calls: calls}}
  end

  defp mark_entry(entry, marked, refs) do
    if entry[:ref] in refs,
      do: {%{entry | abandoned: true}, [entry | marked]},
      else: {entry, marked}
  end

  defp report_abandoned(entry, root, duration_ms) do
    Logger.error(
      "tool server: the answer of `#{entry.name}` was not delivered: the client closed the " <>
        "connection after #{div(duration_ms, 1000)} s (client limit " <>
        "#{div(call_timeout_ms(), 1000)} s)"
    )

    Factory.Events.emit(
      [:factory, :tool_server, :abandoned],
      %{duration_ms: duration_ms},
      %{tool: entry.name, root: root}
    )
  end

  defp reply(id, {:ok, result}), do: %{"jsonrpc" => "2.0", "id" => id, "result" => result}

  defp reply(id, {:error, code, message}),
    do: %{"jsonrpc" => "2.0", "id" => id, "error" => %{"code" => code, "message" => message}}

  defp dispatch(_agent, "initialize", params) do
    requested = params["protocolVersion"]
    version = if requested in @protocol_versions, do: requested, else: hd(@protocol_versions)

    {:ok,
     %{
       "protocolVersion" => version,
       "capabilities" => %{"tools" => %{"listChanged" => false}},
       "serverInfo" => %{"name" => @server_name, "version" => "1.0.0"}
     }}
  end

  defp dispatch(_agent, "ping", _params), do: {:ok, %{}}

  defp dispatch(agent, "tools/list", _params) do
    names = Agent.get(agent, &served_names/1)
    {:ok, %{"tools" => Enum.map(names, &definition/1)}}
  end

  defp dispatch(agent, "tools/call", %{"name" => _} = params),
    do: agent |> tools_call(params) |> elem(0)

  defp dispatch(_agent, method, _params), do: {:error, -32_601, "method not found: #{method}"}

  defp tools_call(agent, %{"name" => name} = params) do
    arguments = params["arguments"] || %{}
    started_ms = System.monotonic_time(:millisecond)

    {error, content, cap} =
      case call(agent, name, arguments) do
        {:cap, content} -> {true, content, true}
        {error, content} -> {error, content, false}
      end

    # `cap` is set where the refusal is built: the text of a failing command that happens to
    # mention the cap must not look like one. `ref` and `started_ms` stay internal (`calls/1`).
    ref = make_ref()

    entry = %{
      name: name,
      arguments: arguments,
      error: error,
      content: content,
      cap: cap,
      abandoned: false,
      ref: ref,
      started_ms: started_ms
    }

    Agent.update(agent, &%{&1 | calls: [entry | &1.calls]})

    {{:ok, %{"content" => [%{"type" => "text", "text" => content}], "isError" => error}}, ref}
  end

  defp definition(name) do
    %{description: description, schema: schema, required: required} = Map.fetch!(@tools, name)

    properties =
      Map.new(schema, fn
        {key, "array"} -> {key, %{"type" => "array", "items" => %{"type" => "string"}}}
        {key, type} -> {key, %{"type" => type}}
      end)

    %{
      "name" => name,
      "description" => description,
      "inputSchema" => %{"type" => "object", "properties" => properties, "required" => required}
    }
  end

  # The cap is checked BEFORE the tool runs; the call that hits it is refused, not executed.
  # Refused calls count too: an agent hammering the cap is still spending turns.
  defp call(agent, name, arguments) do
    state = Agent.get(agent, & &1)

    cond do
      not Map.has_key?(state.tools, name) ->
        {true, "unknown tool: #{name}"}

      # `report_result` is never capped: the refusal tells the agent to report.
      name != "report_result" and capped(state.calls) >= state.max_actions ->
        {:cap,
         "action_cap: this dispatch already used its #{state.max_actions} actions. " <>
           "Stop and report what was done."}

      name == "run" ->
        run_command(arguments, state)

      name == "report_result" ->
        name |> run(arguments, state) |> after_report(state.role)

      true ->
        run(name, arguments, state)
    end
  rescue
    exception -> {true, "the tool raised: #{Exception.message(exception)}"}
  end

  defp after_report({false, text}, "builder"), do: {false, text <> "\n" <> @builder_stop}
  defp after_report(answer, _role), do: answer

  defp capped(calls), do: Enum.count(calls, &(&1.name != "report_result"))

  defp served_names(state), do: state.tools |> Map.keys() |> Enum.sort()

  defp run_command(arguments, state) do
    case approved_command(state.run_prefixes, arguments) do
      {:ok, [program | args]} ->
        with_run_lock(state.root, fn ->
          run("run", %{"program" => program, "args" => args}, state)
        end)

      :error ->
        {true,
         "refused: command not approved. Approved prefixes: " <>
           Enum.join(state.run_prefixes, ", ")}
    end
  end

  # One command at a time per root, whatever the session: the lock id carries the calling
  # (connection) process, and `:global` drops a lock whose holder died.
  defp with_run_lock(root, fun) do
    lock = {{__MODULE__, :run, lock_root(root)}, self()}
    acquire(lock)

    try do
      fun.()
    after
      :global.del_lock(lock, [node()])
    end
  end

  defp acquire(lock) do
    if :global.set_lock(lock, [node()], 0) do
      :ok
    else
      Process.sleep(@run_lock_poll_ms)
      acquire(lock)
    end
  end

  defp lock_root(root) do
    expanded = root |> Path.expand() |> String.trim_trailing("/")
    if match?({:win32, _}, :os.type()), do: String.downcase(expanded), else: expanded
  end

  defp run(name, arguments, state) do
    state.tools |> Map.fetch!(name) |> apply([arguments, state.root]) |> text(state.root)
  end

  # Bound tools return `{:ok, _}` / `{:error, reason}`; `report_result` returns its reply map,
  # `run` a `Factory.Tools.Command` result (an error when it fails or does not end normally).
  # Refusal reasons become sentences through `Factory.Tools.Refusal`.
  # A command the machine killed at its limit: the sentence is `Refusal.killed/1`'s, the
  # installer's form when `Factory.Queue.ManagedInstall` marked the result.
  defp text({:ok, %{reason: :timeout} = result}, _root), do: {true, Refusal.killed(result)}

  defp text({:ok, %{code: code, stdout: stdout, reason: reason}}, _root),
    do: {code != 0 or reason != :normal, "exit #{code} (#{reason})\n#{readable(stdout)}"}

  defp text({:ok, content}, _root) when is_binary(content) do
    if String.valid?(content),
      do: {false, content},
      else: {true, "binary content, #{byte_size(content)} bytes; not shown"}
  end

  defp text({:ok, items}, _root) when is_list(items),
    do: {false, Enum.map_join(items, "\n", &line/1)}

  defp text({:ok, other}, _root), do: {false, inspect(other)}
  defp text({:error, reason}, root), do: {true, "refused: " <> Refusal.message(reason, root)}

  defp text(%{recorded: true, warnings: warnings}, _root),
    do: {false, Enum.join(["recorded" | warnings], "\n")}

  defp text(other, _root), do: {false, inspect(other)}

  defp readable(output), do: String.replace_invalid(output, "")

  defp line({path, number, text}), do: "#{path}:#{number}: #{text}"
  defp line(item) when is_binary(item), do: item
  defp line(item), do: inspect(item)

  defmodule Plug do
    @moduledoc false
    # The HTTP side of `Factory.Provider.ClaudeCLI.ToolServer`: one POST endpoint.

    @behaviour Elixir.Plug

    import Elixir.Plug.Conn

    alias Factory.Provider.ClaudeCLI.ToolServer

    @impl true
    def init(opts), do: opts

    @impl true
    def call(%{path_info: path} = conn, opts) do
      if path == opts[:path], do: serve(conn, opts[:agent]), else: send_resp(conn, 404, "")
    end

    defp serve(%{method: "POST"} = conn, agent) do
      {:ok, body, conn} = read_body(conn, length: 20_000_000)

      case Jason.decode(body) do
        {:ok, messages} when is_list(messages) ->
          {replies, refs} = messages |> Enum.map(&ToolServer.serve_message(agent, &1)) |> unzip()
          deliver(conn, agent, replies, refs)

        {:ok, message} ->
          {reply, ref} = ToolServer.serve_message(agent, message)
          deliver(conn, agent, reply, List.wrap(ref))

        {:error, _} ->
          answer(conn, %{
            "jsonrpc" => "2.0",
            "id" => nil,
            "error" => %{"code" => -32_700, "message" => "parse error"}
          })
      end
    end

    defp serve(%{method: "DELETE"} = conn, _agent), do: send_resp(conn, 200, "")
    defp serve(conn, _agent), do: send_resp(conn, 405, "")

    defp answer(conn, nil), do: send_resp(conn, 202, "")
    defp answer(conn, []), do: send_resp(conn, 202, "")

    # An answer that cannot be encoded (invalid bytes) never becomes an HTTP 500: it is
    # scrubbed and sent, so the model sees text instead of a dead transport.
    defp answer(conn, reply) do
      conn
      |> put_resp_content_type("application/json")
      |> send_resp(200, encode(reply))
    end

    defp unzip(pairs) do
      {replies, refs} = Enum.unzip(pairs)
      {Enum.reject(replies, &is_nil/1), Enum.reject(refs, &is_nil/1)}
    end

    # The answer of a call goes to a client that may have given up on it (its own timer): a
    # closed connection is found BEFORE sending (a write to a half-closed socket can still
    # succeed) and, failing that, by the send itself. Either way the calls are recorded as
    # abandoned instead of vanishing. The answer is still sent: Bandit expects a sent response,
    # and a failed send is its own client-closure error, which it handles quietly.
    defp deliver(conn, _agent, reply, []), do: answer(conn, reply)

    defp deliver(conn, agent, reply, refs) do
      {state, conn} = peer(conn)
      if state == :closed, do: ToolServer.abandon(agent, refs)

      try do
        answer(conn, reply)
      rescue
        exception in Bandit.TransportError ->
          if state == :open, do: ToolServer.abandon(agent, refs)
          reraise exception, __STACKTRACE__
      end
    end

    # A non-blocking read on the connection, as Bandit does to tell a disconnect from a timeout.
    # The request body was already read, so a byte here is the client's next request: it goes
    # back into Bandit's buffer. An adapter of another shape is taken as open.
    defp peer(%{adapter: {adapter, %{transport: %{socket: socket} = transport} = state}} = conn) do
      case ThousandIsland.Socket.recv(socket, 0, 0) do
        {:error, :timeout} ->
          {:open, conn}

        {:error, _closed} ->
          {:closed, conn}

        {:ok, data} ->
          transport = %{transport | buffer: transport.buffer <> data}
          {:open, %{conn | adapter: {adapter, %{state | transport: transport}}}}
      end
    end

    defp peer(conn), do: {:open, conn}

    defp encode(reply) do
      case Jason.encode(reply) do
        {:ok, json} -> json
        {:error, _} -> reply |> scrub() |> Jason.encode!()
      end
    end

    defp scrub(binary) when is_binary(binary), do: String.replace_invalid(binary, "")
    defp scrub(list) when is_list(list), do: Enum.map(list, &scrub/1)
    defp scrub(map) when is_map(map), do: Map.new(map, fn {k, v} -> {k, scrub(v)} end)
    defp scrub(other), do: other
  end
end
