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
  """

  alias Factory.Conception
  alias Factory.Cost.Usage, as: CostUsage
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

  @typedoc "A screen captured for the review."
  @type screen :: %{page: String.t(), width: pos_integer(), path: Path.t()}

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
  provider (tests).
  """
  @spec run(Project.t(), map(), [screen()], keyword()) ::
          :approved | {:rejected, [finding()]} | {:inconclusive, term()}
  def run(%Project{} = project, entry, screens, opts \\ []) do
    if enabled?(), do: review(project, entry, screens, opts), else: :approved
  end

  defp review(project, entry, screens, opts) do
    request = %Request{
      model: config().model,
      role: @role,
      prefix: [%Block{text: doctrine(), cache_breakpoint: true}],
      messages: [%{role: :user, content: message(project, entry, screens)}],
      tools: [],
      max_turns: @max_turns
    }

    with {:ok, response} <- chat(project, entry, request, opts) do
      raw = answer_text(response)

      case JsonAnswer.decode(raw, "verdict") do
        {:ok, %{"verdict" => verdict} = answer} when verdict in ["approved", "rejected"] ->
          judge(project, entry, screens, request.model, verdict, answer["findings"])

        _unreadable ->
          write(project, entry, unreadable_text(entry, request.model, raw))
          {:inconclusive, :unreadable_answer}
      end
    end
  end

  defp judge(project, entry, screens, model, verdict, raw_findings) do
    {kept, discarded} =
      raw_findings
      |> List.wrap()
      |> Enum.filter(&is_map/1)
      |> Enum.map(&normalize/1)
      |> Enum.split_with(&anchored?/1)

    write(project, entry, review_text(entry, model, verdict, screens, kept, discarded))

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

  defp message(project, entry, screens) do
    [
      "Review the milestone of phase #{entry["id"]} of the roadmap. Its mechanical checks " <>
        "already passed; judge the screens and the architecture against the rubrics.",
      "<roadmap-phase>\n#{Jason.encode!(entry, pretty: true)}\n</roadmap-phase>",
      "<screens>\n#{Enum.map_join(screens, "\n", &screen_line/1)}\n</screens>",
      section("chosen-tile", tile_text(project)),
      section("approval", read_conception(project, "APPROVAL.md")),
      section("map", read_management(project, Paths.map())),
      section("decisions", read_management(project, Paths.decisions())),
      "Open every screen and the tile's PNG with your read tool, then answer with ONE json " <>
        "block: {\"verdict\": \"approved\" | \"rejected\", \"findings\": [...]}."
    ]
    |> Enum.reject(&is_nil/1)
    |> Enum.join("\n\n")
  end

  defp screen_line(screen), do: "- page `#{screen.page}` at #{screen.width} px: #{screen.path}"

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
