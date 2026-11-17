defmodule Factory.InterfaceGate do
  @moduledoc """
  The mechanical interface gate (FAB-404.10): a pattern detector over the screen files
  (`Factory.InterfaceGate.Detector`, `impeccable detect`) plus checks of the RENDERED page
  (`Factory.InterfaceGate.Page`, `priv/interface_gate/check.mjs`). No model, no key: it fits in
  a test, so it is code and not an instruction to the verifier.

  `check/2` answers `{:ok, %{findings: [...], unavailable: [...], ran: [...]}}`. Each finding is
  `%{rule, severity, file, line, detail, blocking}`; `unavailable` lists why a half could not
  answer (never a failure); `ran` names the halves that did (`:detector`, `:page`).

  ## What blocks

  `config :factory, :interface_gate, blocking: [...]`, rule ids; default `default_blocking/0`,
  chosen from the detector's catalog (`priv/interface_gate/rules.md`): the three rules of the
  rendered page and the detector's rules of severity `error`. A rule of the rendered page blocks
  only in its `error` severity (`empty-area` is a warning from 35% to 50% empty). A finding that
  does not block is listed, as a warning.

  ## The written exception

  `_management/interface-gate.json` of the project, `{"ignore": [{"rule": "...", "reason":
  "..."}]}`, takes every finding of that rule out. An entry without a reason does not count:
  that is how an approved direction (a hard shadow in a neo-brutalist one) does not fight the
  gate, and how it stays written why.

  ## In the verifier (`verify/1`)

  A task whose areas match a screen glob (`screen_paths/1`) gets ONLY the detector over those
  files present in the tree: no app is put up and no page is opened (FAB-404.11), because a
  finding of the whole page has no owner at the task level (the cart task cannot fix an overlap
  on the home page within its areas). The rendered page is checked where it has one: the
  conception's models and the phase milestone (`Factory.Milestone.Review`), through `check/2`.
  The one task that owns those findings is the corrective the milestone's interface gate gives
  birth to (`Factory.Conception.Phases.interface_corrective/1`, FAB-705.6): its mechanical pass
  puts the app up and runs the milestone's own `page_gate/4`, read here by `page_verdict/2`.
  A blocking finding is ONE failed implicit criterion with `file:line` and the rule; what was
  unavailable goes to the cycle's note. `enabled: false` turns it off (the test environment's
  default: the real detector downloads a package).
  """

  alias Factory.InterfaceGate.Detector
  alias Factory.InterfaceGate.Page

  @page_rules ~w(overflow-x overlap empty-area)
  @default_blocking @page_rules ++ ~w(script-error content-hidden-at-rest)

  # The `interface` rule of `Factory.Catalog.Selection` plus the other screen sources (the same
  # list as R-V5's `DESIGN.md` injection).
  @screen_globs ~w(**/*.tsx **/*.css **/*.html **/*.jsx **/*.vue **/*.svelte)
  @exception_file "_management/interface-gate.json"
  @listed_findings 30

  @typedoc "A finding of the gate."
  @type finding :: %{
          rule: String.t(),
          severity: String.t(),
          file: String.t(),
          line: non_neg_integer(),
          detail: String.t(),
          blocking: boolean()
        }

  @typedoc "What `check/2` answers."
  @type report :: %{
          findings: [finding()],
          unavailable: [String.t()],
          ran: [:detector | :page]
        }

  @doc "The rule ids that block when nothing is configured."
  @spec default_blocking() :: [String.t()]
  def default_blocking, do: @default_blocking

  @doc "`config :factory, :interface_gate` (a keyword list)."
  @spec config() :: keyword()
  def config, do: Application.get_env(:factory, :interface_gate, [])

  @doc "Whether the verifier runs the gate."
  @spec enabled?() :: boolean()
  def enabled?, do: Keyword.get(config(), :enabled, true) != false

  @doc "The rule ids that block: the configured list, or `default_blocking/0`."
  @spec blocking_rules() :: [String.t()]
  def blocking_rules, do: Keyword.get(config(), :blocking, @default_blocking)

  @doc """
  Whether a finding blocks under `rules`. A rule of the rendered page blocks only as an `error`.
  """
  @spec blocking?(map(), [String.t()]) :: boolean()
  def blocking?(%{rule: rule, severity: severity}, rules) when rule in @page_rules,
    do: rule in rules and severity == "error"

  def blocking?(%{rule: rule}, rules), do: rule in rules

  @doc "The paths among `paths` that are screen sources."
  @spec screen_paths([String.t()]) :: [String.t()]
  def screen_paths(paths) do
    regexes = Enum.map(@screen_globs, &compile/1)
    Enum.filter(paths, fn path -> Enum.any?(regexes, &Regex.match?(&1, path)) end)
  end

  # `**/` is zero or more directories, so `**/*.html` also takes `index.html` at the root.
  defp compile(glob) do
    body =
      glob
      |> Regex.escape()
      |> String.replace("\\*\\*/", "(?:.*/)?")
      |> String.replace("\\*", "[^/]*")

    Regex.compile!("\\A#{body}\\z")
  end

  @doc """
  Checks `target` (a file, a folder or a local URL; or a list of them). Options:

    * `:root` - where the commands run, what relative targets are relative to, and where
      `_management/interface-gate.json` is read (default: the first target's folder, with the
      targets taken from the current directory);
    * `:pages` - what the rendered-page check opens (default: the targets that are URLs or
      `.html` files, and the `.html` files directly inside a target folder); `[]` skips it;
    * `:detector` - `{program, args}` in place of `npx --yes impeccable@4.9.2`, or `false` to
      skip it;
    * `:blocking` - in place of `blocking_rules/0`;
    * `:widths` - the viewport widths the rendered page is measured at (height 900), in place
      of `Factory.InterfaceGate.Page.viewports/0` (the milestone passes the roadmap's widths);
    * `:page` - `(pages, root, opts) -> {:ok, findings, unavailable} | {:unavailable, reason}`
      in place of `Factory.InterfaceGate.Page.run/3` (tests);
    * `:browser`, `:node`, `:timeout` - to the halves.
  """
  @spec check(String.t() | [String.t()], keyword()) :: {:ok, report()}
  def check(target, opts \\ []) do
    {targets, root} =
      case Keyword.fetch(opts, :root) do
        {:ok, root} -> {List.wrap(target), root}
        :error -> target |> List.wrap() |> Enum.map(&absolute/1) |> then(&{&1, default_root(&1)})
      end

    pages = Keyword.get_lazy(opts, :pages, fn -> page_targets(targets, root) end)
    rules = Keyword.get_lazy(opts, :blocking, &blocking_rules/0)
    {ignored, unreadable} = exceptions(root)

    halves = [
      {:detector, detector_half(targets, root, opts)},
      {:page, page_half(pages, root, opts)}
    ]

    findings =
      for {_half, {:ok, found, _}} <- halves,
          finding <- found,
          finding.rule not in ignored,
          do: Map.put(finding, :blocking, blocking?(finding, rules))

    unavailable =
      Enum.flat_map(halves, fn
        {_half, {:ok, _found, reasons}} -> reasons
        {_half, {:unavailable, reason}} -> [reason]
        {_half, :skipped} -> []
      end)

    ran = for {half, {:ok, _, _}} <- halves, do: half

    {:ok, %{findings: findings, unavailable: unavailable ++ unreadable, ran: ran}}
  end

  defp detector_half(targets, root, opts) do
    case Keyword.get_lazy(opts, :detector, fn -> Keyword.get(config(), :detector) end) do
      false ->
        :skipped

      _detector when targets == [] ->
        :skipped

      detector ->
        case Detector.run(targets, root, Keyword.put(opts, :detector, detector)) do
          {:ok, found} -> {:ok, found, []}
          unavailable -> unavailable
        end
    end
  end

  defp page_half([], _root, _opts), do: :skipped
  defp page_half(pages, root, opts), do: Keyword.get(opts, :page, &Page.run/3).(pages, root, opts)

  defp default_root([target | _]) do
    path = Path.expand(target)

    cond do
      url?(target) -> File.cwd!()
      File.dir?(path) -> path
      true -> Path.dirname(path)
    end
  end

  defp default_root([]), do: File.cwd!()

  defp page_targets(targets, root) do
    Enum.flat_map(targets, fn target ->
      path = Path.expand(target, root)

      cond do
        url?(target) -> [target]
        File.dir?(path) -> html_inside(path)
        html?(target) -> [target]
        true -> []
      end
    end)
  end

  # `File.ls`, not `Path.wildcard`: a Windows path with backslashes is read as escapes there.
  defp html_inside(dir) do
    case File.ls(dir) do
      {:ok, names} -> for name <- Enum.sort(names), html?(name), do: Path.join(dir, name)
      {:error, _} -> []
    end
  end

  defp absolute(target), do: if(url?(target), do: target, else: Path.expand(target))

  defp url?(target), do: String.match?(target, ~r{\Ahttps?://}i)
  defp html?(target), do: String.downcase(Path.extname(target)) in [".html", ".htm"]

  # `{rules ignored with a reason, [why the file is unreadable]}`.
  defp exceptions(root) do
    path = Path.join(root, @exception_file)

    with {:ok, text} <- File.read(path),
         {:ok, %{"ignore" => ignore}} when is_list(ignore) <- Jason.decode(text) do
      {for(%{"rule" => rule, "reason" => reason} <- ignore, reasoned?(rule, reason), do: rule),
       []}
    else
      {:error, :enoent} -> {[], []}
      {:ok, %{}} -> {[], []}
      _ -> {[], ["#{@exception_file} is unreadable (no exception applied)"]}
    end
  end

  defp reasoned?(rule, reason),
    do: is_binary(rule) and is_binary(reason) and String.trim(reason) != ""

  @doc """
  The gate of a task in the verifier's mechanical pass (see the moduledoc). `:skip` when the gate
  is off or the task has no screen area; otherwise `{results, note}`: at most ONE implicit
  criterion result from the detector alone (`:failed` with a blocking finding, `:passed` listing
  the warnings; none when the detector did not answer) and the cycle's note with what was
  unavailable (`nil` when nothing was). It never puts the app up nor opens a page.
  """
  @spec verify(map()) :: :skip | {[map()], String.t() | nil}
  def verify(task) do
    screens = task.areas |> Enum.map(& &1.path) |> screen_paths()

    if enabled?() and screens != [] do
      root = task.project.path
      present = Enum.filter(screens, &File.exists?(Path.join(root, &1)))
      report = report!(present, root: root, pages: [])
      {result(report), note(report.unavailable)}
    else
      :skip
    end
  end

  defp report!(present, opts) do
    opts = if present == [], do: Keyword.put(opts, :detector, false), else: opts
    {:ok, report} = check(present, opts)
    report
  end

  defp result(%{ran: []}), do: []

  defp result(%{findings: findings}) do
    {blocking, warnings} = Enum.split_with(findings, & &1.blocking)

    [
      %{
        text: "the screens pass the interface gate (no blocking finding)",
        command: "interface gate",
        state: if(blocking == [], do: :passed, else: :failed),
        refusal: nil,
        class: if(blocking == [], do: nil, else: :delivery),
        rerun: false,
        implicit: true,
        output: listing(blocking, warnings),
        exit_status: if(blocking == [], do: 0, else: 1),
        mirror: false
      }
    ]
  end

  @doc """
  The rendered page of the interface corrective in its verifier (FAB-705.6): `gate` is what
  `Factory.Milestone.Review.page_gate/4` said with the app up, `answered?` whether the page half
  answered at least once. `{results, note}` like `verify/1`: ONE implicit criterion, `:failed`
  (`:delivery`) listing the rule, the page and the width of every blocking finding, or `:passed`
  listing the warnings; none when the page never answered. What was unavailable is the note.
  """
  @spec page_verdict(map() | nil, boolean()) :: {[map()], String.t() | nil}
  def page_verdict(nil, _answered?), do: {[], nil}
  def page_verdict(%{notes: notes}, false), do: {[], unavailable(notes, "no page was checked")}

  def page_verdict(%{blocking: blocking, warnings: warnings, notes: notes}, true) do
    lines = Enum.map(blocking, &"BLOCKS #{&1.what}") ++ Enum.map(warnings, &"warning #{&1.what}")

    result =
      page_result(blocking == [], if(lines == [], do: "no finding", else: Enum.join(lines, "\n")))

    {[result], note(notes)}
  end

  @doc """
  The interface corrective's rendered-page criterion when the app did not start (it exits or
  does not answer in time): failed, as a criterion that needs the app.
  """
  @spec page_unstarted(String.t()) :: map()
  def page_unstarted(output), do: page_result(false, "needs the app up — " <> output)

  @doc "The cycle's note of a rendered page that could not be checked (never a failure)."
  @spec page_note(String.t()) :: String.t()
  def page_note(reason), do: note(["rendered page: " <> reason])

  defp unavailable([], fallback), do: page_note(fallback)
  defp unavailable(notes, _fallback), do: note(notes)

  defp page_result(passed?, output) do
    %{
      text: "the rendered pages pass the interface gate of the milestone (no blocking finding)",
      command: "interface gate: rendered page",
      state: if(passed?, do: :passed, else: :failed),
      refusal: nil,
      class: if(passed?, do: nil, else: :delivery),
      rerun: false,
      implicit: true,
      output: output,
      exit_status: if(passed?, do: 0, else: 1),
      mirror: false
    }
  end

  defp listing([], []), do: "no finding"

  defp listing(blocking, warnings) do
    lines =
      Enum.map(blocking, &line("BLOCKS", &1)) ++ Enum.map(warnings, &line("warning", &1))

    {shown, rest} = Enum.split(lines, @listed_findings)
    more = if rest == [], do: [], else: ["... and #{length(rest)} more"]
    Enum.join(shown ++ more, "\n")
  end

  defp line(mark, finding),
    do: "#{mark} #{finding.rule} — #{finding.file}:#{finding.line} — #{finding.detail}"

  defp note([]), do: nil

  defp note(unavailable),
    do: "Interface gate: unavailable (does not fail the task) — " <> Enum.join(unavailable, "; ")
end
