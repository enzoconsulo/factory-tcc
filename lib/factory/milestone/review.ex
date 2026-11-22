defmodule Factory.Milestone.Review do
  @moduledoc """
  The visual and architecture reviewer of an interface phase's milestone (FAB-705.3).

  It runs only AFTER the whole mechanical pass approved (roadmap command, quality gates,
  delivery package: the verifier before the reviewer), on the screens `Factory.Conception.Phases`
  captured with the app up, one per page and width of the roadmap's `quality`. ONE paid call
  (`Factory.Provider.chat_paid/2`), modelled on `Factory.Security.Audit`:

  - model and switch from `config :factory, :milestone_review` (`%{model: "opus-5", enabled:
    true}`); `enabled: false` approves without calling;
  - role `"reviewer"`, prefix = `priv/doctrine/milestone-review.md` (the visual and the
    architecture rubric) with a cache breakpoint; no factory tools, so the CLI keeps its native
    `Read`, which opens a PNG;
  - the message carries the paths of the screens, the chosen tile (`APPROVAL.md` and its HTML
    and PNG from `Factory.Conception.tiles/1`), `MAP.md`, `DECISIONS.md` and the phase entry;
  - the spend is a `Factory.Projects.PlanningRun` (`reason: "milestone review, phase <id>"`),
    which the autopilot's ceiling already sums.

  The answer is ONE json `{"verdict": "approved" | "rejected", "findings": [...]}`. Every finding
  is a `[julgado]` line of `review.md` in `_management/conception/milestones/<phase>/`, with its
  anchor (a rubric line or an element of the tile); a finding with no anchor, or of a kind other
  than `visual`/`architecture`, is DISCARDED and listed as such. The file is committed with
  `Factory.Conception.commit_artifacts/2`.

  | answer | result |
  |---|---|
  | `approved`, or `rejected` with no anchored finding | `:approved` |
  | `rejected` with anchored findings | `{:rejected, findings}` |
  | unreadable answer, unknown verdict or provider error | `{:inconclusive, reason}` |

  ## Against the `DESIGN.md` (FAB-705.5)

  When the project has `_management/DESIGN.md` (the approved visual contract), the message
  carries it and asks for one more item of the answer, `"design_conformity"`: a verdict of the
  screens against it (colour, typography, radius, components) with notes, written to `review.md`
  under `## Design conformity`. A deviation that must be fixed is a `visual` finding anchored to
  the `DESIGN.md` line. Without the file the message is the one it always was.

  ## The rendered page (FAB-705.5)

  While the app is still up, `page_gate/4` runs `Factory.InterfaceGate.check/2` on every page and
  width of the roadmap's `quality` (rendered-page half only; `overflow-x` is left out, it is
  already the project's `gate:overflow`). That verdict is the CODE's: `run/4` given a
  `:page_gate` with a blocking finding writes `review.md` and answers `{:rejected, findings}` (kind
  `interface`, with the rule, the page and the width) WITHOUT calling the model; a rule ignored
  with a reason in `_management/interface-gate.json` never blocks; what was unavailable is a
  note of `review.md`.
  """

  alias Factory.Conception
  alias Factory.Cost.Usage, as: CostUsage
  alias Factory.InterfaceGate
  alias Factory.JsonAnswer
  alias Factory.Management.Paths
  alias Factory.Projects.PlanningRun
  alias Factory.Projects.Project
  alias Factory.Provider
  alias Factory.Provider.Block
  alias Factory.Provider.Request
  alias Factory.Repo

  @defaults %{model: "opus-5", enabled: true}
  @role "reviewer"
  @max_turns 25
  @kinds ~w(visual architecture)
  # Already a gate of the project (`Factory.Milestone.Gates`, `gate:overflow`): not repeated.
  @page_gate_skipped ~w(overflow-x)

  @typedoc """
  A screen for the review: a page captured at a width, or (`width: nil`, FAB-705.7) a screen
  name the project's `gate:screens` wrote, where there is no URL.
  """
  @type screen :: %{page: String.t(), width: pos_integer() | nil, path: Path.t()}

  @typedoc "What the rendered page said, from `page_gate/4` (`nil`: the gate is off)."
  @type page_gate :: %{blocking: [map()], warnings: [map()], notes: [String.t()]} | nil

  @typedoc "An anchored finding."
  @type finding :: %{
          kind: String.t(),
          page: String.t() | nil,
          width: integer() | nil,
          what: String.t(),
          anchor: String.t(),
          fix: String.t()
        }

  @doc "The review's config: `config :factory, :milestone_review` over the defaults."
  @spec config() :: %{model: String.t(), enabled: boolean()}
  def config, do: Map.merge(@defaults, Application.get_env(:factory, :milestone_review, %{}))

  @doc "Whether the milestone reviews at all (`enabled`)."
  @spec enabled?() :: boolean()
  def enabled?, do: config().enabled != false

  @doc "The folder of a phase's milestone evidence: `_management/conception/milestones/<id>`."
  @spec directory(Project.t(), String.t()) :: Path.t()
  def directory(%Project{} = project, phase_id),
    do: Path.join([Conception.directory(project), "milestones", phase_id])

  @doc """
  Reviews the `screens` of the roadmap `entry` (see the moduledoc). Option `:needle` goes to the
  provider (tests); `:surface` (the roadmap's) adds, on `:terminal`, what the colours of a
  rendered terminal text mean.
  """
  @spec run(Project.t(), map(), [screen()], keyword()) ::
          :approved | {:rejected, [finding()]} | {:inconclusive, term()}
  def run(%Project{} = project, entry, screens, opts \\ []) do
    gate = Keyword.get(opts, :page_gate)

    cond do
      not enabled?() -> :approved
      gate_blocks?(gate) -> gate_rejected(project, entry, screens, gate)
      true -> review(project, entry, screens, opts)
    end
  end

  @doc """
  The interface gate on the running app (see the moduledoc): one `Factory.InterfaceGate.check/2`
  per page and width of `quality`, at `url`. `nil` when the gate is off. Option `:page` replaces
  the rendered-page half of the gate (tests).
  """
  @spec page_gate(Project.t(), String.t(), map(), keyword()) :: page_gate()
  def page_gate(%Project{} = project, url, quality, opts \\ []) do
    if InterfaceGate.enabled?() do
      checks =
        for page <- List.wrap(quality["pages"] || "/"),
            width <- quality["widths"] || [],
            do: check_page(project, url <> page_path(page), page, width, opts)

      findings = Enum.flat_map(checks, &elem(&1, 0))
      {blocking, warnings} = Enum.split_with(findings, & &1.blocking)
      notes = checks |> Enum.flat_map(&elem(&1, 1)) |> Enum.uniq()
      %{blocking: blocking, warnings: warnings, notes: notes}
    end
  end

  defp check_page(project, target, page, width, opts) do
    gate_opts =
      [root: project.path, pages: [target], detector: false, widths: [width]] ++
        Keyword.take(opts, [:page])

    {:ok, report} = InterfaceGate.check(target, gate_opts)

    findings =
      for f <- report.findings,
          f.rule not in @page_gate_skipped,
          do: gate_finding(f, page, width)

    {findings, report.unavailable}
  end

  defp gate_finding(f, page, width) do
    %{
      kind: "interface",
      page: page,
      width: width,
      rule: f.rule,
      blocking: f.blocking,
      what: "`#{f.rule}` at `#{page}` #{width} px: #{f.detail}",
      anchor: "interface gate rule `#{f.rule}` (priv/interface_gate/rules.md)",
      fix:
        "make `#{page}` at #{width} px pass `#{f.rule}`, or ignore the rule with a reason " <>
          "in _management/interface-gate.json"
    }
  end

  defp page_path("/" <> _ = page), do: page
  defp page_path(page), do: "/" <> page

  defp gate_blocks?(%{blocking: [_ | _]}), do: true
  defp gate_blocks?(_gate), do: false

  # The code decided: no paid call.
  defp gate_rejected(project, entry, screens, gate) do
    write(project, entry, gate_text(entry, screens, gate))
    {:rejected, gate.blocking}
  end

  defp review(project, entry, screens, opts) do
    request = %Request{
      model: config().model,
      role: @role,
      prefix: [%Block{text: doctrine(), cache_breakpoint: true}],
      messages: [%{role: :user, content: message(project, entry, screens, opts[:surface])}],
      tools: [],
      max_turns: @max_turns
    }

    with {:ok, response} <- chat(project, entry, request, opts) do
      raw = answer_text(response)

      case JsonAnswer.decode(raw, "verdict") do
        {:ok, %{"verdict" => verdict} = answer} when verdict in ["approved", "rejected"] ->
          extra =
            conformity_text(project, answer["design_conformity"]) <>
              gate_section(opts[:page_gate])

          judge(project, entry, screens, request.model, verdict, answer["findings"], extra)

        _unreadable ->
          write(project, entry, unreadable_text(entry, request.model, raw))
          {:inconclusive, :unreadable_answer}
      end
    end
  end

  defp judge(project, entry, screens, model, verdict, raw_findings, extra) do
    {kept, discarded} =
      raw_findings
      |> List.wrap()
      |> Enum.filter(&is_map/1)
      |> Enum.map(&normalize/1)
      |> Enum.split_with(&anchored?/1)

    write(project, entry, review_text(entry, model, verdict, screens, kept, discarded) <> extra)

    if verdict == "rejected" and kept != [], do: {:rejected, kept}, else: :approved
  end

  defp normalize(raw) do
    %{
      kind: text(raw["kind"]),
      page: raw["page"],
      width: raw["width"],
      what: text(raw["what"]),
      anchor: text(raw["anchor"]),
      fix: text(raw["fix"])
    }
  end

  defp anchored?(finding),
    do: finding.anchor != "" and finding.what != "" and finding.kind in @kinds

  defp text(nil), do: ""
  defp text(value) when is_binary(value), do: String.trim(value)
  defp text(value), do: value |> to_string() |> String.trim()

  # --- the call -----------------------------------------------------------------------------

  defp chat(project, entry, request, opts) do
    provider_opts = opts |> Keyword.take([:needle]) |> Keyword.put(:root, project.path)

    case Provider.chat_paid(request, provider_opts) do
      {:ok, response} ->
        record_spend(project, entry, request.model, response.usage)
        {:ok, response}

      # A session cut by the quota wall was paid for all the same.
      {:error, {:with_usage, reason, usage}} ->
        record_spend(project, entry, request.model, usage)
        {:inconclusive, {:provider, reason}}

      {:error, reason} ->
        {:inconclusive, {:provider, reason}}
    end
  end

  defp record_spend(project, entry, model, usage) do
    {:ok, record} = CostUsage.to_record(model, usage, dispatch_id: 0, turn: 1)

    _ =
      %PlanningRun{}
      |> PlanningRun.changeset(%{
        project_id: project.id,
        reason: "milestone review, phase #{entry["id"]}",
        model: model,
        responses: 1,
        cost_usd: record.cost_usd
      })
      |> Repo.insert()

    :ok
  end

  defp answer_text(%{blocks: blocks}) do
    blocks
    |> Enum.filter(&(&1[:type] == :text))
    |> Enum.map_join("\n", &(&1[:text] || ""))
  end

  defp doctrine,
    do: File.read!(Application.app_dir(:factory, "priv/doctrine/milestone-review.md"))

  # --- the message --------------------------------------------------------------------------

  defp message(project, entry, screens, surface) do
    [
      "Review the milestone of phase #{entry["id"]} of the roadmap. Its mechanical checks " <>
        "already passed; judge the screens and the architecture against the rubrics.",
      "<roadmap-phase>\n#{Jason.encode!(entry, pretty: true)}\n</roadmap-phase>",
      "<screens>\n#{Enum.map_join(screens, "\n", &screen_line/1)}\n</screens>",
      terminal_note(surface),
      section("chosen-tile", tile_text(project)),
      section("approval", read_conception(project, "APPROVAL.md")),
      section("map", read_management(project, Paths.map())),
      section("decisions", read_management(project, Paths.decisions())),
      design_section(project),
      "Open every screen and the tile's PNG with your read tool, then answer with ONE json " <>
        ~s<block: {"verdict": "approved" | "rejected", "findings": [...]> <>
        conformity_key(project) <> "}."
    ]
    |> Enum.reject(&is_nil/1)
    |> Enum.join("\n\n")
  end

  # The approved visual contract, when the project has one, and the item of the answer it asks.
  defp design_section(project) do
    with text when is_binary(text) <- design(project) do
      section("design", text) <>
        "\n\nThe project has an approved `DESIGN.md` (above). Besides the findings, give a " <>
        "conformity verdict of the screens against it (colour, typography, radius, " <>
        "components) in the key \"design_conformity\". A deviation that must be fixed is ALSO " <>
        "a `visual` finding anchored to the `DESIGN.md` line it breaks."
    end
  end

  defp conformity_key(project) do
    if design(project),
      do: ~s<, "design_conformity": {"verdict": "conforms" | "deviates", "notes": [...]}>,
      else: ""
  end

  defp design(project), do: read_management(project, Paths.design())

  defp terminal_note(:terminal),
    do:
      "These screens are the program's terminal output, rendered with the xterm default " <>
        "palette: judge the ROLE each colour plays against the `DESIGN.md` (which colour marks " <>
        "what), not its exact tone, which the user's terminal decides."

  defp terminal_note(_surface), do: nil

  @doc "The line of a screen in the review's message and report."
  @spec screen_line(screen()) :: String.t()
  def screen_line(%{width: nil} = screen), do: "- screen `#{screen.page}`: #{screen.path}"
  def screen_line(screen), do: "- page `#{screen.page}` at #{screen.width} px: #{screen.path}"

  # The tile named in `APPROVAL.md` (the project's `conception_tile` when the file names none).
  defp tile_text(project) do
    number = approved_tile(project)

    case Enum.find(Conception.tiles(project), &(&1.number == number)) do
      nil ->
        nil

      tile ->
        png = tile.png || "no preview rendered"
        "tile #{tile.number}\n- html: #{tile.html}\n- png: #{png}"
    end
  end

  defp approved_tile(project) do
    with text when is_binary(text) <- read_conception(project, "APPROVAL.md"),
         [_, number] <- Regex.run(~r/tile (\d+)/, text) do
      String.to_integer(number)
    else
      _none -> project.conception_tile || 1
    end
  end

  defp section(_tag, nil), do: nil
  defp section(tag, text), do: "<#{tag}>\n#{String.trim(text)}\n</#{tag}>"

  defp read_conception(project, name),
    do: read(Path.join(Conception.directory(project), name))

  defp read_management(project, relative), do: read(Path.join(project.path, relative))

  defp read(path) do
    case File.read(path) do
      {:ok, text} -> if String.trim(text) == "", do: nil, else: text
      {:error, _reason} -> nil
    end
  end

  # --- review.md ----------------------------------------------------------------------------

  defp write(project, entry, text) do
    dir = directory(project, entry["id"])
    File.mkdir_p!(dir)
    File.write!(Path.join(dir, "review.md"), text)
    _ = Conception.commit_artifacts(project, "milestone review, phase #{entry["id"]}")
    :ok
  end

  defp review_text(entry, model, verdict, screens, kept, discarded) do
    """
    # Milestone review - phase #{entry["id"]}

    - Reviewed at: #{now()}
    - Model: #{model}
    - Verdict: #{verdict}#{outcome_note(verdict, kept)}

    ## Screens

    #{Enum.map_join(screens, "\n", &screen_line/1)}

    ## Findings

    #{lines(kept, &kept_line/1)}

    ## Discarded

    #{lines(discarded, &discarded_line/1)}
    """
  end

  defp outcome_note("rejected", []), do: " (no anchored finding: the phase passes)"
  defp outcome_note(_verdict, _kept), do: ""

  defp lines([], _fun), do: "none"
  defp lines(findings, fun), do: Enum.map_join(findings, "\n", fun)

  defp kept_line(f),
    do: "- [julgado] #{f.kind}, #{where(f)}: #{f.what} Fix: #{f.fix} Anchor: #{f.anchor}"

  defp discarded_line(f) do
    why = if f.anchor == "", do: "no anchor", else: "kind `#{f.kind}` is not visual/architecture"
    "- (#{why}) #{f.kind}, #{where(f)}: #{f.what}"
  end

  defp where(%{page: nil, width: nil}), do: "no screen"
  defp where(%{page: page, width: nil}), do: "`#{page}`"
  defp where(%{page: page, width: width}), do: "`#{page}` at #{width} px"

  defp conformity_text(project, conformity) do
    if design(project) do
      {verdict, notes} =
        case conformity do
          %{"verdict" => verdict} = given -> {text(verdict), List.wrap(given["notes"])}
          _missing -> {"not given", []}
        end

      """

      ## Design conformity

      - Against: #{Paths.design()}
      - Verdict: #{verdict}
      #{Enum.map_join(notes, "\n", &"- #{text(&1)}")}
      """
    else
      ""
    end
  end

  defp gate_section(nil), do: ""

  defp gate_section(gate) do
    warnings = Enum.map(gate.warnings, &"- (warning) #{&1.what}")
    notes = Enum.map(gate.notes, &"- (note) #{&1}")

    """

    ## Interface gate

    #{gate_lines(warnings ++ notes, length(gate.blocking))}
    """
  end

  # The blocking ones are listed under Findings: here only counted, never "no finding".
  defp gate_lines([], 0), do: "no finding"
  defp gate_lines([], blocking), do: "#{blocking} blocking finding(s), listed under Findings"
  defp gate_lines(lines, _blocking), do: Enum.join(lines, "\n")

  defp gate_text(entry, screens, gate) do
    """
    # Milestone review - phase #{entry["id"]}

    - Reviewed at: #{now()}
    - Model: none (the interface gate decided)
    - Verdict: rejected by the interface gate

    ## Screens

    #{Enum.map_join(screens, "\n", &screen_line/1)}

    ## Findings

    #{Enum.map_join(gate.blocking, "\n", &"- [executado] interface gate, #{&1.what}")}
    """ <> gate_section(gate)
  end

  defp unreadable_text(entry, model, raw) do
    """
    # Milestone review - phase #{entry["id"]}

    - Reviewed at: #{now()}
    - Model: #{model}
    - Verdict: unreadable answer (the milestone stays inconclusive)

    ## Raw answer

    #{raw}
    """
  end

  defp now, do: DateTime.utc_now() |> DateTime.truncate(:second) |> DateTime.to_iso8601()
end
