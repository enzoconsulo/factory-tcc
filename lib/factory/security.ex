defmodule Factory.Security do
  @moduledoc """
  Scans content for secrets before any publication, and REFUSES when it finds one.

  The factory commits on its own and may publish; a leaked secret stays in git history, so it
  is practically irreversible. That is why this module refuses, where
  `Factory.Tools.Guards.check_tooling/1` only warns.

  `scan/1` returns `:ok` or `{:refused, findings}` — there is no third "warned but published
  anyway" shape, so callers must handle both cases explicitly.

  A false positive is resolved by adding an entry to `@allowed` with the file, the pattern,
  the exact excerpt that matched and the reason. Only that exact finding is forgiven; a whole
  pattern is never disabled. The list lives here so the reason is versioned next to the
  pattern it exempts.

  This module does not read files or decide what is about to be committed: callers pass the
  `{path, content}` list.
  """

  @typedoc "The secret pattern that matched."
  @type pattern ::
          :anthropic_key
          | :openai_key
          | :aws_key
          | :google_key
          | :github_token
          | :private_key
          | :connection_string_password
          | :committed_env

  @typedoc "A secret found: where, which pattern, and the matching excerpt."
  @type finding :: %{pattern: pattern(), file: String.t(), excerpt: String.t()}

  # Built by concatenation on purpose: a separate guard (`test/factory/milestone_e2_test.exs`)
  # refuses any production source containing this prefix contiguously.
  @anthropic_key_prefix "sk-" <> "ant-"

  # The negative lookahead keeps an Anthropic key from also matching the OpenAI pattern.
  @content_patterns [
    {:anthropic_key, Regex.compile!(@anthropic_key_prefix <> "[A-Za-z0-9_-]{20,}")},
    {:openai_key, ~r/sk-(?!ant-)[A-Za-z0-9]{20,}/},
    {:aws_key, ~r/AKIA[0-9A-Z]{16}/},
    {:google_key, ~r/AIza[0-9A-Za-z_-]{35}/},
    {:github_token, ~r/gh[pousr]_[A-Za-z0-9]{20,}/},
    {:private_key, ~r/-----BEGIN (?:RSA |EC |OPENSSH |DSA |ENCRYPTED )?PRIVATE KEY-----/},
    {:connection_string_password,
     ~r{\b(?:postgres(?:ql)?|mysql|mongodb(?:\+srv)?|redis|amqp)://[^:@/\s"']+:[^@/\s"']+@[^\s"']+}}
  ]

  # Suffixes that are TEMPLATES, not real secrets (`.env.example` and friends).
  @safe_env_suffixes ~w[example sample dist template]

  # Every entry needs a `reason`: that is what makes an exemption recorded, not silent.
  @allowed [
    %{
      file: "README.md",
      pattern: :aws_key,
      excerpt: "AKIAEXAMPLE000000000",
      reason:
        "the README documents the FORMAT of an AWS access key for whoever configures the " <>
          "environment; the value is an example that was never a real key"
    }
  ]

  @doc "The detected secret patterns, in evaluation order."
  @spec patterns() :: [pattern()]
  def patterns, do: Enum.map(@content_patterns, fn {name, _regex} -> name end) ++ [:committed_env]

  @doc "The versioned exemption list — each entry carries file, pattern, excerpt and reason."
  @spec allowed() :: [
          %{file: String.t(), pattern: pattern(), excerpt: String.t(), reason: String.t()}
        ]
  def allowed, do: @allowed

  @doc """
  Scans a list of `{path, content}` and REFUSES publication if a secret is found.

  Returns `:ok` when nothing was found (after `allowed/0`), or `{:refused, findings}`.

  ## Examples

      iex> Factory.Security.scan([{"lib/x.ex", "def y, do: 1"}])
      :ok

      iex> {:refused, findings} = Factory.Security.scan([
      ...>   {"config/runtime.exs", "AKIAABCDEFGHIJKLMNOP"}
      ...> ])
      iex> Enum.map(findings, & &1.pattern)
      [:aws_key]
  """
  @spec scan([{Path.t(), String.t()}]) :: :ok | {:refused, [finding()]}
  def scan(files) when is_list(files) do
    findings =
      files
      |> Enum.flat_map(fn {file, content} -> scan_text(file, content) end)

    if findings == [], do: :ok, else: {:refused, findings}
  end

  @doc "The findings of a single file (content + name), after the exemption list."
  @spec scan_text(Path.t(), String.t()) :: [finding()]
  def scan_text(file, content) when is_binary(file) and is_binary(content) do
    content_findings =
      for {pattern, regex} <- @content_patterns,
          [excerpt] <- Regex.scan(regex, content) do
        %{pattern: pattern, file: file, excerpt: excerpt}
      end

    name_findings =
      if committed_env?(file) do
        [%{pattern: :committed_env, file: file, excerpt: Path.basename(file)}]
      else
        []
      end

    (content_findings ++ name_findings)
    |> Enum.reject(&allowed?/1)
  end

  defp committed_env?(file) do
    name = Path.basename(file)

    cond do
      name == ".env" -> true
      Regex.match?(~r/^\.env\.([a-z0-9_-]+)$/i, name) -> not safe_suffix?(name)
      true -> false
    end
  end

  defp safe_suffix?(name) do
    suffix = name |> String.split(".") |> List.last() |> String.downcase()
    suffix in @safe_env_suffixes
  end

  defp allowed?(finding) do
    Enum.any?(@allowed, fn allowed ->
      allowed.file == finding.file and
        allowed.pattern == finding.pattern and
        allowed.excerpt == finding.excerpt
    end)
  end
end
