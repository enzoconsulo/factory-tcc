defmodule Factory.Criteria.FailureClass do
  @moduledoc """
  When a criterion does not pass, is the problem the COMMAND or the DELIVERY? Pure.

  Without this distinction everything that fails goes back to the builder, treating "the test
  failed" and "the command does not exist" alike — and the builder, who may not change
  criteria, gets dispatched again and again to fix something that was already right.

  | class | what happened | consequence |
  |---|---|---|
  | `:broken_tool` | the command evaluated nothing | no cycle spent; the criterion must be fixed |
  | `:environment` | the machine got in the way | rerun ONCE; no cycle spent |
  | `:delivery` | it ran and the result is wrong | spends a cycle; back to the builder |

  The tool-error phrases (`unknown option`, `command not found`, `Missing script`...) only count
  in the first non-empty lines of the output and on a non-zero exit: a suite that fails and
  prints them inside a test name is a failing delivery.

  The hard case is "target not found", which looks identical in both directions. The
  discriminator is the disk, not the message: a target that exists and does not load is a tool
  problem; a target that does not exist is a real failure (the task should have created it).
  The target only counts when it is an argument of the command itself.

  A terminal replay (`Factory.SimulatedUsers.replay_command/2`) that fails without the driver's
  `terminal-driver: started` line never reached the driver: `:environment` (FAB-705.9); so for
  the real window's, with `window-driver: started` (FAB-705.10). Exit 2 of either: `:environment`.

  When in doubt, `:delivery`: erring towards failing costs at most one cycle; erring the other
  way lets defects through.

  A binary the shell does not know is the criterion's problem, except when the project's own
  manifest declares it (FAB-405.5): `'vitest' is not recognized` with `vitest` in the
  `package.json` means the dependencies are not installed in the tree, which the machine
  fixes. The caller says what the manifest declares (`:declares_tool`); only `package.json`
  is read for now (`manifest_declares?/2`).
  """

  alias Factory.SimulatedUsers

  @typedoc "Why the command did not pass."
  @type t :: :broken_tool | :environment | :delivery

  @typedoc """
  What is known about the failed run. `exists_on_disk` is a function so that this module stays
  pure; the caller resolves paths against the project root.
  """
  @type context :: %{
          optional(:signal) => String.t() | nil,
          optional(:output_cap) => boolean(),
          optional(:exists_on_disk) => (String.t() -> boolean()),
          optional(:declares_tool) => (String.t() -> boolean()),
          argv: [String.t()],
          output: String.t(),
          code: integer() | String.t() | nil,
          timed_out: boolean()
        }

  # Exit codes meaning "could not even start", always tied to a binary. 127 and 9009 come from
  # the command interpreter, so they apply to any binary.
  @misuse %{
    "*" => [127, 9009],
    "node" => [9],
    "git" => [129]
  }

  # A native crash on Windows arrives as an error NTSTATUS exit code (>= 0xC0000000), e.g.
  # 0xC0000409 (stack buffer overrun) and 0xC0000005 (access violation).
  @ntstatus_floor 0xC0000000

  # The machine got in the way, in two kinds. Exhaustion KILLS the process, so it is the last
  # thing printed and only counts at the tail: the same words in the middle are the suite's text.
  @exhaustion_signals [
    ~r/\bENOMEM\b/,
    ~r/\bEMFILE\b/,
    ~r/\bENFILE\b/,
    ~r/JavaScript heap out of memory/i,
    ~r/runtime: out of memory/i,
    ~r/\bMemoryError\b/,
    ~r/\berlang.*out of memory\b/i
  ]

  # A system error a test RECEIVES (a port held by someone else; EBUSY and EPERM cover files
  # locked by cloud sync) is reported in the middle, above the runner's summary. As a bare word
  # it only counts at the tail, like exhaustion; on any line it counts only in the runtime's
  # error format, which a test name does not have: `Error: listen EADDRINUSE`, Node's
  # `<syscall> <CODE>: <description>` (Jest drops the `Error: ` prefix) and `code: 'EPERM'`.
  @system_error_words [
    ~r/\bEAGAIN\b/,
    ~r/\bEADDRINUSE\b/,
    ~r/\bECONNRESET\b/,
    ~r/\bETIMEDOUT\b/,
    ~r/\bEBUSY\b/,
    ~r/\bEPERM\b/
  ]

  # Each names the code in the runtime's error format.
  @system_error_signals [
    ~r/\bError: (?:\w+ )?(E(?:ADDRINUSE|CONNRESET|TIMEDOUT|AGAIN|BUSY|PERM))\b/,
    ~r/\b(E(?:ADDRINUSE|CONNRESET|TIMEDOUT|AGAIN|BUSY|PERM)): [a-z]/,
    ~r/\bcode: ['"](E(?:ADDRINUSE|CONNRESET|TIMEDOUT|AGAIN|BUSY|PERM))['"]/
  ]

  # A port held by someone else, in the wording of each stack (`port_in_use?/1`).
  @port_in_use ~r/\beaddrinuse\b|address already in use|only one usage of each socket address|\bos error (?:98|48|10048)\b/i

  # The binary does not exist. These are SHELL messages (English and Portuguese Windows, and
  # `sh`/`dash`, which say `sh: 1: x: not found`). The accented letters are alternations, not
  # classes: without the `u` flag a class holds BYTES, and `[aã]` never matched the `ã` of a real
  # `não é reconhecido`.
  @missing_binary_signals [
    ~r/\bcommand not found\b/i,
    ~r/is not recognized as an internal or external command/i,
    ~r/n(?:a|ã)o (?:e|é) reconhecido como um comando/i,
    ~r/^(?:\/bin\/)?sh: (?:\d+: )?[^\s:]+: not found$/m,
    ~r/\bspawn\b[^\n]*\bENOENT\b/i
  ]

  # The binary exists but did not understand the request. `argument` sits next to `option`
  # because real `git` says `fatal: unrecognized argument: --x`. A missing signal here does not
  # fail loudly: it misclassifies a broken criterion as `:delivery`.
  @invalid_option_signals [
    ~r/\bbad option\b/i,
    ~r/\bunknown option\b/i,
    ~r/\bunrecognized option\b/i,
    ~r/\binvalid option\b/i,
    ~r/\bunknown argument\b/i,
    ~r/\bunrecognized argument\b/i,
    ~r/\bunknown switch\b/i,
    ~r/\bMissing script\b/i,
    ~r/\bThe task .* could not be found\b/i,
    ~r/\bunknown flag\b/i
  ]

  # The TARGET the command could not open, when the error names one; one pattern per ecosystem.
  @target_patterns [
    ~r/Cannot find module ['"]([^'"]+)['"]/,
    ~r/Cannot find package ['"]([^'"]+)['"]/,
    ~r/can't open file ['"]([^'"]+)['"]/i,
    ~r/No such file or directory: ['"]([^'"]+)['"]/i,
    ~r/no Go files in (\S+)/,
    ~r/Could not find file ['"]([^'"]+)['"]/i,
    ~r/MSB1009[^\n]*?([^\s"']+\.(?:sln|csproj|fsproj|vbproj))/i
  ]

  @doc "The sentence for a command stopped at the output cap (a `:delivery` failure)."
  @spec output_cap_explanation() :: String.t()
  def output_cap_explanation, do: "the command printed more than 16 MiB and was stopped"

  @doc """
  Classifies why the command did not pass.

  The order of the checks is part of the rule: a suite left hanging by its own test is the
  delivery's and comes before everything; unambiguous environment signals come next; machine
  errors come last. Resource exhaustion, and a system-error code as a bare word, only read the
  TAIL of the output (exhaustion kills the process, so it is the last thing printed), because the
  same words in the middle of a long output are the suite's own text; a system error in the
  runtime's error format (`Error: listen EADDRINUSE`, `code: 'EPERM'`) counts on any line, since
  a test runner reports it above its summary.
  """
  @spec classify(context()) :: t()
  def classify(context) do
    context = Map.put_new(context, :exists_on_disk, fn _path -> false end)

    cond do
      delivery_by_force?(context) -> :delivery
      unambiguous_environment?(context) -> :environment
      missing_binary?(context) -> missing_binary_class(context)
      misuse?(context) -> :broken_tool
      invalid_option?(context) -> :broken_tool
      target_exists_but_fails_to_load?(context) -> :broken_tool
      machine_error?(context) -> :environment
      true -> :delivery
    end
  end

  # Jest prints these when a test leaves a server or connection open and the run never ends: the
  # timeout that follows is the delivery's doing, not the machine's.
  @open_handle_signals [
    ~r/did not exit one second after the test run has completed/i,
    ~r/--detectOpenHandles/
  ]

  defp hung_by_open_handle?(context), do: matches_any?(context.output, @open_handle_signals)

  # A flood stopped at the byte cap, or a test left hanging by an open handle: the delivery's
  # fault whatever else the output says.
  defp delivery_by_force?(context),
    do: Map.get(context, :output_cap, false) or hung_by_open_handle?(context)

  # Our own timeout, a killing signal, an error NTSTATUS, or a terminal driver that could not
  # run: none of these is a matter of opinion.
  defp unambiguous_environment?(context) do
    context.timed_out or replay_driver_could_not_run?(context) or
      (Map.get(context, :signal) || "") != "" or
      (is_integer(context.code) and context.code >= @ntstatus_floor)
  end

  # FAB-705.9: a replay driver prints its start line before anything else; a replay that
  # failed without it never reached the driver (`uv` could not build its environment: no
  # network the first time, a broken cache), which is the machine's, not the delivery's. So is
  # its exit 2, after that line: not Windows, winpty/pyte does not load, or (the real window,
  # FAB-705.10) outside the hours, refused, cancelled or aborted by the user.
  @driver_started %{terminal: "terminal-driver: started", window: "window-driver: started"}

  defp replay_driver_could_not_run?(context) do
    case Map.fetch(@driver_started, SimulatedUsers.replay_driver(Enum.join(context.argv, " "))) do
      {:ok, line} -> context.code == 2 or not String.contains?(context.output || "", line)
      :error -> false
    end
  end

  defp missing_binary?(context) do
    context.code == "ENOENT" or
      (nonzero?(context.code) and matches_any?(head(context.output), @missing_binary_signals))
  end

  # The program the shell could not find, as its message names it: `'x' is not recognized`,
  # `sh: 1: x: not found`, `bash: x: command not found`, `spawn x ENOENT`.
  @missing_program_patterns [
    ~r/'([^'\s]+)'\s+(?:is not recognized|n(?:a|ã)o (?:e|é) reconhecido)/i,
    ~r/([^\s:]+): (?:command )?not found\b/i,
    ~r/\bspawn\s+(\S+)\s+ENOENT\b/i
  ]

  # A missing binary the manifest declares is the environment (not installed in the tree);
  # any other is the criterion's.
  defp missing_binary_class(context) do
    declares? = Map.get(context, :declares_tool, fn _program -> false end)

    case missing_program(context) do
      nil -> :broken_tool
      program -> if declares?.(program), do: :environment, else: :broken_tool
    end
  end

  defp missing_program(context) do
    Enum.find_value(@missing_program_patterns, fn pattern ->
      case Regex.run(pattern, head(context.output)) do
        [_whole, program] -> program |> Path.basename() |> binary_of_name()
        _no_match -> nil
      end
    end)
  end

  defp binary_of_name(program), do: binary_of([program])

  @dependency_fields [
    "dependencies",
    "devDependencies",
    "optionalDependencies",
    "peerDependencies"
  ]

  @doc """
  Does this `package.json` (its text, or `nil` when there is none) declare `program` as a
  dependency? A package answers for its own name and, when scoped, for its scope
  (`@playwright/test` declares `playwright`).

  ## Examples

      iex> Factory.Criteria.FailureClass.manifest_declares?(~s({"devDependencies": {"vitest": "2"}}), "vitest")
      true

      iex> Factory.Criteria.FailureClass.manifest_declares?(nil, "vitest")
      false
  """
  @spec manifest_declares?(String.t() | nil, String.t()) :: boolean()
  def manifest_declares?(manifest, program) when is_binary(manifest) do
    case Jason.decode(manifest) do
      {:ok, %{} = json} ->
        @dependency_fields
        |> Enum.flat_map(&dependency_names(json[&1]))
        |> Enum.any?(&(program in package_names(&1)))

      _not_json ->
        false
    end
  end

  def manifest_declares?(_manifest, _program), do: false

  defp dependency_names(%{} = deps), do: Map.keys(deps)
  defp dependency_names(_other), do: []

  defp package_names("@" <> scoped) do
    case String.split(scoped, "/", parts: 2) do
      [scope, name] -> [scope, name, "@" <> scoped]
      [scope] -> [scope]
    end
  end

  defp package_names(name), do: [name]

  defp misuse?(%{code: code} = context) when is_integer(code) do
    binary = binary_of(context.argv)

    code in Map.get(@misuse, "*", []) or
      (code in Map.get(@misuse, binary, []) and
         matches_any?(head(context.output), @invalid_option_signals))
  end

  defp misuse?(_context), do: false

  defp invalid_option?(context) do
    nonzero?(context.code) and matches_any?(head(context.output), @invalid_option_signals)
  end

  # A tool that does not understand its request says so FIRST and briefly. The same words in the
  # middle of a long output are the suite's own text (a test named "rejects unknown option"), so
  # the tool-error phrases only read the first non-empty lines — which is the whole output when
  # it is short — and only on a non-zero exit.
  @head_lines 5

  defp head(output), do: output |> non_empty_lines() |> Enum.take(@head_lines) |> Enum.join("\n")

  # The mirror of `head/1`: resource exhaustion kills the process, so it is the LAST thing printed.
  defp tail(output), do: output |> non_empty_lines() |> Enum.take(-@head_lines) |> Enum.join("\n")

  defp non_empty_lines(output) do
    (output || "")
    |> String.split(~r/\r?\n/)
    |> Enum.reject(&(String.trim(&1) == ""))
  end

  defp nonzero?(code), do: code != 0

  # Exhaustion and the bare system-error words at the tail; a system error in the runtime's
  # format on any line.
  defp machine_error?(context) do
    matches_any?(tail(context.output), @exhaustion_signals ++ @system_error_words) or
      matches_any?(context.output, @system_error_signals)
  end

  @doc """
  Does the output say a port was held by someone else? Any stack's wording, in any case:
  `EADDRINUSE` (Node, Phoenix's `:eaddrinuse`), `address already in use` (Python, Go), .NET's
  `only one usage of each socket address`, Rust's `os error 98`/`48`/`10048`.
  `Factory.Milestone.Server` asks it about the log tail of an app that exited before answering
  (FAB-503.8).

  ## Examples

      iex> Factory.Criteria.FailureClass.port_in_use?("Error: listen EADDRINUSE: address already in use")
      true

      iex> Factory.Criteria.FailureClass.port_in_use?("OSError: [Errno 98] Address already in use")
      true

      iex> Factory.Criteria.FailureClass.port_in_use?("listen tcp :4173: bind: address already in use")
      true

      iex> Factory.Criteria.FailureClass.port_in_use?("** (Mix) Could not start Cowboy: :eaddrinuse")
      true

      iex> Factory.Criteria.FailureClass.port_in_use?("Only one usage of each socket address (protocol/network address/port) is normally permitted")
      true

      iex> Factory.Criteria.FailureClass.port_in_use?("Error: Os { code: 10048, kind: AddrInUse } (os error 10048)")
      true

      iex> Factory.Criteria.FailureClass.port_in_use?("TypeError: x is not a function")
      false
  """
  @spec port_in_use?(String.t() | nil) :: boolean()
  def port_in_use?(output), do: Regex.match?(@port_in_use, output || "")

  defp target_exists_but_fails_to_load?(context) do
    case first_target(context.output) do
      nil -> false
      target -> argument?(target, context.argv) and context.exists_on_disk.(target)
    end
  end

  defp first_target(output) do
    Enum.find_value(@target_patterns, fn pattern ->
      case Regex.run(pattern, output || "") do
        [_whole, target] -> empty_to_nil(String.trim(target))
        _no_capture -> nil
      end
    end)
  end

  defp empty_to_nil(""), do: nil
  defp empty_to_nil(text), do: text

  defp argument?(target, argv) do
    normalized = normalize_path(target)

    argv
    |> Enum.drop(1)
    |> Enum.reject(&String.starts_with?(&1, "-"))
    |> Enum.map(&normalize_path/1)
    |> Enum.any?(fn arg ->
      arg != "" and (normalized == arg or String.ends_with?(normalized, "/" <> arg))
    end)
  end

  defp normalize_path(raw) do
    raw |> String.replace("\\", "/") |> String.replace(~r{/+$}, "")
  end

  defp binary_of([program | _]) do
    program |> String.downcase() |> String.replace(~r/\.(exe|cmd|bat)$/, "")
  end

  defp binary_of([]), do: ""

  defp matches_any?(output, patterns) do
    text = output || ""
    Enum.any?(patterns, &Regex.match?(&1, text))
  end

  @doc """
  Does this class spend one of the task's three cycles? Only `:delivery`.

  ## Examples

      iex> Factory.Criteria.FailureClass.counts_cycle?(:delivery)
      true

      iex> Factory.Criteria.FailureClass.counts_cycle?(:broken_tool)
      false
  """
  @spec counts_cycle?(t()) :: boolean()
  def counts_cycle?(:delivery), do: true
  def counts_cycle?(_class), do: false

  @doc """
  Is it worth rerunning the command once? Only for `:environment`: a rerun costs seconds of CPU
  and no tokens, while a false failure costs a whole dispatch plus a cycle. A real regression
  fails both times.
  """
  @spec rerun?(t()) :: boolean()
  def rerun?(:environment), do: true
  def rerun?(_class), do: false

  @doc "Who has to act, as an atom."
  @spec fixer(t()) :: :orchestrator_fixes_criterion | :machine | :builder
  def fixer(:broken_tool), do: :orchestrator_fixes_criterion
  def fixer(:environment), do: :machine
  def fixer(:delivery), do: :builder

  @doc "One line explaining the class, for the report."
  @spec explain(t()) :: String.t()
  def explain(:broken_tool) do
    "the criterion's command did not run — **the criterion itself needs fixing**"
  end

  def explain(:environment) do
    "the machine got in the way (killed process, native crash, timeout or exhausted resource)"
  end

  def explain(:delivery), do: "the command ran and the result is wrong"
end
