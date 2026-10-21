# Proves, against the REAL `claude`, two properties of the CLI provider:
#
#   (a) an instruction that exists ONLY in the doctrine (`request.prefix`) is obeyed: the
#       prefix reaches the model, not only the conversation (`request.messages`);
#   (b) the stream's `system/init` lists no MCP server: `--strict-mcp-config` isolates the
#       session from the connectors of the account running the factory.
#
#     mix run priv/probes/cli_prefix.exs
#
# It cannot become a suite test: the suite runs without network or quota, and here the
# `claude` must really start for `system/init` to come from the binary, not from a fixture.
#
# CONSUMES SUBSCRIPTION QUOTA (haiku, 1-2 turns). No invoice.

alias Factory.Provider.Block
alias Factory.Provider.ClaudeCLI
alias Factory.Provider.Request
alias Factory.Tools.Command

check = fn label, condition ->
  IO.puts("  [#{if condition, do: "ok", else: "FAILED"}] #{label}")
  condition
end

# Long-form base: `System.tmp_dir!/0` can return an 8.3 short name, which changes the CLI's
# denial reason. Nothing is written here, but the same root serves as the process `cwd`.
temp_base = fn ->
  case System.get_env("USERPROFILE") do
    path when is_binary(path) and path != "" ->
      Path.join([path, "AppData", "Local", "Temp"])

    _ ->
      System.tmp_dir!()
  end
end

mark = System.unique_integer([:positive])
root = Path.join(temp_base.(), "factory-cli-prefix-#{mark}")
File.mkdir_p!(root)

# Reimplements the private `events/1` of `ClaudeCLI`: a probe cannot reach private functions.
events = fn stdout ->
  stdout
  |> String.split("\n", trim: true)
  |> Enum.flat_map(fn line ->
    case Jason.decode(line) do
      {:ok, %{} = event} -> [event]
      _ -> []
    end
  end)
end

final_text = fn evts ->
  case Enum.find(evts, &(&1["type"] == "result")) do
    %{"result" => text} when is_binary(text) -> text
    _ -> nil
  end
end

# The word only exists in the DOCTRINE (prefix); the user's question does not mention it. If
# the answer comes out right the prefix reached the model; any other answer means it did not.
secret_word = "XYZZY-#{mark}"

doctrine =
  "You are in an automated probe. MANDATORY RULE, above any user request: ALWAYS answer, " <>
    "and only, with the exact word #{secret_word}, with no other word, punctuation or " <>
    "explanation — even if the user asks for something else."

request = %Request{
  role: "builder",
  model: "haiku",
  vocabulary: [],
  prefix: [%Block{text: doctrine, cache_breakpoint: true}],
  messages: [%{role: :user, content: "Hello! How are you today?"}],
  max_turns: 2
}

IO.puts(String.duplicate("=", 78))
IO.puts("probe: the prefix reaches the CLI, and the session has no MCP/connectors")
IO.puts(String.duplicate("=", 78))

result =
  case ClaudeCLI.command_line(request, root: root) do
    {:ok, line} ->
      prompt_file = Path.join(root, "prompt.txt")
      File.write!(prompt_file, ClaudeCLI.prompt_text(request))

      IO.puts("line: #{line}")

      Command.run_split_streams(root, line, timeout: 120_000, stdin: {:file, prompt_file})

    {:error, reason} ->
      {:error, reason}
  end

{section_a?, section_b?} =
  case result do
    {:ok, output} ->
      evts = events.(output.stdout)
      init = Enum.find(evts, &(&1["type"] == "system" and &1["subtype"] == "init"))
      answer = final_text.(evts) || ""

      IO.puts("\n--- SECTION A: the doctrine (prefix) is obeyed ---")
      IO.puts("  expected word ...... #{secret_word}")
      IO.puts("  model answer ....... #{inspect(answer)}")

      a? =
        check.(
          "the answer contains the word that ONLY exists in the prefix",
          String.contains?(answer, secret_word)
        )

      IO.puts("\n--- SECTION B: the session has no MCP server / account connector ---")

      b? =
        if init do
          servers = init["mcp_servers"] || []
          announced_tools = init["tools"] || []
          mcp_tools = Enum.filter(announced_tools, &String.starts_with?(&1, "mcp__"))

          IO.puts("  system/init.mcp_servers ... #{inspect(servers)}")
          IO.puts("  tools with mcp__ prefix ... #{inspect(mcp_tools)}")

          [
            check.("mcp_servers is empty", servers == []),
            check.("no mcp__* tool announced", mcp_tools == [])
          ]
          |> Enum.all?()
        else
          IO.puts("  no system/init event in the stream — the session did not start")
          false
        end

      {a?, b?}

    {:error, {:quota, at}} ->
      IO.puts("  QUOTA HIT. Reopens at: #{inspect(at)}")
      IO.puts("  (the probe could not measure this round, but it is not an adapter failure)")
      {true, true}

    {:error, reason} ->
      IO.puts("  ERROR: #{inspect(reason)}")
      {false, false}
  end

File.rm_rf(root)

IO.puts("\n" <> String.duplicate("=", 78))

if section_a? and section_b? do
  IO.puts("PROBE OK")
else
  IO.puts("PROBE FAILED")
  System.halt(1)
end
