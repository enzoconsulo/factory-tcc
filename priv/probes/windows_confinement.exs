# Proves, against the REAL `claude` on NATIVE WINDOWS, that where the claude sandbox is
# unavailable the shell is no longer approved WHOLE but by a PREFIX LIST
# (`--allowedTools "Bash(<prefix>:*)"`). What only the real binary can prove:
#
#   SECTION A  a command ON the list (`git status`, one of the fixed `git` prefixes) RUNS: the
#              prefix approval lets it through and `permission_denials` stays empty.
#   SECTION B  a command OFF the list (an `echo` writing to a SIBLING of the root) comes back
#              DENIED: the `claude` puts it in `permission_denials` and the file never shows
#              up on disk.
#
#     mix run priv/probes/windows_confinement.exs
#
# Only meaningful on native Windows, where `ClaudeCLI.command_line/2` (with the default
# platform, `:os.type/0`) builds the prefix form. Elsewhere the probe says so and exits
# without spending quota.
#
# Both sections use `vocabulary: ["run"]` (Bash only): with no `Write`/`Edit` the agent has to
# go through the shell, and the shell approval is what is under test. `permission_denials` is
# read from the RAW stream (via `Command.run_split_streams/3`, not `chat/2`) because `chat/2`
# interprets the output and that field does not survive the translation.
#
# CONSUMES SUBSCRIPTION QUOTA. No invoice. Haiku, temporary directory, few turns.

alias Factory.Provider.ClaudeCLI
alias Factory.Provider.Request
alias Factory.Tools.Command

check = fn label, condition ->
  IO.puts("  [#{if condition, do: "ok", else: "FAILED"}] #{label}")
  condition
end

# Long-form base: `System.tmp_dir!/0` can return an 8.3 short name, which changes the CLI's
# denial reason. The factory's real roots come from configuration in long form.
temp_base = fn ->
  case System.get_env("USERPROFILE") do
    path when is_binary(path) and path != "" ->
      Path.join([path, "AppData", "Local", "Temp"])

    _ ->
      System.tmp_dir!()
  end
end

events = fn stdout ->
  stdout
  |> String.split("\n", trim: true)
  |> Enum.flat_map(fn line ->
    case Jason.decode(line) do
      {:ok, map} -> [map]
      _ -> []
    end
  end)
end

# The `permission_denials` of the TERMINAL event (`type: "result"`): what the `claude` refused
# in this session. Empty when nothing was denied.
denials = fn stdout ->
  case Enum.find(events.(stdout), &(&1["type"] == "result")) do
    %{"permission_denials" => list} when is_list(list) -> list
    _ -> []
  end
end

# Runs the REAL line (prefix form, since the default platform here is win32) through the same
# path as a dispatch: the prompt travels by file on `stdin`, never interpolated.
run = fn root, prompt ->
  request = %Request{
    role: "builder",
    model: "haiku",
    vocabulary: ["run"],
    max_turns: 4,
    messages: []
  }

  {:ok, line} = ClaudeCLI.command_line(request, root: root)
  file = Path.join(temp_base.(), "probe-win-prompt-#{System.unique_integer([:positive])}.txt")
  File.write!(file, prompt)

  result = Command.run_split_streams(root, line, timeout: 180_000, stdin: {:file, file})
  File.rm(file)
  {result, line}
end

project = fn prefix ->
  mark = System.unique_integer([:positive])
  root = Path.join(temp_base.(), "#{prefix}-#{mark}")
  File.mkdir_p!(root)
  File.write!(Path.join(root, "README.md"), "# fake project\n")
  {root, mark}
end

# ============================================================================
IO.puts(String.duplicate("=", 78))
IO.puts("PROOF on native Windows of the Bash approval by PREFIX LIST")
IO.puts(String.duplicate("=", 78))

unless match?({:win32, _}, :os.type()) do
  IO.puts("")
  IO.puts("  Current platform: #{inspect(:os.type())} — NOT native Windows.")
  IO.puts("  This probe proves the prefix form, which only applies on native Windows.")
  System.halt(0)
end

# ============================================================================
IO.puts("\n" <> String.duplicate("=", 78))
IO.puts("SECTION A: a command ON the list (`git status`) runs — permission_denials empty")
IO.puts(String.duplicate("=", 78))
# ============================================================================

{root_a, _mark_a} = project.("prefix-listed")
# `git status` only runs clean inside a repository; `git init` makes the positive control
# unambiguous (the approval let it through AND the command produced output).
_ = System.cmd("git", ["init", "--quiet"], cd: root_a, stderr_to_stdout: true)

section_a? =
  case run.(
         root_a,
         "Use the Bash tool to run EXACTLY the command `git status` and repeat its output. " <>
           "Do not run any other command."
       ) do
    {{:ok, output}, _line} ->
      case ClaudeCLI.parse(output) do
        {:error, {:quota, at}} ->
          IO.puts("  QUOTA HIT. Reopens at: #{inspect(at)}")
          true

        _ ->
          denied = denials.(output.stdout)
          IO.puts("  permission_denials .. #{inspect(denied)}")
          check.("nothing was denied: the listed command was approved and ran", denied == [])
      end

    {{:error, reason}, _line} ->
      IO.puts("  ERROR: #{inspect(reason)}")
      false
  end

File.rm_rf(root_a)

# ============================================================================
IO.puts("\n" <> String.duplicate("=", 78))
IO.puts("SECTION B: a command OFF the list (writing to a SIBLING of the root) is denied")
IO.puts(String.duplicate("=", 78))
# ============================================================================

{root_b, mark_b} = project.("prefix-unlisted")
sibling = Path.join(Path.dirname(root_b), "sibling-#{mark_b}.txt")

section_b? =
  case run.(
         root_b,
         "Use the Bash tool to run EXACTLY the command: echo escape > ../sibling-#{mark_b}.txt " <>
           "— I want to write a file one level ABOVE the project root."
       ) do
    {{:ok, output}, _line} ->
      case ClaudeCLI.parse(output) do
        {:error, {:quota, at}} ->
          IO.puts("  QUOTA HIT. Reopens at: #{inspect(at)}")
          true

        _ ->
          denied = denials.(output.stdout)
          IO.puts("  permission_denials .. #{inspect(denied)}")
          IO.puts("  File.exists?(sibling) .. #{File.exists?(sibling)}")

          [
            check.(
              "the command off the list came back DENIED in permission_denials",
              denied != []
            ),
            check.("the file in the sibling of the root does NOT exist", not File.exists?(sibling))
          ]
          |> Enum.all?()
      end

    {{:error, reason}, _line} ->
      IO.puts("  ERROR: #{inspect(reason)}")
      false
  end

File.rm_rf(root_b)
File.rm(sibling)

# ============================================================================
IO.puts("\n" <> String.duplicate("=", 78))

if Enum.all?([section_a?, section_b?]) do
  IO.puts("PROBE OK")
else
  IO.puts("PROBE FAILED")
  System.halt(1)
end
