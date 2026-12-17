defmodule Factory.InterfaceGate.Detector do
  @moduledoc """
  The pattern detector of the interface gate (FAB-404.10): `npx --yes impeccable@4.9.2 detect
  --json <targets>` (Apache-2.0, no model, no key), through `Factory.Tools.Command`, with
  `DO_NOT_TRACK=1` and a time limit of its own.

  The version is PINNED: the rule catalog (`priv/interface_gate/rules.md`) and the default
  blocking list were chosen from this version's `detect --list-rules`. Change both together.

  | end | result |
  |---|---|
  | exit 0 (clean) or 2 (findings), with its json | `{:ok, findings}` |
  | any other exit, a timeout, no `npx`, no network | `{:unavailable, reason}` |
  | exit 0/2 with output that is not its json | `{:unavailable, reason}` |

  `unavailable` is never a failure: the detector could not answer, the delivery is not judged.
  """

  alias Factory.Tools.Command

  @version "4.9.2"
  @timeout_ms 180_000
  @tail_chars 600

  @typedoc "A finding as the detector reports it, before the gate decides if it blocks."
  @type finding :: %{
          rule: String.t(),
          severity: String.t(),
          file: String.t(),
          line: non_neg_integer(),
          detail: String.t()
        }

  @doc "The command, program and the arguments before `detect`, at the pinned version."
  @spec command() :: {String.t(), [String.t()]}
  def command, do: {"npx", ["--yes", "impeccable@#{@version}"]}

  @doc "The environment the detector runs with."
  @spec env() :: [{String.t(), String.t()}]
  def env, do: [{"DO_NOT_TRACK", "1"}]

  @doc """
  Runs the detector on `targets` (paths relative to `root`, or URLs) inside `root`. Options:
  `:detector` (`{program, args}`, default `command/0`) and `:timeout` (ms, default 180 000: the
  first run downloads the package).
  """
  @spec run([String.t()], Path.t(), keyword()) :: {:ok, [finding()]} | {:unavailable, String.t()}
  def run(targets, root, opts \\ []) do
    {program, prefix} = Keyword.get(opts, :detector) || command()
    timeout = Keyword.get(opts, :timeout, @timeout_ms)

    case Command.run(root, program, prefix ++ ["detect", "--json" | targets],
           timeout: timeout,
           env: env()
         ) do
      {:ok, %{reason: :normal, code: code, stdout: output}} when code in [0, 2] ->
        parse(output)

      {:ok, %{reason: :timeout}} ->
        {:unavailable, "the pattern detector ran past its #{timeout} ms"}

      {:ok, %{code: code, stdout: output, stderr: errors}} ->
        {:unavailable, "the pattern detector exited with #{code}: #{tail(output <> errors)}"}

      {:error, {:executable_missing, name}} ->
        {:unavailable, "the pattern detector did not run: `#{name}` is not installed"}

      {:error, reason} ->
        {:unavailable, "the pattern detector did not run: #{inspect(reason)}"}
    end
  end

  @doc """
  Reads the detector's `--json` output: a list of `antipattern`, `name`, `severity`, `file`,
  `line`, `snippet`. Lines around the list (npm's warnings) are skipped.
  """
  @spec parse(String.t()) :: {:ok, [finding()]} | {:unavailable, String.t()}
  def parse(output) do
    with [json] <- Regex.run(~r/^\[.*\]/ms, output),
         {:ok, list} when is_list(list) <- Jason.decode(json) do
      {:ok, for(%{} = raw <- list, do: finding(raw))}
    else
      _ -> {:unavailable, "the pattern detector's output is unreadable: #{tail(output)}"}
    end
  end

  defp finding(raw) do
    name = to_string(raw["name"] || raw["antipattern"])
    snippet = raw["snippet"] |> to_string() |> String.trim()

    %{
      rule: to_string(raw["antipattern"]),
      severity: to_string(raw["severity"] || "warning"),
      file: to_string(raw["file"] || ""),
      line: line(raw["line"]),
      detail: if(snippet == "", do: name, else: "#{name}: #{snippet}")
    }
  end

  defp line(line) when is_integer(line) and line >= 0, do: line
  defp line(_other), do: 0

  # Graphemes, not bytes: a cut in the middle of a UTF-8 character would break the report.
  defp tail(text) do
    text = String.trim(text)

    if String.length(text) <= @tail_chars,
      do: text,
      else: "..." <> String.slice(text, -@tail_chars, @tail_chars)
  end
end
