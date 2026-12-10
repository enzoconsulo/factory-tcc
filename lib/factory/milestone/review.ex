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
    and PNG from `Factory.Conception.tiles/1`), the sketches of the phase's screens
    (`Factory.Conception.Screens.reference/2`), `MAP.md`, `DECISIONS.md` and the phase entry;
  - the spend is a `Factory.Projects.PlanningRun` (`reason: "milestone review, phase <id>"`),
    which the autopilot's ceiling already sums.

  The answer is ONE json `{"verdict": "approved" | "rejected", "findings": [...]}`. Every finding
  is a `[julgado]` line of `review.md` in `_management/conception/milestones/<phase>/`, with its
  anchor (a rubric line or an element of the tile); a finding with no anchor, or of a kind other
  than `visual`/`architecture`, is DISCARDED and listed as such. The file is committed with
  `Factory.Conception.commit_artifacts/2`.

  | answer | result |
  |---|---|
  | no anchored finding that blocks | `:approved` |
  | an anchored finding that blocks | `{:rejected, blocking_findings}` |
  | unreadable answer, unknown verdict or provider error | `{:inconclusive, reason}` |
  | screens reviewed and no valid `scores` (FAB-705.13) | `{:inconclusive, :no_scores}` |

  With screens, the answer also carries `"scores"` (1-5 per visual rubric line, 1 to 7 and 10; line 11,
  craft, is not the model's, see below): a line under 3 blocks (its anchored findings, or a synthetic one), and so does the lowest line
  when all are 3 or more but the mean is under 3.5, whatever `blocks` and the previous review say.

  ## Line 11, craft (FAB-705.16)

  Line 11 is the score of `Factory.Milestone.Craft.judge/2`, which sees only the screens and real
  products' references (never the `DESIGN.md`, a sketch or the tile): the WEAKEST screen's score,
  and its `better_in_references` are findings anchored `rubric 11: craft`. A judge that is off or
  failed leaves line 11 out of the account (a note in `review.md`), never a false rejection.

  ## The second judge (FAB-705.14)

  With screens and `second_model` set, a phase the first judge APPROVED is asked again, the same
  request in the other model and without the first answer (a rejection already blocks, so it
  costs nothing there). The scores become the minimum per line and the anchored findings of both
  answers are judged together; `review.md` shows both columns and `Second judge: <model>`. An
  unreadable answer or provider error of the second is `{:inconclusive, {:second_judge, reason}}`;
  its spend is a `PlanningRun` of `reason: "milestone review (second judge), phase <id>"`.

  ## The verdict is the code's (FAB-404.10)

  Each finding says `"blocks": true | false`. The phase is rejected if and only if an anchored
  finding blocks; the model's `verdict` goes to `review.md` as `Model verdict:` and does not
  decide. A kept finding that does not block is listed under `## Notes`. An answer in which NO
  finding carries `blocks` is decided by its `verdict`, as before (a missing field never
  approves everything). A second review of the phase reads the first (`<previous-review>`, the
  `[julgado]` lines of the old `review.md`), and a finding that blocks on the page and anchor of
  one that did not is demoted to a note ("the previous review did not block it").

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
  alias Factory.Conception.Screens
  alias Factory.Cost.Usage, as: CostUsage
  alias Factory.InterfaceGate
  alias Factory.InterfaceGate.Contract
  alias Factory.JsonAnswer
  alias Factory.Management.Paths
  alias Factory.Milestone.Craft
  alias Factory.Projects.PlanningRun
  alias Factory.Projects.Project
  alias Factory.Provider
  alias Factory.Provider.Block
  alias Factory.Provider.Request
  alias Factory.Repo

  @defaults %{model: "opus-5", enabled: true, second_model: nil}
  @role "reviewer"
  @max_turns 25
  @kinds ~w(visual architecture)
  # The scored rubric lines (the architecture's 8 and 9 are not scored) and their floors (FAB-705.13).
  @items %{
    1 => "hierarchy",
    2 => "spacing rhythm",
    3 => "palette fidelity",
    4 => "typography of the tile",
    5 => "components of the tile",
    6 => "states",
    7 => "coherence between widths",
    10 => "finish",
    11 => "craft"
  }
  @craft 11
  @min_item 3
  @min_mean 3.5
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
          fix: String.t(),
          blocks: boolean() | nil
        }

  @doc "The review's config: `config :factory, :milestone_review` over the defaults."
  @spec config() :: %{model: String.t(), enabled: boolean(), second_model: String.t() | nil}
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
        Keyword.take(opts, [:page]) ++ [fonts: Contract.fonts(project.path)]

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
    previous = previous_findings(project, entry)

    request = %Request{
      model: config().model,
      role: @role,
      prefix: [%Block{text: doctrine(), cache_breakpoint: true}],
      messages: [
        %{role: :user, content: message(project, entry, screens, opts[:surface], previous)}
      ],
      tools: [],
      max_turns: @max_turns
    }

    with {:ok, response} <- chat(project, entry, request, opts) do
      raw = answer_text(response)

      case JsonAnswer.decode(raw, "verdict") do
        {:ok, %{"verdict" => verdict} = answer} when verdict in ["approved", "rejected"] ->
          answered(project, entry, screens, request, answer, raw, {opts, previous})

        _unreadable ->
          write(project, entry, unreadable_text(entry, request.model, raw))
          {:inconclusive, :unreadable_answer}
      end
    end
  end

  defp answered(project, entry, screens, request, answer, raw, {opts, previous}) do
    scores = valid_scores(answer["scores"])

    if screens != [] and scores == nil do
      write(project, entry, unreadable_text(entry, request.model, raw))
      {:inconclusive, :no_scores}
    else
      {scores, craft_findings, craft_note} = craft(project, entry, screens, scores, opts)
      answer = Map.update(answer, "findings", craft_findings, &(craft_findings ++ List.wrap(&1)))

      base =
        conformity_text(project, answer["design_conformity"]) <>
          gate_section(opts[:page_gate]) <> craft_note

      result =
        judge(
          project,
          entry,
          screens,
          request.model,
          answer["verdict"],
          answer["findings"],
          base <> scores_text(scores),
          {previous, scores}
        )

      second = config()[:second_model]

      if result == :approved and screens != [] and second do
        second_judge(
          {project, entry, screens, request},
          {answer, scores, base},
          {opts, previous},
          second
        )
      else
        result
      end
    end
  end

  # FAB-705.14: a second model, blind to the first answer, asks the same question of an approved
  # phase; the lower score per line stands, so the pair can only be stricter than either judge.
  defp second_judge({project, entry, screens, request}, {answer, scores, base}, ctx, second) do
    {opts, previous} = ctx

    case second_answer(project, entry, %{request | model: second}, opts) do
      {:ok, answer2, scores2} ->
        lowest =
          Map.merge(scores, Map.new(scores2, fn {k, v} -> {k, min(v, scores[k] || v)} end))

        verdict = if "rejected" in [answer["verdict"], answer2["verdict"]], do: "rejected"
        findings = List.wrap(answer["findings"]) ++ List.wrap(answer2["findings"])

        extra =
          base <>
            scores_text(lowest, {scores, scores2}) <> "\nSecond judge: #{second}\n"

        judge(
          project,
          entry,
          screens,
          request.model,
          verdict || "approved",
          findings,
          extra,
          {previous, lowest}
        )

      {:inconclusive, reason} ->
        {:inconclusive, {:second_judge, reason}}
    end
  end

  defp second_answer(project, entry, request, opts) do
    with {:ok, response} <- chat(project, entry, request, opts, "milestone review (second judge)") do
      raw = answer_text(response)

      with {:ok, %{"verdict" => verdict} = answer} when verdict in ["approved", "rejected"] <-
             JsonAnswer.decode(raw, "verdict"),
           %{} = scores <- valid_scores(answer["scores"]) do
        {:ok, answer, scores}
      else
        _unreadable ->
          write(project, entry, unreadable_text(entry, request.model, raw))
          {:inconclusive, :unreadable_answer}
      end
    end
  end

  defp judge(project, entry, screens, model, verdict, raw_findings, extra, {previous, scores}) do
    {kept, discarded} =
      raw_findings
      |> List.wrap()
      |> Enum.filter(&is_map/1)
      |> Enum.map(&normalize/1)
      |> Enum.split_with(&anchored?/1)

    {forced, kept} = force_by_scores(kept, scores)
    {blocking, notes} = split_blocking(kept, verdict, previous)
    blocking = forced ++ blocking

    text =
      review_text(entry, model, verdict, screens, blocking, notes, discarded, blocking != []) <>
        extra

    write(project, entry, text)

    if blocking != [], do: {:rejected, blocking}, else: :approved
  end

  # All the lines the model scores (`@items` but craft), integers 1..5; anything else is no scores
  # at all. Only those lines are kept.
  defp valid_scores(%{} = scores) do
    keys = for {n, _name} <- @items, n != @craft, do: "#{n}"
    values = for key <- keys, do: scores[key]
    if Enum.all?(values, &(is_integer(&1) and &1 in 1..5)), do: Map.take(scores, keys)
  end

  defp valid_scores(_missing), do: nil

  # The lines under the floor (or, when all pass it but the mean does not, the lowest) block: their
  # anchored findings, or a synthetic one. The score is the model's, the rejection the code's.
  defp force_by_scores(kept, nil), do: {[], kept}

  defp force_by_scores(kept, scores) do
    marks = marks(scores)
    low = for {_n, _name, s} = m <- marks, s < @min_item, do: m
    mean = Enum.sum(for {_n, _name, s} <- marks, do: s) / length(marks)
    floor = marks |> Enum.map(&elem(&1, 2)) |> Enum.min()

    failing =
      cond do
        low != [] -> low
        mean < @min_mean -> Enum.filter(marks, &(elem(&1, 2) == floor))
        true -> []
      end

    Enum.reduce(failing, {[], kept}, fn {n, name, score}, {forced, rest} ->
      {mine, rest} = Enum.split_with(rest, &Regex.match?(~r/^rubric #{n}\b/i, &1.anchor))
      mine = if mine == [], do: [synthetic(n, name, score, low == [] && mean)], else: mine
      {forced ++ Enum.map(mine, &%{&1 | blocks: true}), rest}
    end)
  end

  # The scored lines present in `scores` (craft may be missing).
  defp marks(scores) do
    for {n, name} <- @items, Map.has_key?(scores, "#{n}"), do: {n, name, scores["#{n}"]}
  end

  # `mean` is false when the line itself is under the floor, else the mean that failed the phase.
  defp synthetic(n, name, score, mean) do
    why =
      if mean,
        do: "the mean #{Float.round(mean, 2)} is below #{@min_mean}",
        else: "below the minimum #{@min_item}"

    %{
      kind: "visual",
      page: nil,
      width: nil,
      what: "rubric #{n} (#{name}) scored #{score}, #{why}",
      anchor: "rubric #{n}: #{name}",
      fix: "bring #{name} to the level of the reference screen",
      blocks: true,
      reason: nil
    }
  end

  # `columns`: the two judges' scores when there was a second one (`scores` is then their minimum).
  defp scores_text(scores, columns \\ nil)
  defp scores_text(nil, _columns), do: ""

  defp scores_text(scores, columns) do
    marks = marks(scores)
    mean = Enum.sum(for {_n, _name, s} <- marks, do: s) / length(marks)
    failed? = Enum.any?(marks, &(elem(&1, 2) < @min_item)) or mean < @min_mean

    lines =
      Enum.map_join(marks, "\n", fn {n, name, s} ->
        "- rubric #{n} #{name}: #{s}" <> columns_text(columns, n)
      end)

    """

    ## Scores

    #{lines}
    Minimum: #{@min_item} per item, mean #{@min_mean}
    Result: #{if failed?, do: "failed by scores", else: "passed"}
    """
  end

  defp columns_text(nil, _n), do: ""
  defp columns_text({first, second}, n), do: " (first #{first["#{n}"]}, second #{second["#{n}"]})"

  # No finding says `blocks`: the model's verdict decides, as before. Otherwise only `blocks:
  # true` (or a missing field next to others that have it) blocks, and a finding that blocks on
  # the page and anchor of one the previous review did not block is a note.
  defp split_blocking(kept, verdict, previous) do
    if Enum.all?(kept, &is_nil(&1.blocks)) do
      if verdict == "rejected", do: {kept, []}, else: {[], kept}
    else
      {blocking, notes} = Enum.split_with(kept, &(&1.blocks != false))
      {blocking, demoted} = Enum.split_with(blocking, &(not unblocked_before?(&1, previous)))

      reason = "the previous review did not block it"
      demoted = Enum.map(demoted, &%{&1 | blocks: false, reason: reason})
      {Enum.map(blocking, &%{&1 | blocks: true}), notes ++ demoted}
    end
  end

  defp unblocked_before?(finding, previous) do
    Enum.any?(
      previous,
      &(&1.blocks == false and &1.page == finding.page and &1.anchor == finding.anchor)
    )
  end

  defp normalize(raw) do
    %{
      kind: text(raw["kind"]),
      page: raw["page"],
      width: raw["width"],
      what: text(raw["what"]),
      anchor: text(raw["anchor"]),
      fix: text(raw["fix"]),
      blocks: if(is_boolean(raw["blocks"]), do: raw["blocks"]),
      reason: nil
    }
  end

  defp anchored?(finding),
    do: finding.anchor != "" and finding.what != "" and finding.kind in @kinds

  defp text(nil), do: ""
  defp text(value) when is_binary(value), do: String.trim(value)
  defp text(value), do: value |> to_string() |> String.trim()

  # Line 11: the craft judge on the screens' PNGs. `{scores, findings, note}`; off or failed, the
  # scores stay as they are (line 11 out of the account) and the note says why.
  defp craft(_project, _entry, [], scores, _opts), do: {scores, [], ""}

  defp craft(project, entry, screens, scores, opts) do
    judge_opts =
      [surface: opts[:surface] || :web, product: entry["goal"] || "", root: project.path] ++
        Keyword.take(opts, [:needle])

    case Craft.judge(Enum.map(screens, & &1.path), judge_opts) do
      {:ok, result, usage} ->
        record_spend(
          project,
          entry,
          Craft.config().model,
          usage,
          "milestone review (craft judge)"
        )

        {Map.put(scores, "#{@craft}", result.score), craft_findings(result), craft_text(result)}

      {:error, :disabled, _usage} ->
        {scores, [], ""}

      {:error, reason, usage} ->
        if usage,
          do:
            record_spend(
              project,
              entry,
              Craft.config().model,
              usage,
              "milestone review (craft judge)"
            )

        {scores, [],
         "\n## Craft judge\n\n- not available (#{inspect(reason)}): line 11 is out of the account\n"}
    end
  end

  defp craft_findings(%{score: score, better: better}) when score < 4 do
    for what <- better do
      %{
        "kind" => "visual",
        "what" => what,
        "anchor" => "rubric #{@craft}: craft",
        "fix" => "bring the screen to the level of the real products it was compared with",
        "blocks" => false
      }
    end
  end

  defp craft_findings(_good), do: []

  defp craft_text(result) do
    """

    ## Craft judge

    - Score: #{result.score} (the weakest screen)
    - Confidence: #{result.confidence || "not given"}
    - Strengths: #{if result.strengths == [], do: "none", else: Enum.join(result.strengths, " | ")}
    """
  end

  # --- the call -----------------------------------------------------------------------------

  defp chat(project, entry, request, opts, label \\ "milestone review") do
    provider_opts = opts |> Keyword.take([:needle]) |> Keyword.put(:root, project.path)

    case Provider.chat_paid(request, provider_opts) do
      {:ok, response} ->
        record_spend(project, entry, request.model, response.usage, label)
        {:ok, response}

      # A session cut by the quota wall was paid for all the same.
      {:error, {:with_usage, reason, usage}} ->
        record_spend(project, entry, request.model, usage, label)
        {:inconclusive, {:provider, reason}}

      {:error, reason} ->
        {:inconclusive, {:provider, reason}}
    end
  end

  defp record_spend(project, entry, model, usage, label) do
    {:ok, record} = CostUsage.to_record(model, usage, dispatch_id: 0, turn: 1)

    _ =
      %PlanningRun{}
      |> PlanningRun.changeset(%{
        project_id: project.id,
        reason: "#{label}, phase #{entry["id"]}",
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

  defp message(project, entry, screens, surface, previous) do
    sketches = Screens.reference(project, entry["id"])

    [
      "Review the milestone of phase #{entry["id"]} of the roadmap. Its mechanical checks " <>
        "already passed; judge the screens and the architecture against the rubrics.",
      "<roadmap-phase>\n#{Jason.encode!(entry, pretty: true)}\n</roadmap-phase>",
      "<screens>\n#{Enum.map_join(screens, "\n", &screen_line/1)}\n</screens>",
      terminal_note(surface),
      section("chosen-tile", tile_text(project)),
      section("sketches", sketches),
      section("approval", read_conception(project, "APPROVAL.md")),
      section("map", read_management(project, Paths.map())),
      section("decisions", read_management(project, Paths.decisions())),
      design_section(project),
      previous_section(previous),
      "Open every screen#{if sketches, do: ", every sketch's PNG"} and the tile's PNG with your read tool, then answer with ONE json " <>
        ~s<block: {"verdict": "approved" | "rejected", "findings": [...] (each with "blocks": true | false), "scores": {"1": n, ..., "7": n, "10": n}> <>
        conformity_key(project) <> "}."
    ]
    |> Enum.reject(&is_nil/1)
    |> Enum.join("\n\n")
  end

  defp previous_section([]), do: nil

  defp previous_section(previous),
    do: "<previous-review>\n#{Enum.map_join(previous, "\n", &kept_line/1)}\n</previous-review>"

  # The findings of the phase's last `review.md` (read before this review overwrites it), parsed
  # from the `kept_line/1` format; a line of the old format (no marker) counts as one that blocked.
  defp previous_findings(project, entry) do
    path = Path.join(directory(project, entry["id"]), "review.md")

    case File.read(path) do
      {:ok, text} -> text |> String.split("\n") |> Enum.flat_map(&parse_line/1)
      {:error, _reason} -> []
    end
  end

  @line ~r/^- \[julgado\] (\w+)(?: \((blocks|note)\))?, (no screen|`[^`]*`(?: at \d+ px)?): (.*) Fix: (.*) Anchor: (.*?)(?: Note: .*)?$/

  defp parse_line(line) do
    case Regex.run(@line, line) do
      [_, kind, marker, where, what, fix, anchor] ->
        {page, width} = parse_where(where)

        [
          %{
            kind: kind,
            page: page,
            width: width,
            what: what,
            fix: fix,
            anchor: anchor,
            blocks: marker != "note",
            reason: nil
          }
        ]

      nil ->
        []
    end
  end

  defp parse_where("no screen"), do: {nil, nil}

  defp parse_where(where) do
    [_, page, width] = Regex.run(~r/^`([^`]*)`(?: at (\d+) px)?$/, where) |> pad_width()
    {page, width && String.to_integer(width)}
  end

  defp pad_width([_, _] = match), do: match ++ [nil]
  defp pad_width(match), do: match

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
    case Conception.chosen(project) do
      %{refined: true, png: png, html: html, tile: tile} when is_binary(png) ->
        "final screen (refined from tile #{tile})
- html: #{html}
- png: #{png}"

      _ ->
        raw_tile_text(project)
    end
  end

  defp raw_tile_text(project) do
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

  defp review_text(entry, model, verdict, screens, blocking, notes, discarded, rejected?) do
    """
    # Milestone review - phase #{entry["id"]}

    - Reviewed at: #{now()}
    - Model: #{model}
    - Verdict: #{if rejected?, do: "rejected", else: "approved"}
    - Model verdict: #{verdict}#{outcome_note(verdict, blocking, notes)}

    ## Screens

    #{Enum.map_join(screens, "\n", &screen_line/1)}

    ## Findings

    #{lines(blocking, &kept_line/1)}

    ## Notes

    #{lines(notes, &kept_line/1)}

    ## Discarded

    #{lines(discarded, &discarded_line/1)}
    """
  end

  defp outcome_note("rejected", [], []), do: " (no anchored finding: the phase passes)"
  defp outcome_note("rejected", [], _notes), do: " (no finding blocks: the phase passes)"
  defp outcome_note(_verdict, _blocking, _notes), do: ""

  defp lines([], _fun), do: "none"
  defp lines(findings, fun), do: Enum.map_join(findings, "\n", fun)

  defp kept_line(f) do
    "- [julgado] #{f.kind}#{marker(f)}, #{where(f)}: #{f.what} Fix: #{f.fix} " <>
      "Anchor: #{f.anchor}" <> if(f.reason, do: " Note: #{f.reason}", else: "")
  end

  defp marker(%{blocks: true}), do: " (blocks)"
  defp marker(%{blocks: false}), do: " (note)"
  defp marker(_legacy), do: ""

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
