defmodule Factory.Conception do
  @moduledoc """
  The conception flow (FAB-407.4, part 1): what runs BEFORE the task plan of a new project.

      A briefing   (Sonnet)  objective, audience, platform, constraints; asks nothing - every gap
                             becomes a registered assumption
      B research   (Sonnet + web)  three fronts IN SEQUENCE: market, platform, visual references
      C conception (Opus)    `CONCEPCAO.md` + the roadmap JSON of the WHOLE project
      D critic     (Opus)    tries to bring scope, premises and schedule down; one correction
      E validation (code)    `Factory.Conception.Roadmap`; invalid roadmap is refused unwritten
      F summary    (Sonnet)  `SUMMARY.md`: one page of prose for the human
      G direction  (Sonnet)  three style tiles, ONE call each and in parallel, each an HTML
                             file rendered to a PNG beside it (FAB-407.19)

  C and D share the SAME request prefix (doctrine + request + brief + research), on the same
  model and role, back to back: D reads the prefix from the cache C wrote. Only the message
  differs.

  ## Files and database

  Each step writes its output under `<project>/_management/conception/` and a row in
  `conception_steps` (status, model, effort, tokens, cost). A rerun skips every step already
  `done` and resumes at the first one that is not - a quota wall or a provider error in the
  middle costs only the step that was in flight.

  ## A refused roadmap goes back to the critic (R-F10)

  If E refuses the roadmap, the same run asks D ONCE more, with the refusal attached as a
  readable sentence and the way to fix it (`refusal_summary/1` plus a fix hint), then runs E
  again. A second refusal stops the conception with D and E `failed`: D, the step that wrote
  the roadmap, is never left `done` behind a refused roadmap, so "run again" redoes D (with the
  refusal) instead of re-reading the same `D-critique.md` into the same error.

  ## Step F: summary

  F reads the revised conception and the roadmap and answers the one-page summary, in prose.
  An empty summary is refused (`{:invalid_summary, :no_summary}`) and F is retried alone.

  ## Step G: the visual direction (FAB-407.19)

  The style tiles used to be a paragraph of F's prompt, asked in the same call as the summary;
  measured on the `lojinha-3d` demonstration, they came out as sample boards and all fell into
  the same direction. G gives them a step and a doctrine of their own (`direction.md`): ONE
  call per tile, the three in flight together (`Task.async_stream`, ordered, all awaited),
  each with the request, `CONCEPCAO.md`, the visual front of the research and ONE variety
  constraint given by code (`direction_constraints/0`), because free generations converge.

  Each answer must be exactly one fenced `html` block with no fence inside the file. A refused
  answer is asked ONCE more with the refusal attached (as R-F10 does for the roadmap); a second
  refusal leaves that tile out (`G-raw-tile-N.txt` keeps the answer) and the step passes when
  at least 2 tiles are valid. Fewer fails G with a sentence for a human; a rerun redoes only G,
  and only the tiles not yet on disk. Each tile is rendered to `style-tiles/tile-N.png` with
  `Factory.Conception.Capture.png_with_notes/3`, which waits for the web font; a machine
  without a browser still finishes G (the HTML stays, the PNG is absent, and `SUMMARY.md` and
  the step's `error` column say so).

  A conception from before G (F `done` and `style-tiles/` on disk, no G row) counts G as done.

  ## The gate

  When F passes, `projects.conception_state` becomes `"awaiting_approval"`. Nothing plans a
  task until `approve/1` moves it to `"approved"`: `Factory.Planner.plan/3` and the autopilot
  ask `ensure_plannable/1`. A project with no conception (`nil`) is unaffected.

  ## Configuration

  `config :factory, :conception` maps `:briefing | :research | :concept | :critic` to
  `%{model:, effort:, max_turns:}`; `step_config/1` reads it (`:summary` and `:direction` too;
  `:direction` also carries `max_tokens`, `timeout` and `font_wait_ms`). Opus only in
  `:concept` and `:critic`. `effort` is recorded on the step and passed to the provider, which
  the CLI adapter turns into `--effort <level>`.

  Running against the real `claude` CLI consumes subscription quota. Tests use
  `Factory.Provider.Fake`.
  """

  import Ecto.Query, only: [from: 2]
  require Logger

  alias Factory.Catalog.Selection
  alias Factory.Conception.Capture
  alias Factory.Conception.Phases
  alias Factory.Conception.Roadmap
  alias Factory.Conception.Step
  alias Factory.Cost.Pricing
  alias Factory.Criteria.Allowlist
  alias Factory.Dispatch, as: PromptDispatch
  alias Factory.Management.Json
  alias Factory.Projects.Project
  alias Factory.Provider
  alias Factory.Provider.Block
  alias Factory.Provider.Request
  alias Factory.Publishing.Git
  alias Factory.Repo
  alias Factory.Tasks.Task
  alias Factory.Tools.Catalog
  alias Mix.Tasks.Factory.Plan

  @steps [
    {"A", :briefing, "briefing"},
    {"B", :research, "research"},
    {"C", :concept, "concept"},
    {"D", :critic, "critic"},
    {"E", :validation, "validation"},
    {"F", :summary, "summary"},
    {"G", :direction, "direction"}
  ]

  @fronts [
    {"market",
     "Market and competitors: who already solves this, how they are priced, what users complain about, where the gap is."},
    {"platform",
     "Platform and technique: the realistic way to build this on the chosen platform, the libraries and services that exist for it, limits and costs."},
    {"visual",
     "Visual references: three real references of this segment and, for each, what distinguishes it (its ground colour, its type voice, its signature); then the default page this category always ships, named as the look to avoid."}
  ]

  @defaults %{
    briefing: %{model: "sonnet-5", effort: "low", max_turns: 6},
    research: %{model: "sonnet-5", effort: "medium", max_turns: 15},
    concept: %{model: "opus-5", effort: "high", max_turns: 10},
    critic: %{model: "opus-5", effort: "high", max_turns: 10},
    summary: %{model: "sonnet-5", effort: "medium", max_turns: 6},
    # Measured on the tile test (16/11): up to 51k output tokens and 489 s in one Opus call;
    # 9k to 19k and 72 s to 151 s in Sonnet. `max_tokens` reaches the Messages API adapter (its
    # own default is 8192); `timeout` replaces the CLI session's 10 minutes for this step only.
    direction: %{
      model: "sonnet-5",
      effort: "medium",
      max_turns: 6,
      max_tokens: 64_000,
      timeout: :timer.minutes(20),
      font_wait_ms: 8_000
    }
  }

  # One per tile, by code: five of five free generations fell into the same direction.
  @direction_constraints [
    "Ground: white or near-white and cool. Heading voice: a serif.",
    "Ground: a saturated or deep colour. Heading voice: a grotesque sans-serif.",
    "Free: the ground and the heading voice are yours to choose."
  ]

  @min_tiles 2

  # Research is the only step with the web. The names are the catalogue's; the CLI adapter owns
  # their translation (`web_search`/`web_fetch` are in its vocabulary only, not in the role
  # catalogue, so the model-endpoint tool loop never sees them).
  @research_vocabulary ~w[read list search web_search web_fetch]

  @blocking_states ~w[in_progress awaiting_approval]
  @dir ["_management", "conception"]

  @doc "The ordered steps as `{key, atom, name}`."
  @spec steps() :: [{String.t(), atom(), String.t()}]
  def steps, do: @steps

  @doc "The research fronts of step B as `{front, focus}`."
  @spec fronts() :: [{String.t(), String.t()}]
  def fronts, do: @fronts

  @doc "The variety constraint of each style tile of step G, in tile order."
  @spec direction_constraints() :: [String.t()]
  def direction_constraints, do: @direction_constraints

  @doc "Model, effort and turn cap of an agent step (`:briefing` ... `:summary`, `:direction`)."
  @spec step_config(atom()) :: %{
          required(:model) => String.t(),
          required(:effort) => String.t(),
          required(:max_turns) => pos_integer(),
          optional(atom()) => term()
        }
  def step_config(step) do
    configured = Application.get_env(:factory, :conception, %{})
    Map.merge(Map.fetch!(@defaults, step), Map.get(configured, step, %{}))
  end

  @doc "Where the conception files of `project` live."
  @spec directory(Project.t()) :: Path.t()
  def directory(%Project{path: path}), do: Path.join([path | @dir])

  # --- the gate -------------------------------------------------------------------------

  @doc """
  `:ok` when planning/dispatching may proceed for this project (a `Project`, or its id):
  conception never ran (`nil`) or was approved. `{:error, {:conception_not_approved, state}}`
  while it is running or awaiting the human approval.
  """
  @spec ensure_plannable(Project.t() | integer()) :: :ok | {:error, term()}
  def ensure_plannable(%Project{conception_state: state}) when state in @blocking_states,
    do: {:error, {:conception_not_approved, state}}

  def ensure_plannable(%Project{}), do: :ok

  def ensure_plannable(project_id) when is_integer(project_id) do
    case Repo.get(Project, project_id) do
      nil -> :ok
      project -> ensure_plannable(project)
    end
  end

  @doc """
  The human approval. Only a project `awaiting_approval` moves to `approved`; any other state
  is refused with `{:error, {:not_awaiting_approval, state}}`. Callable by the panel.

  `tile: n` is the visual direction chosen (default 1). It must be one of the tiles that exist
  (`{:error, {:unknown_tile, n}}` otherwise) and is recorded in `projects.conception_tile` and in
  `APPROVAL.md`, which the planners of the phases read later.
  """
  @spec approve(Project.t() | String.t(), keyword()) :: {:ok, Project.t()} | {:error, term()}
  def approve(target, opts \\ [])

  def approve(name, opts) when is_binary(name) do
    case Repo.get_by(Project, name: name) do
      nil -> {:error, :project_not_found}
      project -> approve(project, opts)
    end
  end

  def approve(%Project{} = project, opts) do
    case Repo.get!(Project, project.id) do
      %Project{conception_state: "awaiting_approval"} = fresh ->
        with {:ok, tile} <- choose_tile(fresh, Keyword.get(opts, :tile)),
             :ok <- write_approval(fresh, tile),
             _ = commit_artifacts(fresh, "approval"),
             {:ok, approved} <-
               fresh
               |> Project.changeset(%{conception_state: "approved", conception_tile: tile})
               |> Repo.update() do
          # The actuator of the roadmap (FAB-407.5): approving releases the planner of phase 1.
          _ = Phases.enqueue_first(approved, Keyword.take(opts, [:oban]))
          {:ok, approved}
        end

      %Project{conception_state: state} ->
        {:error, {:not_awaiting_approval, state}}
    end
  end

  @relative_dir "_management/conception"

  @doc """
  Commits whatever is pending in `_management/conception/` in the generated project's own
  repository, and ONLY those paths (FAB-407.5). Left untracked, those files made every later
  builder commit refuse with `changes_outside_areas` and the task was replanned for nothing.

  Idempotent: nothing pending is `:ok`. Returns `:ok`, `{:warn, reason}` when the project has no
  git repository or the commit could not be made (it only warns, never fails the caller).
  """
  @spec commit_artifacts(Project.t(), String.t()) :: :ok | {:warn, term()}
  def commit_artifacts(%Project{path: root}, what \\ "conception artifacts") do
    cond do
      not File.dir?(Path.join(root, ".git"), [:raw]) ->
        Logger.warning("conception: #{root} has no git repository; artifacts left uncommitted")
        {:warn, :no_repository}

      not File.dir?(Path.join(root, @relative_dir), [:raw]) ->
        :ok

      true ->
        commit_pending(root, "chore(conception): #{what}")
    end
  rescue
    error -> {:warn, error}
  end

  defp commit_pending(root, message) do
    with {:ok, [_ | _]} <- Git.uncommitted(root, [@relative_dir]),
         # Unrelated work sharing the tree (a builder in flight) must not refuse this commit.
         {:ok, outside} <- Git.changes_outside(root, [@relative_dir]),
         {:ok, _} <- Git.commit(root, [@relative_dir], message, tolerate: outside) do
      :ok
    else
      {:ok, []} ->
        :ok

      {:error, {:git_failed, %{stdout: out}}} = error ->
        if String.contains?(out, "nothing to commit"), do: :ok, else: warn(error)

      other ->
        warn(other)
    end
  end

  defp warn(reason) do
    Logger.warning("conception: could not commit the artifacts: " <> inspect(reason))
    {:warn, reason}
  end

  defp choose_tile(_project, nil), do: {:ok, 1}

  defp choose_tile(project, tile) when is_integer(tile) do
    available = Enum.map(tiles(project), & &1.number)

    if tile in available or (tile == 1 and available == []),
      do: {:ok, tile},
      else: {:error, {:unknown_tile, tile}}
  end

  defp choose_tile(_project, other), do: {:error, {:unknown_tile, other}}

  defp write_approval(project, tile) do
    dir = directory(project)
    File.mkdir_p!(dir)
    at = DateTime.utc_now() |> DateTime.truncate(:second) |> DateTime.to_iso8601()

    File.write!(Path.join(dir, "APPROVAL.md"), """
    # Approval

    - Approved at: #{at}
    - Visual direction: tile #{tile} (`style-tiles/tile-#{tile}.html`)

    Planners of the phases: take palette, typography and component style from that tile and keep
    every screen consistent with it. The rest of the conception is in `CONCEPCAO.md` and
    `roadmap.json`.
    """)

    :ok
  end

  @doc "The text of `SUMMARY.md`, or `nil` while step F has not written it."
  @spec summary(Project.t()) :: String.t() | nil
  def summary(%Project{} = project) do
    case File.read(Path.join(directory(project), "SUMMARY.md")) do
      {:ok, text} -> text
      {:error, _reason} -> nil
    end
  end

  @doc """
  The style tiles of a project as `%{number:, html:, png:}` in order; `png` is `nil` when the
  preview could not be rendered.
  """
  @spec tiles(Project.t()) :: [%{number: pos_integer(), html: Path.t(), png: Path.t() | nil}]
  def tiles(%Project{} = project) do
    # `File.ls` and not `Path.wildcard`: on Windows the backslashes of the project path would be
    # read as escapes by the glob.
    tiles_dir = Path.join(directory(project), "style-tiles")

    files =
      case File.ls(tiles_dir) do
        {:ok, files} -> files
        {:error, _reason} -> []
      end

    files |> Enum.flat_map(&tile_entry(tiles_dir, &1)) |> Enum.sort_by(& &1.number)
  end

  defp tile_entry(tiles_dir, file) do
    case Regex.run(~r/^tile-(\d+)\.html$/, file) do
      [_, number] ->
        html = Path.join(tiles_dir, file)
        png = Path.rootname(html) <> ".png"
        [%{number: String.to_integer(number), html: html, png: if(File.exists?(png), do: png)}]

      nil ->
        []
    end
  end

  @doc "The step rows of a project, in step order."
  @spec list_steps(Project.t()) :: [Step.t()]
  def list_steps(%Project{id: id}) do
    Repo.all(from(s in Step, where: s.project_id == ^id, order_by: s.key))
  end

  # --- the run --------------------------------------------------------------------------

  @doc """
  Runs (or resumes) the conception of `name` for `request`.

  Options: `:path`, `:domain` (only for a project that does not exist yet), `:needle` (the
  `Factory.Provider.Fake` needle, required in tests), `:capture` (a function
  `(html_path, png_path)` replacing `Factory.Conception.Capture.png/2`, for tests),
  `:research_concurrency` (fronts of step B in flight at once; default `config :factory,
  :research_concurrency`, 3; 1 runs one at a time). A project that was approved, or that
  already has tasks, is refused.

  Returns `{:ok, %{project: project, state: "awaiting_approval", steps: [step]}}` or
  `{:error, {step_key, reason}}` having left the finished steps recorded.
  """
  @spec run(String.t(), String.t(), keyword()) :: {:ok, map()} | {:error, term()}
  def run(request, name, opts \\ []) when is_binary(request) and is_binary(name) do
    with {:ok, project} <- Plan.ensure_project(name, opts[:path], opts[:domain]),
         :ok <- guard(project),
         {:ok, project} <- start(project) do
      dir = directory(project)
      File.mkdir_p!(dir)
      request = stored_request(dir, request)
      ctx = %{project: project, dir: dir, request: request, opts: opts}

      # One commit per run (git costs a process spawn per call), success or halt alike, so the
      # raw answer of a failed step is committed too.
      result = run_steps(ctx)
      _ = commit_artifacts(project, "conception")

      case result do
        :ok ->
          {:ok, project} = set_state(project, "awaiting_approval")
          {:ok, %{project: project, state: project.conception_state, steps: list_steps(project)}}

        {:error, _reason} = error ->
          error
      end
    end
  end

  defp guard(%Project{conception_state: "approved"}), do: {:error, :already_approved}
  defp guard(%Project{conception_state: "delivery_ready"}), do: {:error, :already_approved}

  defp guard(%Project{id: id, name: name}) do
    if Repo.exists?(from(t in Task, where: t.project_id == ^id)),
      do: {:error, {:project_already_exists, name}},
      else: :ok
  end

  defp start(%Project{conception_state: "in_progress"} = project), do: {:ok, project}
  defp start(project), do: set_state(project, "in_progress")

  defp set_state(project, state) do
    project |> Project.changeset(%{conception_state: state}) |> Repo.update()
  end

  # The request that started the conception is the one every rerun uses, so a retry from the
  # command line cannot silently change what C and D already read.
  defp stored_request(dir, request) do
    path = Path.join(dir, "request.md")

    if File.exists?(path) do
      File.read!(path)
    else
      File.write!(path, request)
      request
    end
  end

  defp run_steps(ctx) do
    Enum.reduce_while(@steps, :ok, fn {key, atom, name}, :ok ->
      case run_row(ctx.project, key, name) do
        %Step{status: "done"} -> {:cont, :ok}
        %Step{} = row -> run_step(ctx, row, atom)
      end
    end)
  end

  # E refused the roadmap: D (already reset to failed, the refusal recorded on E) is asked once
  # more in this same run, and E judges its new answer. A second refusal halts.
  defp run_step(ctx, row, :validation) do
    case execute(ctx, row, :validation) do
      {:halt, {:error, {"E", _reason}}} ->
        with {:cont, :ok} <- execute(ctx, step_row(ctx.project, "D", "critic"), :critic) do
          execute(ctx, Repo.reload!(row), :validation)
        end

      other ->
        other
    end
  end

  defp run_step(ctx, row, atom), do: execute(ctx, row, atom)

  # A conception from before step G (FAB-407.19) has its tiles on disk, written by F, and no G
  # row: G counts as done, so it stays approvable and a rerun does not pay for new tiles.
  defp run_row(project, "G", name) do
    case Repo.get_by(Step, project_id: project.id, key: "G") do
      nil ->
        if tiles(project) == [],
          do: step_row(project, "G", name),
          else: inherited_direction(project, name)

      row ->
        row
    end
  end

  defp run_row(project, key, name), do: step_row(project, key, name)

  defp inherited_direction(project, name) do
    Repo.insert!(
      Step.changeset(%Step{}, %{
        project_id: project.id,
        key: "G",
        name: name,
        status: "done",
        model: "code",
        output_path: Path.join(directory(project), "style-tiles"),
        error: "style tiles written by step F, before step G existed",
        finished_at: DateTime.utc_now()
      })
    )
  end

  defp step_row(project, key, name) do
    Repo.get_by(Step, project_id: project.id, key: key) ||
      Repo.insert!(Step.changeset(%Step{}, %{project_id: project.id, key: key, name: name}))
  end

  defp execute(ctx, %Step{key: key} = row, atom) do
    case perform(atom, ctx) do
      {:ok, result} ->
        save(
          row,
          %{status: "done", error: nil, finished_at: DateTime.utc_now()}
          |> Map.merge(result)
          |> carry_previous_spend(row)
        )

        {:cont, :ok}

      {:error, reason} ->
        failure(ctx, row, atom, reason)
        {:halt, {:error, {key, reason}}}

      # The provider answered and the step still failed: keep the raw answer and the spend
      # (FAB-407.4). The row's counters are cumulative across attempts.
      {:error, reason, %{raw: raw, spend: spend} = info} ->
        suffix = if info[:label], do: "-" <> info.label, else: ""
        _ = write!(ctx, "#{key}-raw#{suffix}.txt", raw)
        failure(ctx, row, atom, reason)
        save(Repo.reload!(row), spent_attrs(row, spend))
        {:halt, {:error, {key, reason}}}
    end
  end

  # A step that failed (and was paid for) and then succeeded on a rerun keeps the failed
  # attempts' spend; so does D, which a refused roadmap resets to failed after it was paid.
  defp carry_previous_spend(%{cost_usd: _} = result, %Step{status: status} = row)
       when status in ["failed", "pending"] do
    spent =
      add(
        %{
          input: row.input_tokens || 0,
          cache_write: row.cache_write_tokens || 0,
          cache_read: row.cache_read_tokens || 0,
          output: row.output_tokens || 0,
          cost: row.cost_usd || Decimal.new(0)
        },
        %{
          input: result.input_tokens,
          cache_write: result.cache_write_tokens,
          cache_read: result.cache_read_tokens,
          output: result.output_tokens,
          cost: result.cost_usd
        }
      )

    Map.merge(result, %{
      input_tokens: spent.input,
      cache_write_tokens: spent.cache_write,
      cache_read_tokens: spent.cache_read,
      output_tokens: spent.output,
      cost_usd: spent.cost
    })
  end

  defp carry_previous_spend(result, _row), do: result

  defp spent_attrs(row, spend) do
    %{
      input_tokens: (row.input_tokens || 0) + spend.input,
      cache_write_tokens: (row.cache_write_tokens || 0) + spend.cache_write,
      cache_read_tokens: (row.cache_read_tokens || 0) + spend.cache_read,
      output_tokens: (row.output_tokens || 0) + spend.output,
      cost_usd: Decimal.add(row.cost_usd || Decimal.new(0), spend.cost)
    }
  end

  # A refused roadmap records the refusal on E as text for a human and for the critic (no
  # Elixir term), and takes D out of `done`: its next attempt receives that text.
  defp failure(ctx, row, :validation, reason) do
    save(row, %{status: "failed", error: refusal_summary(reason) <> ". " <> refusal_fix(reason)})
    d = step_row(ctx.project, "D", "critic")
    save(d, %{status: "failed", error: "the roadmap it wrote was refused by step E"})
  end

  defp failure(_ctx, row, :direction, {:too_few_tiles, sentence}),
    do: save(row, %{status: "failed", error: sentence})

  defp failure(_ctx, row, _atom, reason),
    do: save(row, %{status: "failed", error: inspect(reason)})

  defp save(row, attrs), do: row |> Step.changeset(attrs) |> Repo.update!()

  # --- the steps ------------------------------------------------------------------------

  defp result_spend({:ok, _section, spend}), do: spend
  defp result_spend({:error, _reason, %{spend: spend}}), do: spend
  defp result_spend({:error, _reason}), do: zero()

  defp research_concurrency(ctx) do
    max(
      1,
      ctx.opts[:research_concurrency] || Application.get_env(:factory, :research_concurrency, 3)
    )
  end

  defp perform(:briefing, ctx) do
    config = step_config(:briefing)
    text = template("briefing", %{"request" => ctx.request})

    with {:ok, answer, spend} <- chat(ctx, config, "planner", doctrine_prefix(), text) do
      {:ok, output(config, write!(ctx, "A-briefing.md", answer), spend)}
    end
  end

  defp perform(:research, ctx) do
    config = step_config(:research)
    briefing = read!(ctx, "A-briefing.md")

    # The fronts read only `request` and `briefing`, never each other, so they run together
    # (FAB-407.14). `ordered: true` keeps the sections in the order of `@fronts`, and every front
    # is awaited: a failed one does not cut the spend of the ones that finished.
    results =
      Elixir.Task.async_stream(
        @fronts,
        fn {front, focus} ->
          text =
            template("research", %{
              "front" => front,
              "focus" => focus,
              "request" => ctx.request,
              "briefing" => briefing
            })

          cached_or_researched(ctx, config, front, text)
        end,
        max_concurrency: research_concurrency(ctx),
        ordered: true,
        timeout: :infinity
      )
      |> Enum.map(fn
        {:ok, result} -> result
        {:exit, reason} -> {:error, {:research_crashed, reason}}
      end)

    spent = Enum.reduce(results, zero(), fn result, acc -> add(acc, result_spend(result)) end)

    case Enum.find(results, &(elem(&1, 0) == :error)) do
      nil ->
        sections = Enum.map(results, fn {:ok, section, _spend} -> section end)
        path = write!(ctx, "B-research.md", Enum.join(sections, "

"))
        {:ok, output(config, path, spent)}

      {:error, reason, %{spend: _} = info} ->
        {:error, reason, %{info | spend: spent}}

      {:error, _reason} = error ->
        error
    end
  end

  defp perform(:concept, ctx) do
    config = step_config(:concept)
    text = template("concept", %{})

    with {:ok, answer, spend} <- chat(ctx, config, "planner", shared_prefix(ctx), text) do
      {:ok, output(config, write!(ctx, "C-concept.md", answer), spend)}
    end
  end

  defp perform(:critic, ctx) do
    config = step_config(:critic)

    text =
      template("critic", %{
        "concept" => read!(ctx, "C-concept.md"),
        "previous_error" => previous_error(ctx)
      })

    with {:ok, answer, spend} <- chat(ctx, config, "planner", shared_prefix(ctx), text) do
      {:ok, output(config, write!(ctx, "D-critique.md", answer), spend)}
    end
  end

  defp perform(:validation, ctx) do
    with {:ok, map, prose} <- ctx |> read!("D-critique.md") |> Roadmap.extract(),
         {:ok, roadmap} <- Roadmap.validate(map) do
      _path = write!(ctx, "CONCEPCAO.md", revised_conception(prose))
      path = write!(ctx, "roadmap.json", Json.encode!(roadmap))
      {:ok, %{output_path: path, model: "code", effort: nil}}
    end
  end

  defp perform(:summary, ctx) do
    config = step_config(:summary)

    text =
      template("summary", %{
        "request" => String.trim(ctx.request),
        "conception" => read!(ctx, "CONCEPCAO.md"),
        "roadmap" => read!(ctx, "roadmap.json")
      })

    with {:ok, answer, spend} <- chat(ctx, config, "planner", doctrine_prefix(), text) do
      case split_summary(answer) do
        {:ok, prose} -> {:ok, output(config, write!(ctx, "SUMMARY.md", prose <> "\n"), spend)}
        {:error, reason} -> {:error, reason, %{raw: answer, spend: spend}}
      end
    end
  end

  defp perform(:direction, ctx) do
    config = step_config(:direction)
    tiles_dir = Path.join(ctx.dir, "style-tiles")
    File.mkdir_p!(tiles_dir)
    prefix = direction_prefix(ctx)
    count = length(@direction_constraints)

    results =
      @direction_constraints
      |> Enum.with_index(1)
      |> Elixir.Task.async_stream(
        fn {constraint, number} ->
          html_path = Path.join(tiles_dir, "tile-#{number}.html")
          direction_tile(ctx, config, prefix, html_path, {number, constraint})
        end,
        max_concurrency: count,
        ordered: true,
        timeout: :infinity
      )
      |> Enum.zip(1..count)
      |> Enum.map(fn
        {{:ok, result}, _number} -> result
        {{:exit, reason}, number} -> {number, {:absent, {:crashed, reason}}, zero()}
      end)

    spent = Enum.reduce(results, zero(), fn {_n, _outcome, spend}, acc -> add(acc, spend) end)
    valid = for {number, {:ok, html_path}, _spend} <- results, do: {number, html_path}

    if length(valid) < @min_tiles do
      sentence = too_few_tiles(results, valid)
      {:error, {:too_few_tiles, sentence}, %{raw: sentence, spend: spent}}
    else
      lines = Enum.map(results, &tile_line(ctx, config, &1))
      _ = write_tiles_footer(ctx, lines)
      notes = for {_line, note} <- lines, note, do: note
      error = if notes == [], do: nil, else: Enum.join(notes, "; ")
      {:ok, config |> output(tiles_dir, spent) |> Map.put(:error, error)}
    end
  end

  # The summary answer is prose; a stray html block (the old format) is dropped, not refused.
  defp split_summary(answer) do
    prose = answer |> String.replace(~r/```html[ \t]*\r?\n.*?```/s, "") |> String.trim()
    if prose == "", do: {:error, {:invalid_summary, :no_summary}}, else: {:ok, prose}
  end

  # --- step G ---------------------------------------------------------------------------

  # The context every tile shares, as a cached prefix; the constraint goes in the message.
  defp direction_prefix(ctx) do
    context =
      Enum.join(
        [
          "<request>\n#{String.trim(ctx.request)}\n</request>",
          "<conception>\n#{String.trim(read!(ctx, "CONCEPCAO.md"))}\n</conception>",
          "<visual_research>\n#{visual_research(ctx)}\n</visual_research>"
        ],
        "\n\n"
      )

    doctrine_prefix() ++ [%Block{text: context, cache_breakpoint: true}]
  end

  @visual_section ~r/^## Front: visual\s*$(.*?)(?=^## Front: |\z)/ms

  defp visual_research(ctx) do
    front = Path.join(ctx.dir, "B-research-visual.md")
    research = Path.join(ctx.dir, "B-research.md")

    cond do
      File.exists?(front) ->
        front |> File.read!() |> String.trim()

      File.exists?(research) ->
        case Regex.run(@visual_section, File.read!(research)) do
          [_, section] -> String.trim(section)
          nil -> "(no visual research)"
        end

      true ->
        "(no visual research)"
    end
  end

  # A tile already on disk (a rerun after G failed) is not asked, nor paid, again.
  defp direction_tile(ctx, config, prefix, html_path, {number, constraint}) do
    if File.exists?(html_path) do
      {number, {:ok, html_path}, zero()}
    else
      text = template("direction", %{"tile" => "#{number}", "constraint" => constraint})
      ask_tile(ctx, config, %{prefix: prefix, html_path: html_path, number: number}, text, 1)
    end
  end

  # A refused answer is asked once more with the refusal attached; a second refusal (or a
  # provider error, which has no answer to correct) leaves the tile out. `tile` carries the
  # prefix, the HTML path, the number and the spend so far.
  defp ask_tile(ctx, config, tile, text, attempt) do
    tile = Map.put_new(tile, :spent, zero())

    case chat(ctx, config, "planner", tile.prefix, text) do
      {:ok, answer, spend} ->
        tile = %{tile | spent: add(tile.spent, spend)}

        case tile_html(answer) do
          {:ok, html} ->
            File.write!(tile.html_path, html)
            {tile.number, {:ok, tile.html_path}, tile.spent}

          {:error, why} ->
            _ = write!(ctx, "G-raw-tile-#{tile.number}.txt", answer)
            retry_tile(ctx, config, tile, {text, attempt}, why)
        end

      {:error, why, %{raw: raw, spend: spend}} ->
        _ = write!(ctx, "G-raw-tile-#{tile.number}.txt", raw)
        retry_tile(ctx, config, %{tile | spent: add(tile.spent, spend)}, {text, attempt}, why)

      {:error, reason} ->
        {tile.number, {:absent, reason}, tile.spent}
    end
  end

  defp retry_tile(ctx, config, tile, {text, 1}, why),
    do: ask_tile(ctx, config, tile, text <> refusal_note(why), 2)

  defp retry_tile(_ctx, _config, tile, {_text, _attempt}, why),
    do: {tile.number, {:absent, why}, tile.spent}

  defp refusal_note(why) do
    "\n\nYour previous answer was REFUSED: it #{tile_problem(why)}. Answer again with exactly " <>
      "ONE fenced ```html block holding the whole file, and no ``` fence anywhere inside the " <>
      "file.\n"
  end

  @doc """
  The HTML of a step G answer: exactly one fenced `html` block, with no fence inside the file
  (the model once wrapped a script in one). `{:error, reason}` otherwise.
  """
  @spec tile_html(String.t()) :: {:ok, String.t()} | {:error, term()}
  def tile_html(answer) do
    case Regex.split(~r/```html[ \t]*\r?\n/, answer) do
      [_before, rest] -> closed_tile(rest)
      [_no_block] -> {:error, {:html_blocks, 0}}
      parts -> {:error, {:html_blocks, length(parts) - 1}}
    end
  end

  defp closed_tile(rest) do
    case :binary.matches(rest, "```") do
      [] ->
        {:error, :unclosed}

      [{close, _length}] ->
        html = rest |> binary_part(0, close) |> String.trim()
        if html == "", do: {:error, :empty_html}, else: {:ok, html <> "\n"}

      [_ | _] ->
        {:error, :fence_inside}
    end
  end

  defp tile_problem({:html_blocks, 0}), do: "carried no fenced html block"
  defp tile_problem({:html_blocks, n}), do: "carried #{n} html blocks instead of one"
  defp tile_problem(:fence_inside), do: "put a ``` fence inside the file"
  defp tile_problem(:unclosed), do: "left the html block unclosed"
  defp tile_problem(:empty_html), do: "sent an empty html block"
  defp tile_problem({:empty_answer, _stop}), do: "was empty"
  defp tile_problem(:refusal), do: "was a refusal"
  defp tile_problem({:provider, _reason}), do: "never came: the provider failed"
  defp tile_problem({:crashed, _reason}), do: "never came: the call crashed"
  defp tile_problem(_other), do: "could not be read"

  defp too_few_tiles(results, valid) do
    absent =
      for {number, {:absent, why}, _spend} <- results,
          do: "tile #{number} #{tile_problem(why)}"

    "only #{length(valid)} of #{length(results)} style tiles came back valid " <>
      "(at least #{@min_tiles} are needed): " <> Enum.join(absent, "; ")
  end

  # The SUMMARY line of a tile and the note for the step's `error` column (`nil`: nothing to
  # say). A valid tile is rendered here, unless its PNG is already there.
  defp tile_line(_ctx, _config, {number, {:absent, why}, _spend}) do
    {"- Tile #{number}: not delivered (it #{tile_problem(why)})",
     "tile #{number} not delivered: #{tile_problem(why)}"}
  end

  defp tile_line(ctx, config, {number, {:ok, html_path}, _spend}) do
    png = Path.rootname(html_path) <> ".png"
    files = "`style-tiles/tile-#{number}.html`"

    case render_tile(ctx, config, html_path, png) do
      :ok ->
        {"- Tile #{number}: #{files} (preview `tile-#{number}.png`)", nil}

      {:notes, notes} ->
        {"- Tile #{number}: #{files} (preview `tile-#{number}.png`, captured WITHOUT the web " <>
           "font, no network: the fallback font is shown; open the HTML to see the real one)",
         "font_fallback: tile #{number} #{inspect(notes)}"}

      {:missing, reason} ->
        {"- Tile #{number}: #{files} - PREVIEW NOT CAPTURED (#{inspect(reason)}); open the " <>
           "HTML in a browser", "png_missing: tile #{number} #{inspect(reason)}"}
    end
  end

  defp render_tile(ctx, config, html_path, png) do
    if File.exists?(png) do
      :ok
    else
      default = &Capture.png_with_notes(&1, &2, font_wait_ms: config.font_wait_ms)

      case Keyword.get(ctx.opts, :capture, default).(html_path, png) do
        {:ok, _png} -> :ok
        {:ok, _png, []} -> :ok
        {:ok, _png, notes} -> {:notes, notes}
        {:error, reason} -> {:missing, reason}
      end
    end
  end

  # SUMMARY.md is F's prose; G puts the tiles section at its end, replaced on every G.
  defp write_tiles_footer(ctx, lines) do
    prose =
      case File.read(Path.join(ctx.dir, "SUMMARY.md")) do
        {:ok, text} -> text |> String.split(~r/^## Style tiles\s*$/m) |> hd() |> String.trim()
        {:error, _reason} -> ""
      end

    spent =
      ctx.project
      |> list_steps()
      |> Enum.reduce(Decimal.new(0), &Decimal.add(&2, &1.cost_usd))
      |> Decimal.round(2)

    approve = "mix factory.conceive --approve --project #{ctx.project.name} --tile N"

    footer =
      Enum.join(
        ["## Style tiles"] ++
          Enum.map(lines, &elem(&1, 0)) ++
          [
            "",
            "Approve with `#{approve}`.",
            "Spent on the conception so far: US$ #{spent} (an estimate; the subscription is quota)."
          ],
        "\n"
      )

    write!(ctx, "SUMMARY.md", String.trim_leading(prose <> "\n\n" <> footer) <> "\n")
  end

  @doc """
  One sentence, for a human, saying why step E refused the roadmap - never an Elixir term.

      iex> Factory.Conception.refusal_summary({:milestone_not_executable, "P5", :chaining_forbidden})
      "the roadmap's milestone for P5 chains commands"
  """
  @spec refusal_summary(term()) :: String.t()
  def refusal_summary({:milestone_not_executable, id, why}),
    do: "the roadmap's milestone for #{id} " <> milestone_problem(why)

  def refusal_summary({:planned_tasks_out_of_range, id, count}),
    do: "phase #{id} of the roadmap lists #{count} planned tasks"

  def refusal_summary({:invalid_phase, id, field}),
    do: "phase #{id} of the roadmap has a missing or invalid `#{field}`"

  def refusal_summary({:duplicate_phase, id}), do: "the roadmap has phase #{id} twice"

  def refusal_summary({:invalid_quality, field}),
    do: "the roadmap's quality block has a missing or invalid `#{field}`"

  def refusal_summary(:phase_dependency_cycle), do: "the roadmap's phases form a dependency cycle"

  def refusal_summary(:unknown_dependency),
    do: "a roadmap phase depends on a phase that does not exist"

  def refusal_summary(:phases_missing), do: "the roadmap has no phases"
  def refusal_summary(:response_without_json), do: "the critic's answer carries no roadmap JSON"
  def refusal_summary({:invalid_json, _}), do: "the critic's roadmap JSON does not parse"
  def refusal_summary(_other), do: "the roadmap was refused by the validator"

  defp milestone_problem(:chaining_forbidden), do: "chains commands"
  defp milestone_problem(:quoted_argument), do: "passes a quoted argument"
  defp milestone_problem(:inline_script), do: "runs an inline script"
  defp milestone_problem(:binary_not_allowed), do: "runs a program outside the allowlist"
  defp milestone_problem(:no_command), do: "has no command"
  defp milestone_problem(:git_not_read_only), do: "runs git in a mode that writes"
  defp milestone_problem(:uv_subcommand_not_allowed), do: "runs a uv subcommand that installs"
  defp milestone_problem(_other), do: "is not an executable command"

  # How to fix it, said to the critic.
  defp refusal_fix({:milestone_not_executable, id, why}) do
    script = "`npm run check:#{String.downcase(to_string(id))}`"

    "The milestone of #{id} must be ONE command from the allowlist " <>
      "(#{Enum.join(Allowlist.binaries(), ", ")}), with no `&&`, `|`, `;`, redirects or " <>
      "`$(...)`, no quoted argument and no inline script (`node -e`, `python -c`). " <>
      milestone_fix(why, script)
  end

  defp refusal_fix({:planned_tasks_out_of_range, id, _count}) do
    range = Roadmap.task_range()
    "Phase #{id} must list #{range.first} to #{range.last} planned tasks: split or merge them."
  end

  defp refusal_fix(:phase_dependency_cycle),
    do: "`depends_on` must not form a cycle, and the first phase depends on nothing."

  defp refusal_fix(:unknown_dependency),
    do: "`depends_on` may only list ids of phases declared in the roadmap."

  defp refusal_fix({:invalid_json, _}), do: refusal_fix(:response_without_json)

  defp refusal_fix(reason) when reason in [:response_without_json, :phases_missing],
    do: "End the answer with ONE fenced ```json block holding the full roadmap object."

  defp refusal_fix(_other),
    do: "Answer again with the full corrected roadmap under the roadmap rules above."

  defp milestone_fix(:chaining_forbidden, script),
    do: "Split it, or call one project script entry such as #{script} that runs both."

  defp milestone_fix(:binary_not_allowed, script),
    do: "Call the tool through a project script such as #{script}."

  defp milestone_fix(_why, script),
    do: "Move what it needs into a project script such as #{script} and call that."

  defp previous_error(ctx) do
    case Repo.get_by(Step, project_id: ctx.project.id, key: "E") do
      %Step{status: "failed", error: error} when is_binary(error) ->
        "Your previous answer was REFUSED by the roadmap validator: #{error}\nFix exactly that.\n\n"

      _ ->
        ""
    end
  end

  # The critic answers `## Critique` then `## Revised conception`; the document that survives is
  # the revised one. Without the heading the whole prose is kept (nothing is thrown away).
  defp revised_conception(prose) do
    case Regex.run(~r/^##\s+Revised conception\s*\r?\n(.*)\z/ms, prose) do
      [_, revised] -> String.trim(revised) <> "\n"
      nil -> String.trim(prose) <> "\n"
    end
  end

  # A front that passed is kept in `B-research-<front>.md` and not asked (nor paid) again when
  # a later front fails and step B reruns.
  defp cached_or_researched(ctx, config, front, text) do
    file = "B-research-#{front}.md"

    if File.exists?(Path.join(ctx.dir, file)) do
      {:ok, read!(ctx, file), zero()}
    else
      with {:ok, section, spend} <- research_front(ctx, config, front, text) do
        _ = write!(ctx, file, section)
        {:ok, section, spend}
      end
    end
  end

  defp research_front(ctx, config, front, text) do
    with {:ok, answer, spend} <-
           chat(ctx, config, "researcher", doctrine_prefix(), text, @research_vocabulary) do
      case front_json(answer, front) do
        {:ok, data} -> {:ok, render_front(front, data), spend}
        {:error, reason} -> {:error, reason, %{raw: answer, spend: spend, label: front}}
      end
    end
  end

  defp front_json(answer, front) do
    case Factory.JsonAnswer.decode(answer, "findings") do
      {:ok, %{"findings" => [_ | _]} = data} -> {:ok, data}
      _ -> {:error, {:invalid_research, front}}
    end
  end

  defp render_front(front, data) do
    list = fn key ->
      data |> Map.get(key, []) |> List.wrap() |> Enum.map_join("\n", &"- #{&1}")
    end

    """
    ## Front: #{front}

    #{data["summary"]}

    ### Findings
    #{list.("findings")}

    ### Sources
    #{list.("sources")}

    ### Gaps
    #{list.("gaps")}
    """
    |> String.trim()
  end

  # --- provider -------------------------------------------------------------------------

  defp doctrine_prefix do
    [%Block{text: read_priv("shared.md"), cache_breakpoint: true}]
  end

  # C and D: byte-identical prefix. Anything that differs between them goes in the message.
  defp shared_prefix(ctx) do
    context =
      Enum.join(
        [
          "<request>\n#{String.trim(ctx.request)}\n</request>",
          "<brief>\n#{String.trim(read!(ctx, "A-briefing.md"))}\n</brief>",
          "<research>\n#{String.trim(read!(ctx, "B-research.md"))}\n</research>"
        ],
        "\n\n"
      )

    doctrine_prefix() ++ knowledge_blocks(ctx) ++ [%Block{text: context, cache_breakpoint: true}]
  end

  # The `:conception` entries of `config :factory, :planner_entries` (market-feasibility,
  # user-personas), through the same `Selection.for_role/2` + `knowledge_block/2` the planner
  # uses for `:plan`/`:replan`. Only C and D get them (A, B and F build their own prefix).
  # `opts[:planner_entries]` overrides the config, for tests.
  defp knowledge_blocks(ctx) do
    role_opts = [phase: :conception] ++ Keyword.take(ctx.opts, [:planner_entries, :directory])

    ids = Selection.for_role(:planner, role_opts)

    case PromptDispatch.knowledge_block(ids, Keyword.take(ctx.opts, [:directory])) do
      nil -> []
      block -> [%Block{text: block, cache_breakpoint: false}]
    end
  end

  defp chat(ctx, config, role, prefix, text, vocabulary \\ nil) do
    request = %Request{
      vocabulary: vocabulary,
      model: config.model,
      role: role,
      prefix: prefix,
      messages: [%{role: :user, content: text}],
      tools: role_tools(role),
      max_turns: config.max_turns
    }

    provider_opts =
      ctx.opts
      |> Keyword.take([:needle])
      |> Keyword.merge(root: ctx.project.path, effort: config.effort)
      |> Keyword.merge(config |> Map.take([:timeout, :max_tokens]) |> Map.to_list())

    case Provider.chat(request, provider_opts) do
      {:ok, %{stop_reason: :refusal} = response} ->
        {:error, :refusal, received(response, config.model)}

      {:ok, response} ->
        answer(response, config.model)

      {:error, reason} ->
        {:error, {:provider, reason}}
    end
  end

  defp answer(response, model) do
    text = answer_text(response)

    if String.trim(text) == "" do
      {:error, {:empty_answer, response.stop_reason}, received(response, model)}
    else
      {:ok, text, spend(model, response.usage)}
    end
  end

  defp answer_text(response) do
    response.blocks
    |> Enum.filter(&(&1[:type] == :text))
    |> Enum.map_join("\n", &(&1[:text] || ""))
  end

  # What came back from a call that is about to be refused: the raw text and what it cost.
  defp received(response, model),
    do: %{raw: answer_text(response), spend: spend(model, response.usage)}

  defp role_tools(role) do
    case Catalog.for_role(role) do
      {:ok, tools} -> tools |> Map.keys() |> Enum.sort()
      {:error, _reason} -> []
    end
  end

  # --- cost -----------------------------------------------------------------------------

  defp zero do
    %{input: 0, cache_write: 0, cache_read: 0, output: 0, cost: Decimal.new(0)}
  end

  defp spend(model, usage) do
    cost =
      case Pricing.estimate(model, usage) do
        {:ok, %{total_usd: total}} -> Decimal.from_float(total)
        {:error, :unpriced_model} -> Decimal.new(0)
      end

    %{
      input: usage.input_tokens,
      cache_write: usage.cache_write_tokens,
      cache_read: usage.cache_read_tokens,
      output: usage.output_tokens,
      cost: cost
    }
  end

  defp add(a, b) do
    Map.merge(a, b, fn
      :cost, x, y -> Decimal.add(x, y)
      _key, x, y -> x + y
    end)
  end

  defp output(config, path, spend) do
    %{
      output_path: path,
      model: config.model,
      effort: config.effort,
      input_tokens: spend.input,
      cache_write_tokens: spend.cache_write,
      cache_read_tokens: spend.cache_read,
      output_tokens: spend.output,
      cost_usd: spend.cost
    }
  end

  # --- files ----------------------------------------------------------------------------

  defp write!(ctx, file, content) do
    path = Path.join(ctx.dir, file)
    File.write!(path, content)
    path
  end

  defp read!(ctx, file), do: ctx.dir |> Path.join(file) |> File.read!()

  defp read_priv(file) do
    :factory
    |> Application.app_dir(Path.join(["priv", "doctrine", "conception", file]))
    |> File.read!()
  end

  defp template(name, values) do
    Enum.reduce(values, read_priv(name <> ".md"), fn {key, value}, text ->
      String.replace(text, "{{#{key}}}", value)
    end)
  end
end
