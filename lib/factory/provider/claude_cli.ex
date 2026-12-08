defmodule Factory.Provider.ClaudeCLI do
  @moduledoc """
  Provider that drives the Claude Code CLI (`claude --print`). It is the factory's default
  provider: it runs on the subscription (OAuth, no `ANTHROPIC_API_KEY`), so it consumes quota
  rather than money and every dollar figure the factory records for it is an estimate.

  It belongs to the `:full_agent` family: the CLI runs its own tool loop, so the factory sends
  one request per dispatch and governance has to be enforced on the command line and by
  auditing the output stream. The governance facts it relies on, all measured against the
  real binary:

    * **No cache control.** It does not place cache breakpoints: the CLI manages the cache and
      exposes no `cache_control`. The TTL is chosen by environment (`cache_env/0`: five minutes
      unless `config :factory, :cli_cache_ttl, :one_hour`). It does *report* the TTL it used
      (`usage.cache_creation`), which sets the cache-write multiplier. Explicit cache control
      is the reason `MessagesAPI` exists.
    * **Quota hit.** Structural under a subscription: a quota hit becomes
      `{:error, {:quota, reopens_at}}`. The verdict comes from the `result` event, not from the
      warning: a `rate_limit_event` that is not `allowed` only counts as a hit when the call
      was not served (no `result`, an error `result` caused by the limit, an error `result`
      with an unknown subtype, or a `result` with no answer). A served call logs a warning.
      One regex (`limit_message?/1`) recognises the CLI's limit messages on both paths.
    * **Headless permission.** `--permission-mode acceptEdits`: the least privileged mode that
      can write; `bypassPermissions` would also disable the CLI's own path confinement.
    * **Tool vocabulary.** `--tools "<list>"` closes the vocabulary (tools outside it are not
      even announced); `--disallowedTools` is never used because the model can route around
      it. `cli_tools/1` translates the factory catalogue into this list; an explicit
      `Request.vocabulary` replaces the role's vocabulary, never adds to it.
    * **Shell approval.** `--allowedTools "Bash"` is added only when `--tools` already contains
      `Bash`: in `--print` nobody can answer a permission prompt and `acceptEdits` approves
      only edits. It approves; it does NOT confine anything. **On native Windows** the whole
      `Bash` is never approved (there is no sandbox there, see below): the line carries one
      `--allowedTools "Bash(<prefix>:*)"` rule per command of `windows_bash_prefixes/1` (the
      stages of the root's `_management/ci.json`, the installer of the ecosystem it declares,
      and a fixed set of read/commit `git` commands). A command outside the list comes back
      denied. No generic rule (`Bash`, `Bash(*)`, `powershell`, `cmd`) is added. The residual
      risk is that a permitted command (such as `mix test`) is not confined by the OS, only by
      the code the agent wrote inside the root, which the reviewer reads in the diff.
    * **Web approval.** `--allowedTools "WebSearch"` / `"WebFetch"` are added, by name, when
      `--tools` contains them: `acceptEdits` does not approve them in `--print` and the model
      gave up researching (FAB-407.4).
    * **Shell sandbox.** Every role with `Bash`, except on native Windows, gets `--settings` with
      `{"sandbox": {"enabled": true, "failIfUnavailable": true, "autoAllowBashIfSandboxed":
      true, "allowUnsandboxedCommands": false}}`, with no configuration key to turn it off.
      Shell writes outside the root fail with `Read-only file system` (the OS denies them).
      It does not confine reading, and it restricts the shell's network access by default.
      Where the sandbox is unavailable on Linux/macOS/WSL2 (no `bwrap`/`socat`) the CLI refuses to
      start and this module returns `{:error, :sandbox_unavailable}`. On native Windows the block
      is left out of the line altogether, because the CLI refuses a session with that setting
      there (its Windows sandbox is behind a product gate); approval by prefix list stands in.
    * **Path confinement, two halves.** (1) Prevention: `acceptEdits` with the working
      directory set to the request root makes the CLI refuse writes outside it
      (`priv/probes/confinement_cli.exs` proves it). (2) Audit: `parse/2` passes every path
      argument (`file_path`, `path`, `notebook_path`) of every `tool_use` through
      `Confinement.resolve(root, path)` and returns
      `{:error, {:outside_confinement, paths}}`, wrapped with the measured usage by
      `build_response/2`, because the session already ran and was paid for.
    * **File tools served by the factory (default).** With `tool_server?/0` on, the CLI's
      built-in file tools are off and the factory's own (`ToolServer`, over MCP) take their
      place: every read, write, edit and report is judged BEFORE it runs, a refusal reaches
      the model as an error result, and the action cap lives in the session. The audit of
      half 2 then only covers built-in tools; the server's calls were already judged.
      Measured against the real binary by `priv/probes/cli_tool_server.exs`.
    * **Shell served by the factory on native Windows.** There the CLI's `Bash` had no sandbox
      and only `Bash(<prefix>:*)` rules, so with the server on `run` is served instead (judged
      by the same `windows_bash_prefixes/1`, counted in the action cap) and `Bash` leaves
      `--tools`. On Linux/macOS/WSL2 the shell stays the CLI's `Bash`, in the OS sandbox.
    * **Long root.** The working directory, the tool server and the audit all use the root
      with Windows short segments expanded (`long_root/2`); a root that cannot be expanded is
      refused before the CLI starts.
    * **The remaining gap.** Shell commands cannot be judged by path. The options were:
      (a) do not allow the shell tool under `:full_agent`; (b) serve the factory's tools over
      MCP; (c) accept the gap and declare it; (d) confine the shell in the CLI's
      OS-level sandbox. The file tools use (b); the shell uses (d) where the sandbox exists
      and can still read outside the root, and (b) with the prefix list on native Windows,
      where a permitted command (such as `mix test`) runs the agent's code unconfined.
    * **The role's doctrine travels in the system prompt.** `system_prompt/2` (the prefix blocks
      and, without a served tool, the `report_result` instruction) goes to a file named by its
      sha256 (`system_file/1`) and is passed by `--append-system-prompt-file`, together with
      `--exclude-dynamic-system-prompt-sections` (without it a session in another directory misses
      the cache). The file is the same bytes on every task of the same project, role and
      specialist, so sibling sessions read it from the cache; stdin carries only what varies
      (`prompt_text/1`, the conversation). The doctrine text never reaches the command line, only
      the path does.
    * **No account connectors.** `--strict-mcp-config` right after `--setting-sources user`:
      connectors and MCP servers of the account running the factory are not a configuration
      level. The only MCP server a session may see is the factory's own (`--mcp-config`).
    * **`report_result`.** Served by `ToolServer` when the caller binds it (the queue worker
      does). Without the server the CLI has no side-effect-free report tool, so with a
      prefix `prompt_text/1` teaches the agent to end its final answer with a fenced
      `report_result` block, which `Factory.Tools.ReportResult.extract_from_text/1` reads.
    * **Quota text fallback.** Only `result`, the `errors` of an error `result` and stderr are
      searched for a limit message, never the whole stdout: the stream carries the session's own
      text and tool output, and an agent that merely quotes the phrase is not a wall.
    * **Stop reason from the terminal event.** Blocks accumulate every turn of the CLI
      session, so a `tool_use` in them is a record, not a pending request. This provider
      never returns `:tool_use`: only `:end_turn`, `:max_turns` or `:refusal`.

  Tests point `config :factory, :claude_cli` at a fake script, so the suite runs without
  network or quota.
  """

  @behaviour Factory.Provider

  require Logger

  alias Factory.Ecosystems
  alias Factory.Management.CiFile
  alias Factory.Provider.ClaudeCLI.ToolServer
  alias Factory.Provider.Request
  alias Factory.Provider.Response
  alias Factory.Provider.Usage
  alias Factory.Quota
  alias Factory.Tools.Catalog
  alias Factory.Tools.Command
  alias Factory.Tools.Confinement

  @default_timeout :timer.minutes(10)

  # Catalogue tool -> CLI tool. The CLI vocabulary stops here: no other module in lib/ may
  # name these tools (a test enforces it). `report_result` has no CLI equivalent.
  @cli_vocabulary %{
    "read" => "Read",
    "list" => "Glob",
    "search" => "Grep",
    "write" => "Write",
    "edit" => "Edit",
    "run" => "Bash",
    "web_search" => "WebSearch",
    "web_fetch" => "WebFetch"
  }

  @cli_shell Map.fetch!(@cli_vocabulary, "run")
  @cli_web [Map.fetch!(@cli_vocabulary, "web_search"), Map.fetch!(@cli_vocabulary, "web_fetch")]

  # Internal model name -> full CLI model ID. Full IDs on purpose: the short aliases follow
  # the newest model silently. `Factory.Cost.Pricing` must price exactly these IDs.
  @cli_models %{
    "sonnet-5" => "claude-sonnet-5-5",
    "opus-5" => "claude-opus-5-5",
    "haiku-4.5" => "claude-haiku-4-5-20251001"
  }

  # The CLI's own short aliases pass through untranslated (the probes use them).
  @cli_aliases ~w(sonnet opus haiku)

  @doc """
  The CLI's own short model aliases that `cli_model/1` lets through. Public so the pricing
  table can be checked against it (an unpriced alias would cost 0.0 per turn).
  """
  @spec cli_aliases() :: [String.t()]
  def cli_aliases, do: @cli_aliases

  @path_keys ~w(file_path path notebook_path)

  @doc "The CLI executable, from configuration (never resolved from PATH directly)."
  @spec executable() :: String.t()
  def executable, do: Application.get_env(:factory, :claude_cli, "claude")

  @doc """
  This provider's family: `:full_agent`. The CLI has its own loop, tools and permissions, so
  the command line (not `Agents.Loop`) must enforce the catalogue's restrictions.
  """
  @impl Factory.Provider
  def family, do: :full_agent

  @doc """
  Translates a role's catalogue tools (`Factory.Tools.Catalog`) into CLI tool names for
  `--tools`. An unknown role yields `[]`, i.e. `--tools ""`: every tool disabled.
  """
  @spec cli_tools(String.t()) :: [String.t()]
  def cli_tools(role) do
    case Catalog.for_role(role) do
      {:ok, tools} -> tools |> Map.keys() |> cli_tools_for_vocabulary()
      {:error, _} -> []
    end
  end

  @doc """
  Same translation as `cli_tools/1`, from an explicit list of catalogue tool names (used by
  `Request.vocabulary`). Unknown names are dropped.
  """
  @spec cli_tools_for_vocabulary([String.t()]) :: [String.t()]
  def cli_tools_for_vocabulary(names) do
    names
    |> Enum.map(&Map.get(@cli_vocabulary, &1))
    |> Enum.reject(&is_nil/1)
    |> Enum.uniq()
    |> Enum.sort()
  end

  @doc "Internal model names and the `--model` ID each one becomes."
  @spec cli_models() :: %{String.t() => String.t()}
  def cli_models, do: @cli_models

  @doc """
  Translates a factory model name into the ID the CLI accepts in `--model`.

  Internal names map to full IDs; full IDs and the CLI's short aliases map to themselves.
  Anything else returns `{:error, {:untranslated_model, name}}` and never reaches the CLI,
  which would reject it only after starting, as an indistinguishable `:refusal`.
  """
  @spec cli_model(term()) :: {:ok, String.t()} | {:error, {:untranslated_model, term()}}
  def cli_model(name) do
    cond do
      Map.has_key?(@cli_models, name) -> {:ok, Map.fetch!(@cli_models, name)}
      already_cli?(name) -> {:ok, name}
      true -> {:error, {:untranslated_model, name}}
    end
  end

  defp already_cli?(name), do: name in Map.values(@cli_models) or name in @cli_aliases

  @doc """
  Tells whether the file tools are served by the factory (`ToolServer`) instead of the CLI's
  own, when the caller passes its bound tools in `opts[:tools]` (`Agents.Loop` does). On by
  default; `config :factory, :claude_cli_tool_server, false` goes back to the built-in tools
  plus the path audit.
  """
  @spec tool_server?() :: boolean()
  def tool_server?, do: Application.get_env(:factory, :claude_cli_tool_server, true)

  # A Windows 8.3 short segment: `ENZOCO~1`, `PROGRA~2`.
  @short_segment ~r/~\d/

  @doc """
  The root the CLI starts in, with Windows 8.3 short segments (`ENZOCO~1`) expanded to the
  long name.

  With a short root the CLI does not recognise its own working directory in the paths it
  checks: every file access asks for manual approval, nobody can answer it under `--print`,
  and the whole session fails after being paid for. `%TEMP%` comes short on Windows, so this
  is not rare. A root with no short segment is returned untouched; one that cannot be
  expanded is refused before the CLI starts, with `{:short_path_root, root}`.

  `expand` asks the OS for the long name (tests pass their own).
  """
  @spec long_root(Path.t(), (Path.t() -> {:ok, Path.t()} | :error)) ::
          {:ok, Path.t()} | {:error, {:short_path_root, Path.t()}}
  def long_root(root, expand \\ &os_long_name/1) do
    with true <- Regex.match?(@short_segment, root),
         {:ok, long} <- expand.(root) do
      {:ok, long}
    else
      false -> {:ok, root}
      :error -> {:error, {:short_path_root, root}}
    end
  end

  # `Get-Item` resolves the short name on Windows PowerShell 5.1 with no compiled helper. The
  # root goes through the environment, never into the command text. Elsewhere `~1` is an
  # ordinary name.
  #
  # Through `Command`, not `System.cmd/3`: under load `System.cmd` can return an EMPTY output with
  # exit code 0 on Windows (FAB-503.5), and an empty name here refuses a valid root after the
  # session was prepared. `Command` reads the output from a file there.
  defp os_long_name(path) do
    cond do
      not match?({:win32, _}, :os.type()) -> {:ok, path}
      # The command runs inside the root, so a root that does not exist is refused before it.
      not File.dir?(path) -> :error
      true -> powershell_long_name(path)
    end
  end

  defp powershell_long_name(path) do
    script = "(Get-Item -LiteralPath $env:FACTORY_ROOT -ErrorAction Stop).FullName"
    args = ["-NoProfile", "-NonInteractive", "-Command", script]

    case Command.run(path, "powershell", args, env: [{"FACTORY_ROOT", path}]) do
      {:ok, %{code: 0, stdout: output}} ->
        long = String.trim(output)
        if File.dir?(long), do: {:ok, long}, else: :error

      _ ->
        :error
    end
  end

  @doc "The wall-clock limit of one session when the caller passes no `:timeout`."
  @spec default_timeout() :: pos_integer()
  def default_timeout, do: @default_timeout

  @doc """
  The wall-clock limit of the session `chat/2` launches (FAB-305.4). An explicit `:timeout` is
  kept as it is. Otherwise a session that serves `run` with at least one installer among its
  prefixes (`Factory.Ecosystems.installer?/1`) gets `default_timeout/0` plus
  `Factory.Ecosystems.installer_timeout/0`: an installer allowed its ten minutes inside a
  session of ten minutes would kill the session; any other session keeps `default_timeout/0`.
  """
  @spec session_timeout(
          keyword(),
          %{:session => ToolServer.session(), optional(atom()) => term()} | nil
        ) :: pos_integer()
  def session_timeout(opts, served) do
    case Keyword.fetch(opts, :timeout) do
      {:ok, timeout} ->
        timeout

      :error ->
        if installs?(served), do: @default_timeout + installer_timeout(), else: @default_timeout
    end
  end

  defp installs?(nil), do: false

  defp installs?(%{session: session}) do
    ToolServer.serves?(session, "run") and
      session |> ToolServer.run_prefixes() |> Enum.any?(&Ecosystems.installer?(String.split(&1)))
  end

  defp installer_timeout, do: Ecosystems.installer_timeout()

  @impl Factory.Provider
  def chat(%Request{} = request, opts) do
    # The model is checked first: an untranslated one fails before any process or temp file.
    with {:ok, _model} <- cli_model(request.model),
         {:ok, root} <- long_root(Keyword.get(opts, :root, ".")),
         {:ok, served} <- open_tool_server(request, root, :os.type(), opts) do
      timeout = session_timeout(opts, served)
      system_file = system_file_for(request, served)

      {:ok, line} =
        command_line(request,
          root: root,
          served: served,
          effort: Keyword.get(opts, :effort),
          system_file: system_file
        )

      prompt_file = write_prompt(prompt_text(request))

      # `cleanup:` is what the command's guardian removes if the owner dies mid-run.
      result =
        Command.run_split_streams(root, line,
          timeout: timeout,
          stdin: {:file, prompt_file},
          env: cache_env(),
          cleanup: [prompt_file | served_config(served)]
        )

      remove_prompt(prompt_file)
      calls = close_tool_server(served)

      case result do
        {:ok, output} ->
          record_quota_windows(output, opts)

          output
          |> build_response(root)
          |> with_action_cap(calls, served)
          |> with_tool_transport(calls)

        {:error, reason} ->
          {:error, reason}
      end
    end
  end

  # A served call whose answer the CLI never received (`abandoned`, FAB-305.4): what the model
  # concluded was built on "The operation timed out.", not on the tool's answer, so the
  # session's answer is replaced by `{:tool_transport, text}`, a transport error and not the
  # work's. The measured usage is kept (`{:with_usage, ...}`); a quota wall stays a quota wall.
  defp with_tool_transport(verdict, calls) do
    case Enum.filter(calls, & &1.abandoned) do
      [] -> verdict
      abandoned -> transport_error(verdict, {:tool_transport, transport_text(abandoned)})
    end
  end

  defp transport_error({:error, {:quota, _}} = wall, _reason), do: wall
  defp transport_error({:error, {:with_usage, {:quota, _}, _}} = wall, _reason), do: wall

  defp transport_error({:ok, %Response{usage: usage}}, reason),
    do: if(paid?(usage), do: {:error, {:with_usage, reason, usage}}, else: {:error, reason})

  defp transport_error({:error, {:with_usage, _other, usage}}, reason),
    do: {:error, {:with_usage, reason, usage}}

  defp transport_error({:error, _other}, reason), do: {:error, reason}

  defp transport_text(abandoned) do
    tools = abandoned |> Enum.map(& &1.name) |> Enum.uniq() |> Enum.join(", ")

    "the CLI closed the connection before #{length(abandoned)} tool answer(s) arrived " <>
      "(#{tools}); its limit per call was #{div(ToolServer.call_timeout_ms(), 1000)} s"
  end

  # The utilisation the session reported goes to `Factory.Quota` (`opts[:quota]`, default the
  # registered one), which the autopilot reads before launching (FAB-503.4).
  defp record_quota_windows(%{stdout: stdout}, opts),
    do: Quota.record_windows(Keyword.get(opts, :quota, Quota), quota_windows(stdout))

  # The cache-write TTL of the dispatched session. The default is five minutes
  # (`FORCE_PROMPT_CACHING_5M=1`, which the R-T0 probe measured turning every write into
  # `ephemeral_5m`): sibling sessions of a round come seconds apart, so the one-hour write
  # (2.0x against 1.25x) buys nothing. `config :factory, :cli_cache_ttl, :one_hour` leaves the
  # CLI's own choice alone.
  defp cache_env do
    case Application.get_env(:factory, :cli_cache_ttl, :five_minutes) do
      :one_hour -> []
      _five_minutes -> [{"FORCE_PROMPT_CACHING_5M", "1"}]
    end
  end

  # One tool server per dispatch, serving the caller's BOUND tools (`opts[:tools]`, the same
  # map `Agents.Loop` runs on the `:model_endpoint` path) restricted to the request's
  # vocabulary. The shell is served only on native Windows, judged by the prefix list. With
  # nothing to serve (no map, or only an unserved shell), the CLI keeps its built-in tools and
  # the path audit, as before.
  defp open_tool_server(request, root, platform, opts) do
    {names, shell} =
      if native_windows?(platform),
        do: {catalogue_names(request), [run_prefixes: run_prefixes(root, opts)]},
        else: {catalogue_names(request) -- ["run"], []}

    tools = opts |> Keyword.get(:tools, %{}) |> Map.take(names)

    if tool_server?() and map_size(tools) > 0 do
      with {:ok, session} <-
             ToolServer.open(
               [
                 root: root,
                 role: request.role,
                 tools: tools,
                 max_actions:
                   opts[:max_actions] ||
                     Application.get_env(:factory, :claude_cli_max_actions, 60)
               ] ++ shell
             ) do
        config = write_prompt(ToolServer.mcp_config(session))
        {:ok, %{session: session, config: config}}
      end
    else
      {:ok, nil}
    end
  end

  defp served_config(nil), do: []
  defp served_config(%{config: config}), do: [config]

  defp close_tool_server(nil), do: []

  defp close_tool_server(%{session: session, config: config}) do
    calls = ToolServer.calls(session)
    ToolServer.close(session)
    remove_prompt(config)
    calls
  end

  # A session that ended normally after the action cap refused a call ran out of budget:
  # the same `:max_turns` the CLI reports for its own turn cap.
  defp with_action_cap({:ok, %Response{stop_reason: :end_turn} = response}, calls, %{}) do
    if Enum.any?(calls, & &1.cap),
      do: {:ok, %{response | stop_reason: :max_turns}},
      else: {:ok, response}
  end

  defp with_action_cap(verdict, _calls, _served), do: verdict

  defp catalogue_names(%Request{vocabulary: vocabulary}) when is_list(vocabulary),
    do: vocabulary

  defp catalogue_names(%Request{role: role}) do
    case Catalog.for_role(role) do
      {:ok, tools} -> Map.keys(tools)
      {:error, _} -> []
    end
  end

  @doc """
  What `chat/2` returns for the raw output of one CLI process: the verdict of `parse/2`,
  plus the measured usage on errors of a session that already spent tokens.

  `{:outside_confinement, paths}` and `:timeout` become
  `{:error, {:with_usage, reason, %Usage{}}}`, using the `result` event's usage when present,
  or else a floor estimate from the `usage` of the `assistant` lines already written. With
  nothing measured, the bare error is returned and a warning says it counts as 0.0. A quota
  hit is wrapped too when its `result` measured something, so the spend is recorded and the
  wall still reported; a stream with blocks but no `result` is `:incomplete_stream`.
  """
  @spec build_response(
          %{
            :stdout => String.t(),
            :stderr => String.t(),
            optional(atom()) => term()
          },
          Path.t() | nil
        ) :: {:ok, Response.t()} | {:error, term()}
  def build_response(%{reason: :timeout} = output, root) do
    # A `result` already printed is the finished answer: a process left hanging after it (an
    # MCP connection kept open, a child holding the pipe) must not cost the cycle again.
    if Enum.any?(events(output.stdout), &(&1["type"] == "result")),
      do: output |> Map.delete(:reason) |> build_response(root),
      else: with_measured_usage(:timeout, output)
  end

  def build_response(output, root) do
    case parse(output, root) do
      {:error, {:outside_confinement, _paths} = reason} -> with_measured_usage(reason, output)
      {:error, :incomplete_stream = reason} -> with_measured_usage(reason, output)
      {:error, {:quota, _reopens_at} = reason} -> with_measured_quota(reason, output)
      verdict -> verdict
    end
  end

  # The wall's `result` carries the usage of the session that hit it. A wall with nothing
  # measured (or all zeros: it was refused before any work) stays the bare, quiet signal.
  defp with_measured_quota(reason, output) do
    case measured_usage(events(output.stdout), output[:duration_ms]) do
      %Usage{} = usage ->
        if paid?(usage), do: {:error, {:with_usage, reason, usage}}, else: {:error, reason}

      nil ->
        {:error, reason}
    end
  end

  defp paid?(%Usage{} = usage),
    do:
      usage.input_tokens + usage.cache_write_tokens + usage.cache_read_tokens +
        usage.output_tokens > 0

  defp with_measured_usage(reason, output) do
    case measured_usage(events(output.stdout), output[:duration_ms]) do
      %Usage{} = usage ->
        {:error, {:with_usage, reason, usage}}

      nil ->
        Logger.warning(
          "provider error #{inspect(reason)} with no result and no assistant line with " <>
            "usage: this dispatch's usage is unknown and counts as 0.0"
        )

        {:error, reason}
    end
  end

  defp measured_usage(events, duration_ms) do
    case Enum.find(events, &(&1["type"] == "result")) do
      nil -> usage_from_messages(events, duration_ms)
      result -> usage(result)
    end
  end

  # The CLI writes one line per block of the same call, each with that call's full usage, so
  # only the last line per `message.id` counts. Their `output_tokens` is partial and auxiliary
  # calls are missing: the estimate is a floor.
  defp usage_from_messages(events, duration_ms) do
    usages =
      events
      |> Enum.with_index()
      |> Enum.flat_map(fn
        {%{"type" => "assistant", "message" => %{"usage" => %{} = usage} = message}, index} ->
          [{message["id"] || {:no_id, index}, usage}]

        _other ->
          []
      end)
      |> Map.new()
      |> Map.values()

    if usages == [], do: nil, else: estimate_from_usage(usages, duration_ms)
  end

  defp estimate_from_usage(usages, duration_ms) do
    write = sum(usages, &number(&1["cache_creation_input_tokens"]))

    Logger.warning(
      "timeout with no result: usage estimated from #{length(usages)} call(s) already " <>
        "written; a floor, not a total (partial output, no auxiliary CLI calls)"
    )

    %Usage{
      input_tokens: sum(usages, &number(&1["input_tokens"])),
      cache_write_tokens: write,
      cache_read_tokens: sum(usages, &number(&1["cache_read_input_tokens"])),
      output_tokens: sum(usages, &number(&1["output_tokens"])),
      duration_ms: if(is_integer(duration_ms), do: duration_ms),
      cache_ttl: cache_ttl(ttl_breakdown(usages), write)
    }
  end

  defp sum(usages, field), do: usages |> Enum.map(field) |> Enum.sum()

  # Same shape as `usage.cache_creation`, so `cache_ttl/2` applies the same rule.
  defp ttl_breakdown(usages) do
    breakdowns = for %{"cache_creation" => %{} = breakdown} <- usages, do: breakdown

    if breakdowns != [] do
      %{
        "ephemeral_5m_input_tokens" => sum(breakdowns, &number(&1["ephemeral_5m_input_tokens"])),
        "ephemeral_1h_input_tokens" => sum(breakdowns, &number(&1["ephemeral_1h_input_tokens"]))
      }
    end
  end

  @doc """
  Builds the command line for a request. Public so tests can check it without running the
  CLI.

  The line is constant with respect to the conversation: the prompt travels through `stdin`
  from a temp file, because there is no reliable escaping for newlines, quotes, `&`, `|` and
  `%VAR%` on an interpolated command line.

    * `--print --verbose --output-format stream-json`: the CLI refuses stream-json without
      `--verbose`.
    * `--permission-mode acceptEdits` and `--tools "<list>"` (see the moduledoc).
    * `--allowedTools "Bash"` right after `--tools`, only when `--tools` contains `Bash`; on
      native Windows one `Bash(<prefix>:*)` rule per `windows_bash_prefixes/1` instead.
    * `--max-turns <n>` from `request.max_turns`: the turn cap must live on the command line
      because the CLI runs the turns. The flag is undocumented but works.
    * `--setting-sources user --strict-mcp-config`: otherwise the CLI reads the `CLAUDE.md` of
      every parent directory and attaches the account's connectors. `--bare` is not an
      option: it requires `ANTHROPIC_API_KEY`.
    * `--settings "<sandbox json>"` before `--model`, when `--tools` contains `Bash` and the
      platform is not native Windows.
    * `--effort <level>` from `opts[:effort]` when it is one of low/medium/high/xhigh/max
      (FAB-407.4: the conception steps carry an effort level); otherwise the flag is left out.
    * `--model` with the ID from `cli_model/1`; an untranslated model returns
      `{:error, {:untranslated_model, name}}`.

  The approval and sandbox rules read the already translated tool list, so they hold the same
  for a role's vocabulary and for an explicit `request.vocabulary`.

  `opts` say WHERE and ON WHAT PLATFORM the call runs, never anything about the conversation,
  so the line stays constant with respect to it: `:root` (default `"."`) is where
  `windows_bash_prefixes/1` reads `_management/ci.json`, and `:platform` (default
  `:os.type()`) lets tests prove both the Windows and the Unix branch on any machine.
  """
  @spec command_line(Request.t(), keyword()) ::
          {:ok, String.t()} | {:error, {:untranslated_model, term()}}
  def command_line(request, opts \\ [])

  def command_line(%Request{} = request, opts) do
    with {:ok, model} <- cli_model(request.model) do
      tools = request_tools(request)
      root = Keyword.get(opts, :root, ".")
      platform = Keyword.get(opts, :platform, :os.type())

      {:ok,
       ~s(#{executable()} --print --verbose --output-format stream-json ) <>
         ~s(--permission-mode acceptEdits ) <>
         tool_flags(tools, Keyword.get(opts, :served), root, platform) <>
         ~s(--max-turns #{request.max_turns} ) <>
         effort_flag(Keyword.get(opts, :effort)) <>
         ~s(--setting-sources user --strict-mcp-config ) <>
         system_flags(Keyword.get(opts, :system_file)) <>
         shell_sandbox(tools, platform) <>
         ~s(--model #{model})}
    end
  end

  # `--effort <level>` exists in the CLI (`claude --help`: low, medium, high, xhigh, max).
  # Only a known level is passed; anything else (nil, a typo) leaves the CLI's own default
  # instead of failing a paid call on a flag value.
  @efforts ~w[low medium high xhigh max]

  defp effort_flag(effort) when effort in @efforts, do: ~s(--effort #{effort} )
  defp effort_flag(_other), do: ""

  # The doctrine band travels in a file (`system_file/1`), so the CLI places it in the system
  # prompt and the next session of the same role reads it from the cache. The second flag moves
  # the sections that depend on the working directory out of the system prompt: without it a
  # session in another directory (`:worktree`) misses the whole doctrine (measured by the R-T0
  # probe: 3 816 tokens read against 9 002 with the flag). They always go together.
  defp system_flags(nil), do: ""

  defp system_flags(path),
    do: ~s(--append-system-prompt-file "#{path}" --exclude-dynamic-system-prompt-sections )

  defp tool_flags(tools, nil, root, platform) do
    ~s(--tools "#{Enum.join(tools, ",")}" ) <>
      approved(shell_rules(tools, root, platform) ++ web_rules(tools))
  end

  # Served by the factory: of the built-in tools only the shell can remain, with its own rules,
  # and only when the server does not serve `run`; the server's tools are approved by name.
  defp tool_flags(tools, %{session: session, config: config}, root, platform) do
    shell =
      if ToolServer.serves?(session, "run"),
        do: [],
        else: Enum.filter(tools, &(&1 == @cli_shell))

    served = Enum.map(ToolServer.cli_names(session), &~s("#{&1}"))

    ~s(--tools "#{Enum.join(shell, ",")}" ) <>
      approved(served ++ shell_rules(shell, root, platform)) <>
      ~s(--mcp-config "#{config}" )
  end

  # One `--allowedTools` with every rule, each quoted on its own.
  defp approved([]), do: ""
  defp approved(rules), do: ~s(--allowedTools #{Enum.join(rules, " ")} )

  defp request_tools(%Request{vocabulary: vocabulary}) when is_list(vocabulary) do
    cli_tools_for_vocabulary(vocabulary)
  end

  defp request_tools(%Request{role: role}), do: cli_tools(role)

  # `WebSearch`/`WebFetch` are read-only network tools and, like the shell, are not approved by
  # `acceptEdits`: without the rule the model gives up (FAB-407.4). Approved by name, only when
  # `--tools` already contains them.
  defp web_rules(tools), do: for(t <- @cli_web, t in tools, do: ~s("#{t}"))

  defp shell_rules(tools, root, platform) do
    cond do
      @cli_shell not in tools -> []
      native_windows?(platform) -> rules_by_prefix(root)
      true -> [~s("#{@cli_shell}")]
    end
  end

  # With no sandbox, approving the whole shell would leave it unconfined: approve one
  # `Bash(<prefix>:*)` rule per command of `windows_bash_prefixes/1` and nothing generic.
  defp rules_by_prefix(root) do
    root |> windows_bash_prefixes() |> Enum.map(&~s|"#{@cli_shell}(#{&1}:*)"|)
  end

  # The project's declared commands plus the ones the caller vouches for (`opts[:run_prefixes]`:
  # the task's own plain criteria commands). A foundation task has no `ci.json` yet, so without
  # these it could rehearse nothing but git reads. A vouched command also brings the installer
  # of its toolchain: whoever may run `npm test` must be able to install what it needs.
  @doc false
  @spec run_prefixes(Path.t(), keyword()) :: [String.t()]
  def run_prefixes(root, opts) do
    vouched = Keyword.get(opts, :run_prefixes, [])
    Enum.uniq(windows_bash_prefixes(root) ++ vouched ++ toolchain_installers(vouched))
  end

  defp native_windows?({:win32, _}), do: true
  defp native_windows?(_other), do: false

  # Fixed `git` set accepted on native Windows: read-only only. Writing (`add`, `commit`) is
  # the system's job (`Factory.Publishing.Git.commit/3`, restricted to the task's areas).
  @windows_git_prefixes [
    "git status",
    "git diff",
    "git log",
    "git show"
  ]

  # The ecosystem a vouched command belongs to, by its program (the first token): this table
  # holds only the programs `Ecosystems.of_program/1` cannot derive from the catalog (no
  # installer nor test command of theirs starts with them); the rest come from the catalog.
  # A program known to neither, or an ecosystem with no installer, brings nothing.
  @ecosystem_by_program %{
    "node" => :node,
    "pnpm" => :node,
    "python" => :python
  }

  defp toolchain_installers(prefixes) do
    prefixes
    |> Enum.map(&(&1 |> String.split() |> List.first()))
    |> Enum.flat_map(&installers(Map.get(@ecosystem_by_program, &1) || Ecosystems.of_program(&1)))
  end

  @doc """
  The command prefixes approved as `Bash(<prefix>:*)` on native Windows: the `command` of each
  stage of the root's `_management/ci.json`, the installer of the ecosystem it declares, and the
  fixed `git` set. A missing `ci.json`, or one without an ecosystem, is not an error: the list
  just gets shorter.
  """
  @spec windows_bash_prefixes(Path.t()) :: [String.t()]
  def windows_bash_prefixes(root) do
    # One read through the one reader (FAB-407.16): a file that breaks the schema is absent, so
    # the session still starts, with the fixed set only.
    ci = CiFile.load(root)

    (stage_commands(ci) ++ installers(CiFile.ecosystem(ci)) ++ @windows_git_prefixes)
    |> Enum.uniq()
  end

  defp stage_commands(ci) do
    for %{"name" => name, "command" => command} <- CiFile.stages(ci),
        name != "setup",
        do: command
  end

  # The installers of an ecosystem DECLARED in `ci.json` or implied by a vouched program (the
  # declaration, not detection by marker file: the same source `Factory.Criteria.Suite` prefers
  # over a guess). The list itself lives in `Factory.Ecosystems`, which `Factory.Agents.Tools`
  # reads for the time limit: dependencies, and for Node the browser of the test runner. The
  # scaffolds of the stack come with them (R-U15): `Factory.Queue.ManagedScaffold` runs them.
  defp installers(ecosystem)
       when is_binary(ecosystem) or (is_atom(ecosystem) and ecosystem != nil),
       do: Ecosystems.installers(ecosystem) ++ Ecosystems.scaffolds(ecosystem)

  defp installers(_none), do: []

  # Inline JSON keeps `command_line/1` pure. Quoted as "..." with each inner quote as \",
  # the only form both the `sh` and the Windows `.bat` launchers unquote correctly.
  @cli_sandbox Jason.encode!(%{
                 "sandbox" => %{
                   "enabled" => true,
                   "failIfUnavailable" => true,
                   "autoAllowBashIfSandboxed" => true,
                   "allowUnsandboxedCommands" => false
                 }
               })

  # Left out on native Windows: the CLI refuses a session that carries this block there.
  defp shell_sandbox(tools, platform) do
    if @cli_shell in tools and not native_windows?(platform),
      do: ~s(--settings "#{String.replace(@cli_sandbox, ~s("), ~s(\\"))}" ),
      else: ""
  end

  # Teaches the agent to report without the native tool, in the format
  # `ReportResult.extract_from_text/1` reads. Only added with a prefix, only when the role (or
  # the explicit vocabulary) includes `report_result`, and only when the factory's tool server
  # does not serve it (a served session has the real tool).
  @report_instruction """
  This operator does not have the `report_result` tool. To report what you did, end the FINAL
  answer of this turn with a block fenced by three backticks followed by the word
  `report_result`, holding the JSON with the SAME fields the tool would accept (`summary`,
  `files`, `commands`, `commit`, `blocker`, `levels` — never `status` nor `attempts`, which
  belong to the system and are always ignored). Only the LAST block of this kind in the text
  counts. Example:

  ```report_result
  {"summary": "what was done"}
  ```
  """

  @doc """
  The text that goes on stdin: the conversation, one message per line. The role's doctrine
  (`request.prefix`) is NOT here: it travels in the system prompt file (`system_prompt/2`), so
  nothing appears twice and what varies per task is all that is left in the prompt.
  """
  @spec prompt_text(Request.t()) :: String.t()
  def prompt_text(%Request{messages: messages}),
    do: Enum.map_join(messages, "\n", &message_text/1)

  @doc """
  The stable text of the system prompt file: the prefix blocks in order, then the `report_result`
  block instruction when the role reports and the session has no served tool for it. `""` with no
  prefix. Same project, role and specialist give the same bytes on every task: whatever varies per
  task rides in `prompt_text/1`.
  """
  @spec system_prompt(Request.t(), map() | nil) :: String.t()
  def system_prompt(%Request{prefix: prefix} = request, served \\ nil) do
    case prefix_text(prefix) do
      "" -> ""
      text -> text <> report_instruction(request, served)
    end
  end

  defp prefix_text([]), do: ""
  defp prefix_text(blocks), do: Enum.map_join(blocks, "\n\n", & &1.text)

  defp report_instruction(request, served) do
    if includes_report_result?(request) and not serves_report?(served),
      do: "\n\n" <> @report_instruction,
      else: ""
  end

  defp serves_report?(%{session: session}), do: ToolServer.serves?(session, "report_result")
  defp serves_report?(_none), do: false

  defp includes_report_result?(%Request{vocabulary: vocabulary}) when is_list(vocabulary) do
    "report_result" in vocabulary
  end

  defp includes_report_result?(%Request{role: role}) do
    case Catalog.for_role(role) do
      {:ok, tools} -> Map.has_key?(tools, "report_result")
      {:error, _} -> false
    end
  end

  @prompts_dir "factory-prompts"

  defp system_file_for(request, served) do
    case system_prompt(request, served) do
      "" ->
        nil

      text ->
        {:ok, path} = system_file(text)
        path
    end
  end

  @doc """
  The file that carries `text` as the system prompt: `<tmp>/factory-prompts/<sha256>.md`, named
  by its content. Written once (to a private name, then renamed) and never rewritten: a second
  call with the same text only refreshes the modification time, which is what the age sweep
  reads. A new file also runs `sweep_system_files/0`.
  """
  @spec system_file(String.t()) :: {:ok, Path.t()} | {:error, File.posix()}
  def system_file(text) do
    dir = Path.join(System.tmp_dir!(), @prompts_dir)
    name = Base.encode16(:crypto.hash(:sha256, text), case: :lower) <> ".md"
    path = Path.join(dir, name)

    if File.exists?(path) do
      _ = File.touch(path)
      {:ok, path}
    else
      with :ok <- File.mkdir_p(dir),
           :ok <- publish(dir, path, text) do
        sweep_system_files()
        {:ok, path}
      end
    end
  end

  # A private name first, so a reader never sees half a file; if another VM won the race the
  # content is the same by construction, so its file stays and ours goes.
  defp publish(dir, path, text) do
    tmp = Path.join(dir, ".#{System.pid()}-#{System.unique_integer([:positive])}.tmp")

    with :ok <- File.write(tmp, text) do
      settle_published(File.rename(tmp, path), tmp, path)
    end
  end

  defp settle_published(:ok, _tmp, _path), do: :ok

  defp settle_published({:error, _reason}, tmp, path) do
    _ = File.rm(tmp)
    if File.exists?(path), do: :ok, else: {:error, :enoent}
  end

  @default_sweep_age :timer.hours(24) |> div(1000)

  @doc """
  Removes the system prompt files not used for `max_age` seconds (default one day, far above the
  longest session) and returns how many went. A session never outlives the age, so a live
  session's file is never removed.
  """
  @spec sweep_system_files(non_neg_integer()) :: non_neg_integer()
  def sweep_system_files(max_age \\ @default_sweep_age) do
    dir = Path.join(System.tmp_dir!(), @prompts_dir)
    limit = System.os_time(:second) - max_age

    case File.ls(dir) do
      {:ok, names} ->
        Enum.count(names, fn name ->
          path = Path.join(dir, name)

          match?(
            {:ok, %File.Stat{mtime: mtime}} when mtime < limit,
            File.stat(path, time: :posix)
          ) and File.rm(path) == :ok
        end)

      {:error, _reason} ->
        0
    end
  end

  defp message_text(%{content: content}) when is_binary(content), do: content
  defp message_text(%{content: content}), do: inspect(content)
  defp message_text(other), do: inspect(other)

  # Always removed afterwards, even when the call fails (see `chat/2`).
  @spec write_prompt(String.t()) :: Path.t()
  defp write_prompt(text) do
    path = Command.temp_path("factory-cli-prompt", ".txt")
    File.write!(path, text)
    path
  end

  # Best effort: the call's result is already in hand, so a failed removal only logs.
  @spec remove_prompt(Path.t()) :: :ok
  defp remove_prompt(path) do
    case File.rm(path) do
      :ok ->
        :ok

      {:error, :enoent} ->
        :ok

      {:error, reason} ->
        Logger.warning("could not remove the temporary prompt #{path}: #{inspect(reason)}")
    end
  end

  @doc """
  Parses the CLI output: one JSON event per line. Public so tests can feed known events.

  The map is open on purpose: `Command.run_split_streams/3` returns more keys (`reason`,
  `code`, `duration_ms`). With `root`, the path audit (half 2 of confinement) is on; without
  it (`parse/1`) the audit is off, as there is nothing to compare against.
  """
  @spec parse(
          %{
            :stdout => String.t(),
            :stderr => String.t(),
            optional(atom()) => term()
          },
          Path.t() | nil
        ) :: {:ok, Response.t()} | {:error, term()}
  def parse(result, root \\ nil)

  def parse(%{stdout: stdout, stderr: stderr} = output, root) do
    events = events(stdout)

    if sandbox_unavailable?(events, stderr) do
      warn_sandbox(events, stderr)
      {:error, :sandbox_unavailable}
    else
      case quota(events, stderr) do
        {:quota, reopens_at} -> {:error, {:quota, reopens_at}}
        :no_quota -> build(events, root, output)
      end
    end
  end

  # The CLI refusing to start because the required sandbox is missing: exit 1, a single error
  # `result` with `num_turns: 0` (reason in `errors`) and, on stderr, "sandbox required but
  # unavailable ... refusing to start without a working sandbox". Checked before everything,
  # since on the normal path that `result` would become `:refusal`. Both conditions are
  # required: the session did not start (only zero-turn `result`s; a started session writes
  # `system/init` first) and the text appears on stderr or in `errors`.
  @sandbox_unavailable ~r/sandbox required but unavailable|refusing to start without a working sandbox/i

  defp sandbox_unavailable?(events, stderr) do
    not_started?(events) and missing_sandbox_cause(events, stderr) != nil
  end

  # Also matches an empty stdout (no events).
  defp not_started?(events) do
    Enum.all?(events, &match?(%{"type" => "result", "num_turns" => 0}, &1))
  end

  defp missing_sandbox_cause(events, stderr) do
    errors =
      for %{"type" => "result", "errors" => [_ | _] = list} <- events,
          text <- list,
          is_binary(text),
          do: text

    texts = if is_binary(stderr), do: [stderr | errors], else: errors
    Enum.find(texts, &(&1 =~ @sandbox_unavailable))
  end

  defp warn_sandbox(events, stderr) do
    Logger.warning(
      "claude refused to start: the role has Bash and the required sandbox is unavailable " <>
        "(no command ran, nothing was spent). cause: " <>
        String.trim(missing_sandbox_cause(events, stderr))
    )
  end

  defp events(stdout) do
    stdout
    |> String.split("\n", trim: true)
    |> Enum.flat_map(fn line ->
      case Jason.decode(line) do
        {:ok, %{} = event} -> [event]
        # The CLI sometimes writes loose text; a noise line must not sink the dispatch.
        _ -> []
      end
    end)
  end

  # Quota hit, read from the events the CLI actually emits:
  #
  #     {"type":"rate_limit_event",
  #      "rate_limit_info":{"status":"allowed","resetsAt":1788236400, ...}}
  #
  # A status not starting with "allowed" ("allowed_warning" is still allowed) is a warning
  # about the account; it is a hit only when the call was not served (`served?/1`). The text
  # fallback uses the same recogniser as the warning path, but only over `fallback_text/2`,
  # never the whole stdout: the stream carries the session's own text and tool output, and an
  # agent that merely writes or reads the limit phrase must not turn a served call into a wall.
  defp quota(events, stderr) do
    structured = Enum.find(events, &wall?/1)
    served_warning = warning?(structured) and served?(events)
    text = fallback_text(events, stderr)

    cond do
      structured != nil and not served_warning ->
        {:quota, time(reopens_at(structured))}

      limit_message?(text) ->
        {:quota, time_in_text(text)}

      served_warning ->
        warn_limit(structured, events)
        :no_quota

      true ->
        :no_quota
    end
  end

  # Where the CLI writes its own notice: the `result` field, the `errors` of an error `result`
  # (the same source as `limit_error?/1`) and stderr. With no `result` (a stream cut by the wall
  # itself) only stderr is left.
  defp fallback_text(events, stderr) do
    result = Enum.find(events, &(&1["type"] == "result"))
    errors = if result, do: error_texts(result), else: []

    [stderr | errors]
    |> Enum.filter(&is_binary/1)
    |> Enum.join("\n")
  end

  # Only `rate_limit_event` is a warning; the older `usage_limit`/`rate_limit` subtypes are
  # the verdict itself.
  defp warning?(%{"type" => "rate_limit_event"}), do: true
  defp warning?(_event), do: false

  # The CLI's own errors: the subtype names a cause that is not the quota.
  @own_errors ["error_max_turns", "error_during_execution", "error_max_budget_usd"]

  # Called only with a non-allowed warning present:
  #   * no `result` -> not served;
  #   * own error subtype -> served, unless the error is caused by the limit;
  #   * any other `is_error: true` -> not served (the real hit arrives as
  #     `subtype: "success"` + `is_error: true`);
  #   * no error -> served if there was an answer (an assistant block or result text).
  defp served?(events) do
    case Enum.find(events, &(&1["type"] == "result")) do
      nil ->
        false

      %{"is_error" => true, "subtype" => subtype} = result when subtype in @own_errors ->
        not limit_error?(result)

      %{"is_error" => true} ->
        false

      result ->
        Enum.any?(events, &(event_blocks(&1) != [])) or text_in_result?(result)
    end
  end

  # Positive signal in an error `result`: HTTP 429, or a limit message in `result`/`errors`.
  defp limit_error?(result) do
    result["api_error_status"] in [429, "429"] or
      Enum.any?(error_texts(result), &limit_message?/1)
  end

  defp error_texts(result) do
    errors = if is_list(result["errors"]), do: result["errors"], else: []
    [result["result"] | errors]
  end

  # The single recogniser of the CLI's limit messages:
  #   * "You've hit your <window> limit|budget" (session, weekly, Opus, Sonnet, usage credit,
  #     monthly spend, fast, team's shared budget...); the middle never crosses a quote or a
  #     newline, so two JSON strings are never joined;
  #   * "monthly spend limit" without the prefix;
  #   * older forms: "limit reached", "usage limit", `rate_limit_error`, "rate limit exceeded".
  # A bare `rate.?limit` is excluded: every stream contains `rate_limit_event`.
  @limit_message ~r/hit your [^"\n]{0,60}?\b(?:limit|budget)\b|monthly spend limit|limit reached|usage limit|rate.?limit(?:_error|\s+exceeded)/i

  defp limit_message?(text) when is_binary(text), do: text =~ @limit_message
  defp limit_message?(_text), do: false

  defp text_in_result?(%{"result" => text}) when is_binary(text),
    do: String.trim(text) != ""

  defp text_in_result?(_result), do: false

  defp warn_limit(%{"rate_limit_info" => info} = event, events) do
    reopens = time(reopens_at(event))
    result = Enum.find(events, &(&1["type"] == "result")) || %{}

    Logger.warning(
      "rate_limit_event #{info["status"]} with the call SERVED (result #{result["subtype"]}, " <>
        "is_error: #{inspect(result["is_error"])}, not caused by the limit): " <>
        "not a quota hit. Window: #{info["rateLimitType"] || "unknown"}; " <>
        "resetsAt: #{if reopens, do: DateTime.to_iso8601(reopens), else: "unknown"}; " <>
        "overageStatus: #{info["overageStatus"] || "-"}; " <>
        "isUsingOverage: #{inspect(info["isUsingOverage"])}; " <>
        "unifiedWindows: #{inspect(info["unifiedWindows"])}"
    )
  end

  defp wall?(%{"type" => "rate_limit_event", "rate_limit_info" => %{"status" => status}}) do
    not String.starts_with?(status, "allowed")
  end

  defp wall?(event) do
    event["subtype"] in ["usage_limit", "rate_limit"] or event["type"] == "usage_limit"
  end

  defp reopens_at(%{"rate_limit_info" => %{} = info}) do
    info["resetsAt"] || info["resets_at"]
  end

  defp reopens_at(event), do: event["resetsAt"] || event["resets_at"]

  @doc """
  The quota window utilisation, when the CLI reports it (inside `rate_limit_event`), or `nil`
  when the event is absent. With several events, the LAST one (the freshest reading).
  `chat/2` hands it to `Factory.Quota.record_windows/2` at the end of every session.
  """
  @spec quota_windows(String.t()) :: %{String.t() => map()} | nil
  def quota_windows(stdout) do
    stdout
    |> events()
    |> Enum.reverse()
    |> Enum.find_value(fn
      %{"type" => "rate_limit_event", "rate_limit_info" => info} -> info["unifiedWindows"]
      _other -> nil
    end)
  end

  defp time(nil), do: nil

  defp time(value) when is_integer(value) do
    case DateTime.from_unix(value) do
      {:ok, at} -> at
      _ -> nil
    end
  end

  defp time(value) when is_binary(value) do
    case DateTime.from_iso8601(value) do
      {:ok, at, _} -> at
      _ -> nil
    end
  end

  defp time(_), do: nil

  defp time_in_text(text) do
    case Regex.run(~r/(\d{4}-\d{2}-\d{2}T[\d:]+(?:\.\d+)?Z?)/, text) do
      [_, iso] -> time(iso)
      _ -> text |> resets_fragment() |> Quota.reopen_time()
    end
  end

  # "You've hit your limit · resets 3:30am (America/Sao_Paulo)" -> "3:30am (America/Sao_Paulo)".
  # Until now only an ISO stamp in the text was read, so the real CLI phrase gave `nil` and the
  # factory polled with a backoff instead of waking at the announced time.
  defp resets_fragment(text) do
    case Regex.run(~r/resets\s+([^\n"]+)/i, text) do
      [_, fragment] -> fragment
      _ -> ""
    end
  end

  defp build(events, root, output) do
    blocks = Enum.flat_map(events, &event_blocks/1)
    result = Enum.find(events, &(&1["type"] == "result"))

    cond do
      result == nil and blocks == [] ->
        warn_unreadable_output(output)
        {:error, :unreadable_output}

      (outside_paths = outside_confinement(blocks, root)) != [] ->
        {:error, {:outside_confinement, outside_paths}}

      # The CLI died mid-session: it is not a finished turn, and "zero usage" would be a lie.
      result == nil ->
        {:error, :incomplete_stream}

      true ->
        {:ok,
         %Response{
           blocks: blocks,
           stop_reason: stop_reason(result),
           usage: usage(result),
           final_text: final_text(result, blocks),
           turns: model_turns(result)
         }}
    end
  end

  # The session's own turn count; anything else (absent, 0, not an integer) is one turn.
  defp model_turns(%{"num_turns" => turns}) when is_integer(turns) and turns > 0, do: turns
  defp model_turns(_result), do: 1

  # One CLI response holds the blocks of EVERY turn, so "the agent's last word" must be named:
  # the `result` event's text when it has one (a failed session's `result` is the error, not a
  # conclusion), else the text after the last tool call.
  defp final_text(%{"is_error" => true}, blocks), do: after_last_tool(blocks)

  defp final_text(%{"result" => text}, _blocks) when is_binary(text) and text != "", do: text

  defp final_text(_result, blocks), do: after_last_tool(blocks)

  defp after_last_tool(blocks) do
    blocks
    |> Enum.reverse()
    |> Enum.take_while(&(&1.type != :tool_use))
    |> Enum.reverse()
    |> Enum.filter(&(&1.type == :text))
    |> Enum.map_join(
      "
",
      & &1.text
    )
  end

  # No `result` and no block means the session said nothing readable. The return stays the bare
  # error; only the log gains the evidence (exit code and the tail of both streams).
  @proof_bytes 1_500

  defp warn_unreadable_output(output) do
    Logger.warning(
      "unreadable provider output (no result and no readable block): exit code " <>
        "#{inspect(Map.get(output, :code))}. stdout (last #{@proof_bytes} bytes): " <>
        inspect(last_bytes(Map.get(output, :stdout), @proof_bytes)) <>
        ". stderr (last #{@proof_bytes} bytes): " <>
        inspect(last_bytes(Map.get(output, :stderr), @proof_bytes))
    )
  end

  defp last_bytes(text, _n) when not is_binary(text), do: ""
  defp last_bytes(text, n) when byte_size(text) <= n, do: text
  defp last_bytes(text, n), do: binary_part(text, byte_size(text) - n, n)

  # Path audit (half 2 of confinement), using the same function as the factory's own tools.
  # Calls to the factory's tool server are skipped: they were judged BEFORE running, and a
  # refused one already reached the model as an error result. Auditing them again would throw
  # away a session that obeyed the refusal and finished the rest of the work.
  defp outside_confinement(_blocks, nil), do: []

  defp outside_confinement(blocks, root) do
    blocks
    |> Enum.filter(&(&1.type == :tool_use and not tool_server_call?(&1)))
    |> Enum.flat_map(&audited_paths/1)
    |> Enum.uniq()
    |> Enum.filter(&outside_root?(root, &1))
  end

  # The CLI itself saves big tool results (a WebFetch PDF) under
  # `<config>/projects/<cwd>/<session>/tool-results/` and tells the model to Read them: reading
  # that is not an escape. Writes there, and reads elsewhere in the config dir, still are.
  @read_tools ~w(Read Grep Glob)

  defp audited_paths(%{name: name} = block) when name in @read_tools,
    do: block |> block_paths() |> Enum.reject(&cli_tool_result?/1)

  defp audited_paths(block), do: block_paths(block)

  defp cli_tool_result?(path) do
    config = System.get_env("CLAUDE_CONFIG_DIR") || Path.join(System.user_home!(), ".claude")
    prefix = config |> Path.expand() |> Path.split() |> Kernel.++(["projects"])
    parts = path |> Path.expand() |> Path.split()

    Enum.take(parts, length(prefix)) == prefix and
      match?([_cwd, _session, "tool-results", _file | _], Enum.drop(parts, length(prefix)))
  end

  @served_prefix "mcp__#{ToolServer.server_name()}__"

  defp tool_server_call?(%{name: name}) when is_binary(name),
    do: String.starts_with?(name, @served_prefix)

  defp tool_server_call?(_block), do: false

  defp block_paths(%{arguments: arguments}) do
    arguments
    |> Enum.filter(fn {key, value} -> key in @path_keys and is_binary(value) end)
    |> Enum.map(fn {_key, value} -> value end)
  end

  defp outside_root?(root, path) do
    match?({:error, _reason}, Confinement.resolve(root, path))
  end

  defp event_blocks(%{"type" => "assistant", "message" => %{"content" => content}}) do
    Enum.map(content, &translate_block/1)
  end

  defp event_blocks(_event), do: []

  # The rest of the factory must not know which provider is running.
  defp translate_block(%{"type" => "text", "text" => text}) do
    %{type: :text, text: text}
  end

  defp translate_block(%{"type" => "tool_use"} = block) do
    %{
      type: :tool_use,
      id: block["id"],
      name: block["name"],
      arguments: block["input"] || %{}
    }
  end

  # Extended thinking has its own type (it appears in almost every response) and keeps the
  # `signature`, which is what allows sending the block back to the model.
  defp translate_block(%{"type" => "thinking"} = block) do
    %{type: :thinking, text: block["thinking"], signature: block["signature"]}
  end

  defp translate_block(other), do: %{type: :unknown, raw: other}

  # Reads only the terminal `result` event, never the accumulated blocks.
  defp stop_reason(result) do
    cond do
      result["subtype"] == "error_max_turns" -> :max_turns
      result["is_error"] == true -> :refusal
      true -> :end_turn
    end
  end

  # Usage of a real dispatch, from the `result` event. This becomes the autopilot's spend, so
  # under-counting here means spending past the cap. Tokens come from `modelUsage` (which also
  # counts the CLI's auxiliary calls), falling back to `usage`; the TTL from
  # `usage.cache_creation`.
  defp usage(result) do
    raw = result["usage"] || %{}
    tokens = tokens(result["modelUsage"], raw)

    %Usage{
      input_tokens: tokens.input,
      cache_write_tokens: tokens.write,
      cache_read_tokens: tokens.read,
      output_tokens: tokens.output,
      duration_ms: number(result["duration_ms"]),
      cache_ttl:
        cache_ttl(raw["cache_creation"], tokens.write, raw["cache_creation_input_tokens"]),
      reported_cost_usd: reported_cost(result["total_cost_usd"])
    }
  end

  # The dollar figure the CLI itself reports for the whole session (auxiliary calls included):
  # when the `result` carries it, it is the cost; the price table is for streams without one.
  defp reported_cost(value) when is_number(value) and value >= 0, do: value / 1
  defp reported_cost(_other), do: nil

  # Sums every model in `modelUsage`; auxiliary calls are priced at the dispatch model's
  # price, which errs on the safe (higher) side.
  defp tokens(%{} = per_model, _raw) when map_size(per_model) > 0 do
    per_model
    |> Map.values()
    |> Enum.reduce(%{input: 0, write: 0, read: 0, output: 0}, fn model, acc ->
      %{
        input: acc.input + number(model["inputTokens"]),
        write: acc.write + number(model["cacheCreationInputTokens"]),
        read: acc.read + number(model["cacheReadInputTokens"]),
        output: acc.output + number(model["outputTokens"])
      }
    end)
  end

  defp tokens(_per_model, raw) do
    %{
      input: number(raw["input_tokens"]),
      write: number(raw["cache_creation_input_tokens"]),
      read: number(raw["cache_read_input_tokens"]),
      output: number(raw["output_tokens"])
    }
  end

  # Cache-write TTL, which sets the multiplier (1.25x for 5 min, 2.0x for 1 h):
  #   * no write -> `:no_cache`;
  #   * no TTL breakdown -> `:no_cache` ("unknown", priced at 0.0x), with a warning;
  #   * only 5 min -> `:five_minutes`;
  #   * any 1 h write -> `:one_hour`. Both TTLs in one dispatch are charged at 2.0x (never
  #     below the exact cost), with a warning.
  # `breakdown` describes the main model's writes, so it is compared with the main model's
  # `cache_creation_input_tokens` (`same_source`), not with the all-model sum in `write`.
  defp cache_ttl(breakdown, write, same_source \\ nil)

  defp cache_ttl(_breakdown, 0, _same_source), do: :no_cache

  defp cache_ttl(%{} = breakdown, write, same_source) do
    covered = if is_integer(same_source), do: same_source, else: write
    five_minutes = number(breakdown["ephemeral_5m_input_tokens"])
    one_hour = number(breakdown["ephemeral_1h_input_tokens"])

    cond do
      five_minutes > 0 and one_hour > 0 ->
        Logger.warning(
          "dispatch with both cache TTLs (5 min: #{five_minutes}, 1 h: #{one_hour}); " <>
            "all writes (#{write}) charged at 2.0x, above the exact cost"
        )

        :one_hour

      five_minutes > 0 and one_hour == 0 and five_minutes >= covered ->
        :five_minutes

      true ->
        :one_hour
    end
  end

  defp cache_ttl(_no_breakdown, write, _same_source) do
    Logger.warning(
      "CLI result without usage.cache_creation: #{write} cache-write tokens " <>
        "with unknown TTL, charged at 0.0x"
    )

    :no_cache
  end

  defp number(value) when is_integer(value), do: value
  defp number(_), do: 0
end
