defmodule Factory.Conception do
  @moduledoc """
  The conception flow (FAB-407.4, part 1): what runs BEFORE the task plan of a new project.

      A briefing   (Sonnet)  objective, audience, platform, constraints; asks nothing - every gap
                             becomes a registered assumption
      B research   (Sonnet + web)  three fronts IN SEQUENCE: market, platform, visual references
      C conception (Opus)    `CONCEPCAO.md` + the roadmap JSON of the WHOLE project
      D critic     (Opus)    tries to bring scope, premises and schedule down; one correction
      E validation (code)    `Factory.Conception.Roadmap`; invalid roadmap is refused unwritten
      F summary    (part 2)  registered as pending, executed by nobody here (extension point)

  C and D share the SAME request prefix (doctrine + request + brief + research), on the same
  model and role, back to back: D reads the prefix from the cache C wrote. Only the message
  differs.

  ## Files and database

  Each step writes its output under `<project>/_management/conception/` and a row in
  `conception_steps` (status, model, effort, tokens, cost). A rerun skips every step already
  `done` and resumes at the first one that is not - a quota wall or a provider error in the
  middle costs only the step that was in flight. If E refuses the roadmap, D goes back to
  pending and its next run receives the refusal.

  ## The gate

  When E passes, `projects.conception_state` becomes `"awaiting_approval"`. Nothing plans a
  task until `approve/1` moves it to `"approved"`: `Factory.Planner.plan/3` and the autopilot
  ask `ensure_plannable/1`. A project with no conception (`nil`) is unaffected.

  ## Configuration

  `config :factory, :conception` maps `:briefing | :research | :concept | :critic` to
  `%{model:, effort:, max_turns:}`; `step_config/1` reads it. Opus only in `:concept` and
  `:critic`. `effort` is recorded on the step and passed to the provider as an option.

  Running against the real `claude` CLI consumes subscription quota. Tests use
  `Factory.Provider.Fake`.
  """

  import Ecto.Query, only: [from: 2]

  alias Factory.Conception.Roadmap
  alias Factory.Conception.Step
  alias Factory.Cost.Pricing
  alias Factory.Projects.Project
  alias Factory.Provider
  alias Factory.Provider.Block
  alias Factory.Provider.Request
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
    {"F", :summary, "summary"}
  ]

  @fronts [
    {"market",
     "Market and competitors: who already solves this, how they are priced, what users complain about, where the gap is."},
    {"platform",
     "Platform and technique: the realistic way to build this on the chosen platform, the libraries and services that exist for it, limits and costs."},
    {"visual",
     "Visual references: products and design systems in this space, their layout, typography and colour conventions, what to imitate and what to avoid."}
  ]

  @defaults %{
    briefing: %{model: "sonnet-5", effort: "low", max_turns: 6},
    research: %{model: "sonnet-5", effort: "medium", max_turns: 15},
    concept: %{model: "opus-5", effort: "high", max_turns: 10},
    critic: %{model: "opus-5", effort: "high", max_turns: 10}
  }

  # Research is the only step with the web. The names are the catalogue's; the CLI adapter owns
  # their translation (`web_search`/`web_fetch` are in its vocabulary only, not in the role
  # catalogue, so the model-endpoint tool loop never sees them).
  @research_vocabulary ~w[read list search web_search web_fetch]

  @blocking_states ~w[in_progress awaiting_approval]
  @dir ["_management", "conception"]

  @doc "The ordered steps as `{key, atom, name}`."
  @spec steps() :: [{String.t(), atom(), String.t()}]
  def steps, do: @steps

  @doc "Model, effort and turn cap of an agent step (`:briefing`, `:research`, `:concept`, `:critic`)."
  @spec step_config(atom()) :: %{model: String.t(), effort: String.t(), max_turns: pos_integer()}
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
  """
  @spec approve(Project.t() | String.t()) :: {:ok, Project.t()} | {:error, term()}
  def approve(name) when is_binary(name) do
    case Repo.get_by(Project, name: name) do
      nil -> {:error, :project_not_found}
      project -> approve(project)
    end
  end

  def approve(%Project{} = project) do
    case Repo.get!(Project, project.id) do
      %Project{conception_state: "awaiting_approval"} = fresh -> set_state(fresh, "approved")
      %Project{conception_state: state} -> {:error, {:not_awaiting_approval, state}}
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
  `Factory.Provider.Fake` needle, required in tests). A project that was approved, or that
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

      case run_steps(ctx) do
        :ok ->
          {:ok, project} = set_state(project, "awaiting_approval")
          {:ok, %{project: project, state: project.conception_state, steps: list_steps(project)}}

        {:error, _reason} = error ->
          error
      end
    end
  end

  defp guard(%Project{conception_state: "approved"}), do: {:error, :already_approved}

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
      case step_row(ctx.project, key, name) do
        %Step{status: "done"} -> {:cont, :ok}
        %Step{} = row -> execute(ctx, row, atom)
      end
    end)
  end

  defp step_row(project, key, name) do
    Repo.get_by(Step, project_id: project.id, key: key) ||
      Repo.insert!(Step.changeset(%Step{}, %{project_id: project.id, key: key, name: name}))
  end

  # F is the extension point of part 2: registered, never executed here.
  defp execute(_ctx, %Step{key: "F"}, :summary), do: {:cont, :ok}

  defp execute(ctx, %Step{key: key} = row, atom) do
    case perform(atom, ctx) do
      {:ok, result} ->
        save(
          row,
          Map.merge(%{status: "done", error: nil, finished_at: DateTime.utc_now()}, result)
        )

        {:cont, :ok}

      {:error, reason} ->
        failure(ctx, row, atom, reason)
        {:halt, {:error, {key, reason}}}
    end
  end

  # A refused roadmap sends D back to pending: its next run receives the refusal text.
  defp failure(ctx, row, atom, reason) do
    save(row, %{status: "failed", error: inspect(reason)})

    if atom == :validation do
      d = step_row(ctx.project, "D", "critic")
      save(d, %{status: "pending"})
    end
  end

  defp save(row, attrs), do: row |> Step.changeset(attrs) |> Repo.update!()

  # --- the steps ------------------------------------------------------------------------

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

    @fronts
    |> Enum.reduce_while({:ok, [], zero()}, fn {front, focus}, {:ok, sections, spent} ->
      text =
        template("research", %{
          "front" => front,
          "focus" => focus,
          "request" => ctx.request,
          "briefing" => briefing
        })

      case research_front(ctx, config, front, text) do
        {:ok, section, spend} -> {:cont, {:ok, [section | sections], add(spent, spend)}}
        {:error, _reason} = error -> {:halt, error}
      end
    end)
    |> case do
      {:ok, sections, spend} ->
        path = write!(ctx, "B-research.md", sections |> Enum.reverse() |> Enum.join("\n\n"))
        {:ok, output(config, path, spend)}

      error ->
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
      path = write!(ctx, "roadmap.json", Jason.encode!(roadmap, pretty: true))
      {:ok, %{output_path: path, model: "code", effort: nil}}
    end
  end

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

  defp research_front(ctx, config, front, text) do
    with {:ok, answer, spend} <-
           chat(ctx, config, "researcher", doctrine_prefix(), text, @research_vocabulary),
         {:ok, data} <- front_json(answer, front) do
      {:ok, render_front(front, data), spend}
    end
  end

  defp front_json(answer, front) do
    with [_ | _] = blocks <- Regex.scan(~r/```[a-zA-Z]*[ \t]*\r?\n(.*?)\s*```/s, answer),
         [_, body] <- List.last(blocks),
         {:ok, %{"findings" => [_ | _]} = data} <- Jason.decode(body) do
      {:ok, data}
    else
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

    doctrine_prefix() ++ [%Block{text: context, cache_breakpoint: true}]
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

    case Provider.chat(request, provider_opts) do
      {:ok, %{stop_reason: :refusal}} -> {:error, :refusal}
      {:ok, response} -> answer(response, config.model)
      {:error, reason} -> {:error, {:provider, reason}}
    end
  end

  defp answer(response, model) do
    text =
      response.blocks
      |> Enum.filter(&(&1[:type] == :text))
      |> Enum.map_join("\n", &(&1[:text] || ""))

    if String.trim(text) == "" do
      {:error, {:empty_answer, response.stop_reason}}
    else
      {:ok, text, spend(model, response.usage)}
    end
  end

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
