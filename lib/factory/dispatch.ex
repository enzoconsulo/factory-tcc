defmodule Factory.Dispatch do
  @moduledoc """
  Builds an agent's initial message: the four bands of `Factory.Prompt.Prefix`, in the order it
  requires, from a real task and a role. It ties together `Factory.Tools.Catalog` (the role's
  tools), `Factory.Team.Resolution` (the doctrine band), `Factory.Index.CodeMap` (the dense
  index) and the task itself.

  It makes no model request and no network I/O; it only reads the project from disk to build
  the index band, which is local, deterministic and free.

  The caller must preload the task's `:project`, `:specialist`, `:areas` and `:criteria`;
  otherwise assembly raises, on purpose — a partially built prefix is worse than an error.

  The specialist is NOT resolved against the database here: only the preloaded
  `task.specialist` is used. Moving to the latest ACTIVE version (`Factory.Team.resolve/2`) is
  the job of whoever prepares the task for dispatch; an inactive preloaded specialist falls
  back to the generic role and records the defect.

  ## Catalog entries are injected by code, never by the agent's choice

  `Factory.Catalog.Selection` decides WHICH entries go in: `for_project/2` (up to 2, by label
  of the project's `stack`) at the END of the `:doctrine` band, in a `<knowledge>` block -
  stable text per project, which is what the cache reads; `for_task/3` (up to 2 by area
  rules, 5 when the task has a screen area) at the START of the `:task` band, so the cached block is not invalidated. An empty
  stack and no matching area: no block, and the text is byte-for-byte what it was before.
  `opts[:entries]` overrides: `:none` injects nothing, a list of ids injects exactly those.
  Without the option, `config :factory, :dispatch_entries` decides (`:default`, or `:none`
  to run a whole project without the catalog: the OFF arm of the FAB-707.17 experiment).
  For the builder, with the default selection, the `role-builder` entries share the task-level
  ceiling of 2: area entries first, role entries fill what is left (so a task that already
  matches 2 area rules gets none). A screen task's 3 to 5 area entries are never cut by it.
  `entries/2` returns only the ids, for the dispatch record.

  ## The catalog index (FAB-707.18)

  Besides the injected entries, the doctrine band carries a `<catalog-index>` block: id plus one
  line for every active entry, ordered by id (`Factory.Catalog.summaries/1`), BEFORE the
  per-project blocks so the same bytes sit at the head of every prefix. The agent reads an
  entry body on demand with the read-only `catalog(id)` tool (`Factory.Tools.CatalogEntry`).
  `opts[:index]: :none` leaves the block out.

  ## The project profile goes BEFORE the knowledge block (FAB-707.14)

  `Factory.Profile.derive/1` reads, by code and with no model, the real stack, proof command and
  conventions of the task's project (never of this factory), and the block enters as
  `<profile>...</profile>` at the end of the `:doctrine` band, BEFORE `<knowledge>`. A project
  with no marker, `ci.json`, guide or map gets an empty block and nothing is injected.
  `opts[:profile]: :none` disables it. Where the stack entries are resolved,
  `Factory.Profile.Gap.register/2` runs first: a profile label with no active catalog entry
  becomes a `blocked` task, idempotently; a failure to write it is only logged, never stops the
  dispatch. `opts[:gap]: :none` disables it.

  ## The project's DESIGN.md in screen tasks (FAB-707.28)

  When `_management/DESIGN.md` exists (`Factory.Management.Paths.design/0`, read raw), the
  builder and the reviewer of a task whose `areas` hold a screen file (`.tsx`, `.css`, `.html`,
  `.jsx`, `.vue`, `.svelte`: the globs of the `interface` area rule plus the other screen
  extensions) get it in a `<design>` block at the END of the `:doctrine` band, after the
  `<knowledge>` block of the project entries and before anything that changes per task: the
  same bytes in every screen task of the project, so the cache reads it, and inside the prefix
  estimate like every other band. One sentence of use rides with it; the file is cut at 14 400
  bytes with the line `[DESIGN.md truncated]`. The verifier never gets it, and no file means the
  text is byte-for-byte what it was before. `plan_entries/2` records it as the id `"DESIGN.md"`
  under `:design`, so the dispatch row lists it next to the catalog entries (`recorded/1`).
  In a project whose screens were sketched (`_management/SCREENS.md`, FAB-407.32) the sentence of
  use also sends the builder to the sketch of the task's screen. `opts[:design]: :none` disables
  it. `design_block/1` is public so the phase planner
  (`Factory.Planner`) shares the bytes.

  Retrieved project memory (`Factory.Memory.Context`) is appended AFTER the prefix, never
  inside the cached bands. Without retrieved chunks the text is byte-for-byte the prefix;
  `memory: false` disables retrieval entirely.
  """

  require Logger

  alias Factory.Catalog.Levers
  alias Factory.Catalog.Selection
  alias Factory.Conception
  alias Factory.Index.CodeMap
  alias Factory.Management.Paths
  alias Factory.Memory.Context
  alias Factory.Profile
  alias Factory.Profile.Gap
  alias Factory.Prompt.Prefix
  alias Factory.Tasks.Task
  alias Factory.Team.Resolution
  alias Factory.Tools.Catalog

  @default_model "sonnet-5"
  @task_limit 2

  @design_id "DESIGN.md"
  @design_limit 14_400
  @design_roles [:builder, :reviewer]

  @doc """
  Builds the prefix ready for `Factory.Agents.State.new/1`.

  `role` is a `Factory.Tools.Catalog` role (`:builder`, `:verifier`, `:reviewer`, `:planner`,
  ...). `role_text` is the role's fixed doctrine, passed in so this stays testable.

  Options: `:model` (default `"#{@default_model}"`, only relevant to the prefix's minimum
  cacheable warning), `:memory` (default `true`), `:profile` and `:gap` (`:none` disables). An unknown role returns
  `{:error, :unknown_role}`, never silently empty tools.
  """
  @spec build(Task.t(), atom(), String.t(), keyword()) ::
          {:ok, Prefix.t()} | {:error, :unknown_role}
  def build(%Task{} = task, role, role_text, opts \\ []) when is_atom(role) do
    case Catalog.for_role(Atom.to_string(role)) do
      {:error, reason} ->
        {:error, reason}

      {:ok, tools} ->
        model = Keyword.get(opts, :model, @default_model)

        planned =
          Keyword.get_lazy(opts, :planned, fn ->
            plan_entries(task, Keyword.put(opts, :role, role))
          end)

        %{project: project_ids, task: task_ids} = planned

        design_ids =
          Map.get_lazy(planned, :design, fn ->
            design_ids(task, Keyword.put(opts, :role, role))
          end)

        prefix =
          Prefix.build(model,
            tools: tools,
            doctrine:
              task
              |> doctrine(role, role_text, project_ids, opts)
              |> append_block(design_for(task, design_ids)),
            index: index(task),
            # The catalog index varies with the injected entries, so it rides AFTER the code
            # map (which is the biggest block): before it, it would turn the map into a cache
            # write on every task with different areas.
            task:
              task_band(task)
              |> catalog_index_before(project_ids ++ task_ids, opts)
              |> knowledge_before(task_ids, opts)
          )

        {:ok, with_memory(prefix, task, opts)}
    end
  end

  @doc """
  The text of the `:doctrine` band of a built prefix, or `nil` when it has none. It is the part
  that is the same bytes for every task of the same project, role and specialist, which is what
  a provider that keeps a system prompt can cache apart from the task.
  """
  @spec doctrine_text(Prefix.t()) :: String.t() | nil
  def doctrine_text(%{blocks: blocks}) do
    case for(%{kind: :doctrine, text: text} <- blocks, do: text) do
      [] -> nil
      texts -> Enum.join(texts, "\n\n")
    end
  end

  @doc """
  `message` without the `doctrine` band it carries, joints included: `{:ok, rest}`, or `:error`
  when the band is not in the message exactly once (the caller then sends the whole message and
  nothing is lost).
  """
  @spec without_doctrine(String.t(), String.t() | nil) :: {:ok, String.t()} | :error
  def without_doctrine(message, doctrine) when is_binary(message) and is_binary(doctrine) do
    with true <- doctrine != "",
         [_found] <- :binary.matches(message, doctrine),
         joint = doctrine <> "\n\n",
         {:ok, rest} <- remove_once(message, joint, doctrine) do
      {:ok, rest}
    else
      _ -> :error
    end
  end

  def without_doctrine(_message, _doctrine), do: :error

  # The band followed by its joint when something follows it; alone when it ends the message
  # (then the joint BEFORE it goes too).
  defp remove_once(message, joint, doctrine) do
    cond do
      String.contains?(message, joint) ->
        {:ok, String.replace(message, joint, "", global: false)}

      String.ends_with?(message, "\n\n" <> doctrine) ->
        {:ok, String.replace_suffix(message, "\n\n" <> doctrine, "")}

      true ->
        {:ok, String.replace(message, doctrine, "", global: false)}
    end
  end

  @doc """
  The ids of the catalog entries `build/4` injects for this `task`, without assembling the
  prefix. Same semantics as `opts[:entries]` in the moduledoc. `opts[:role]` is the dispatch's
  role: only `:builder` adds the `role-builder` entries.
  """
  @spec entries(Task.t(), keyword()) :: [String.t()]
  def entries(%Task{} = task, opts \\ []) do
    task |> plan_entries(opts) |> recorded()
  end

  @doc """
  What a dispatch records as injected, from `plan_entries/2`: the catalog ids of both bands,
  then `"DESIGN.md"` when the project's design contract went in. A plan without `:design` (built
  before FAB-707.28) records only the catalog ids.
  """
  @spec recorded(map()) :: [String.t()]
  def recorded(%{project: project_ids, task: task_ids} = planned),
    do: project_ids ++ task_ids ++ Map.get(planned, :design, [])

  @doc """
  The ids `build/4` injects, split by band (`project` rides in the doctrine, `task` in the task
  band; `design` is `["DESIGN.md"]` when the project's design contract goes in, else `[]`).
  Computed ONCE per dispatch: hand the result to `build/4` as `opts[:planned]` and keep
  `project ++ task` for what the dispatch records, so what is recorded is what was injected and
  the catalog selection (and its gap registration) does not run again.
  """
  @spec plan_entries(Task.t(), keyword()) :: %{
          project: [String.t()],
          task: [String.t()],
          design: [String.t()]
        }
  def plan_entries(%Task{} = task, opts \\ []) do
    # The project's surface decides what a screen file is (FAB-707.37): read once per dispatch.
    opts = Keyword.put_new_lazy(opts, :surface, fn -> Conception.surface(task.project) end)
    project_ids = project_ids(task, opts)

    %{
      project: project_ids,
      task: task_ids(task, project_ids, opts),
      design: design_ids(task, opts)
    }
  end

  # The design contract goes to the builder and the reviewer of a screen task, when the file
  # exists. `opts[:role]` is the dispatch's role; `opts[:design]: :none` disables it.
  defp design_ids(task, opts) do
    if Keyword.get(opts, :design, :default) != :none and
         Keyword.get(opts, :role) in @design_roles and screen_task?(task, opts) and
         File.regular?(Path.join(task.project.path, Paths.design())) do
      [@design_id]
    else
      []
    end
  end

  # A screen file is what `Selection.screen_path?/2` says, on the project's surface: one
  # definition for the ceiling, this injection and the interface gate.
  defp screen_task?(task, opts) do
    surface = Keyword.get_lazy(opts, :surface, fn -> Conception.surface(task.project) end)
    Enum.any?(task.areas, &Selection.screen_path?(&1.path, surface))
  end

  defp design_for(_task, []), do: nil
  defp design_for(task, [@design_id]), do: design_block(task.project.path)

  @doc """
  The `<design>` block of the project at `root`, or `nil` when `_management/DESIGN.md` does not
  exist or is blank: one sentence of use, then the file read raw and cut at 14 400 bytes (on a
  character boundary) with the line `[DESIGN.md truncated]`. Same file, same bytes.
  """
  @spec design_block(Path.t()) :: String.t() | nil
  def design_block(root) do
    with {:ok, text} <- File.read(Path.join(root, Paths.design())),
         true <- String.trim(text) != "" do
      Enum.join(
        [
          "<design>",
          "The project's approved design contract (`#{Paths.design()}`). Tokens, typography, " <>
            "radius, spacing and components come from it; a color or font outside it is a " <>
            "deviation and needs a reason in your report." <>
            final_screen_note(root) <> screens_note(root),
          "",
          text |> cut_design() |> String.trim_trailing(),
          "</design>"
        ],
        "\n"
      )
    else
      _ -> nil
    end
  end

  @final_screen "_management/conception/style-tiles/final.html"

  defp final_screen_note(root) do
    if File.exists?(Path.join(root, @final_screen)),
      do:
        " The final screen this contract was written from is `#{@final_screen}`: read it for " <>
          "the exact layout, icons and CSS, and port it to the stack instead of redrawing it.",
      else: ""
  end

  # FAB-707.39: the same sentence in every screen task, so the block stays the same bytes.
  defp screens_note(root) do
    if File.exists?(Path.join(root, Paths.screens())),
      do:
        " Every screen of the product is already drawn (`#{Paths.screens()}` lists them): open " <>
          "the sketch of YOUR task's screen, `_management/conception/screens/<id>.html`, before " <>
          "writing it, and port its layout, components, depth, states and motion. A screen that " <>
          "drops a region or a control of its sketch (a column, the summary beside the list, a " <>
          "stepper turned into a number box, one drawing for every product) does not conform: " <>
          "the reviewer refuses it unless the report gives the reason.",
      else: ""
  end

  defp cut_design(text) when byte_size(text) <= @design_limit, do: text

  defp cut_design(text),
    do: valid_prefix(binary_part(text, 0, @design_limit)) <> "\n[DESIGN.md truncated]"

  # A cut in the middle of a multi-byte character leaves at most 3 stray bytes at the end.
  defp valid_prefix(bytes) do
    if String.valid?(bytes),
      do: bytes,
      else: valid_prefix(binary_part(bytes, 0, byte_size(bytes) - 1))
  end

  # `opts[:entries]` wins; without it the `:dispatch_entries` config decides (default `:default`).
  # The experiment arms (FAB-707.17) set it to `:none` to run a project without the catalog.
  defp entries_mode(opts) do
    Keyword.get_lazy(opts, :entries, fn ->
      Application.get_env(:factory, :dispatch_entries, :default)
    end)
  end

  defp project_ids(task, opts) do
    case entries_mode(opts) do
      :none ->
        []

      ids when is_list(ids) ->
        ids

      :default ->
        register_gap(task.project, opts)
        Selection.for_project(task.project.stack || [], opts)
    end
  end

  defp register_gap(project, opts) do
    if Keyword.get(opts, :gap, :default) != :none, do: Gap.register(project, opts)
  rescue
    error -> Logger.warning("Dispatch: failed to register a catalog gap: #{inspect(error)}")
  end

  defp task_ids(task, project_ids, opts) do
    case entries_mode(opts) do
      :default -> task_level_ids(task, project_ids, opts)
      _other -> []
    end
  end

  # Task level, ceiling of 2: the area entries come first and the `role-builder` entries only
  # fill the vacancies, never duplicating an id already chosen. A screen task may bring up to 5
  # area entries (`for_task/3`'s own ceiling): those are kept whole, and roles get no vacancy.
  # Only the builder gets role entries; verifier, reviewer and the rest do not.
  defp task_level_ids(task, project_ids, opts) do
    by_area = Selection.for_task(task.areas, project_ids, opts)

    if Keyword.get(opts, :role) == :builder do
      by_role =
        :builder
        |> Selection.for_role(Keyword.take(opts, [:directory]))
        |> Enum.reject(&(&1 in project_ids or &1 in by_area))

      Enum.take(by_area ++ by_role, max(@task_limit, length(by_area)))
    else
      by_area
    end
  end

  @doc """
  The `<knowledge>` block for `ids` (bodies of the existing entries), or `nil` when there is
  nothing to inject. Public so the planner, which builds its own prefix, shares the format.
  """
  @spec knowledge_block([String.t()], keyword()) :: String.t() | nil
  def knowledge_block([], _opts), do: nil

  def knowledge_block(ids, opts) do
    body =
      ids
      |> Enum.map(&Factory.Catalog.get(&1, opts))
      |> Enum.reject(&is_nil/1)
      |> Enum.map_join("\n\n", &"<entry id=\"#{&1.id}\">\n#{&1.body}\n</entry>")

    if body == "", do: nil, else: "<knowledge>\n#{body}\n</knowledge>"
  end

  defp knowledge_before(band, ids, opts) do
    case knowledge_block(ids, opts) do
      nil -> band
      block -> block <> "\n\n" <> band
    end
  end

  defp doctrine(task, role, role_text, project_ids, opts) do
    reference = task.specialist && task.specialist.identifier
    active = List.wrap(task.specialist)

    role
    |> Resolution.resolve(reference, active)
    |> Resolution.doctrine(role_text)
    |> append_block(profile_block(task, opts))
    |> append_block(knowledge_block(project_ids, opts))
  end

  defp catalog_index_before(band, injected, opts) do
    case index_block(injected, opts) do
      nil -> band
      block -> block <> "

" <> band
    end
  end

  # The catalog index: one line per active entry, ordered by id, identical bytes for the same
  # catalog directory and the same injected set. It goes in the task band, after the code map
  # (`catalog_index_before/3`). `opts[:index]: :none` disables it.
  defp index_block(injected, opts) do
    with :default <- Keyword.get(opts, :index, :default),
         [_ | _] = summaries <- Factory.Catalog.summaries(opts) do
      if Levers.on?(:l1, opts),
        do: trigger_index(summaries, injected),
        else: plain_index(summaries)
    else
      _ -> nil
    end
  end

  # Lever L1 (FAB-707.23): the index as a trigger. Only the entries NOT injected in this
  # dispatch (the body of the others is already in the prompt), each line saying WHEN to call
  # the tool. Same injected set, same bytes. Every entry injected: no block at all.
  defp trigger_index(summaries, injected) do
    case Enum.reject(summaries, fn {id, _} -> id in injected end) do
      [] ->
        nil

      pending ->
        lines =
          Enum.map(pending, fn {id, summary} ->
            "- `#{id}` — Use when working on #{summary}"
          end)

        header =
          "Specialist notes NOT in this prompt. When the task or a file you are about to " <>
            "change matches a line below, call the `catalog` tool with its id BEFORE changing " <>
            "anything and follow what it returns."

        Enum.join(["<catalog-index>", header] ++ lines ++ ["</catalog-index>"], "\n")
    end
  end

  defp plain_index(summaries) do
    lines = Enum.map(summaries, fn {id, summary} -> "- `#{id}`: #{summary}" end)

    header =
      "Specialist notes you can read on demand: call the `catalog` tool with an id to get " <>
        "the entry body. Entries already injected into this prompt need not be requested. " <>
        "Request one only when the task needs it."

    Enum.join(["<catalog-index>", header] ++ lines ++ ["</catalog-index>"], "\n")
  end

  defp profile_block(task, opts) do
    if Keyword.get(opts, :profile, :default) == :none do
      nil
    else
      case Profile.derive(task.project.path) do
        %{block: ""} -> nil
        %{block: block} -> "<profile>
#{block}
</profile>"
      end
    end
  end

  defp append_block(text, nil), do: text
  defp append_block(text, block), do: text <> "\n\n" <> block

  defp index(task) do
    [root: task.project.path]
    |> CodeMap.extract()
    |> CodeMap.render(
      root: task.project.path,
      budget: CodeMap.default_budget(),
      focus: Enum.map(task.areas, & &1.path)
    )
  end

  defp with_memory(prefix, task, opts) do
    if Keyword.get(opts, :memory, true) do
      %{prefix | text: Context.append(prefix, memory_block(task))}
    else
      prefix
    end
  end

  @doc """
  The retrieved-memory block of `task` (or `nil`), built once per task and attempt
  (`Factory.Memory.Context.memoized/4`). The verifier's message adds it only when an agent
  actually runs, so a gate the machine decides alone never searches.
  """
  @spec memory_block(Task.t()) :: String.t() | nil
  def memory_block(%Task{} = task) do
    term = search_term(task)

    Context.memoized(task.id, task.attempts, term, fn ->
      Context.build(task.project_id, term)
    end)
  end

  defp search_term(task) do
    [task.title, task.goal]
    |> Enum.map(&text/1)
    |> Enum.reject(&(&1 == ""))
    |> Enum.join(" ")
  end

  defp task_band(task) do
    [
      "#{task.code}: #{task.title}",
      "",
      "## Goal",
      text(task.goal),
      "",
      "## Context",
      text(task.context),
      "",
      "## Areas",
      areas(task.areas),
      "",
      "## Acceptance criteria",
      criteria(task.criteria)
    ]
    |> Enum.join("\n")
  end

  defp areas([]), do: "_none declared._"

  defp areas(areas) do
    areas
    |> Enum.map(& &1.path)
    |> Enum.sort()
    |> Enum.map_join("\n", &"- #{&1}")
  end

  defp criteria([]), do: "_none declared._"

  defp criteria(criteria) do
    criteria
    |> Enum.sort_by(& &1.id)
    |> Enum.map_join("\n", &criterion/1)
  end

  defp criterion(%{command: nil} = criterion), do: "- [ ] #{criterion.text}"

  defp criterion(criterion) do
    "- [ ] #{criterion.text}\n      `verify: #{criterion.command}`"
  end

  defp text(nil), do: ""
  defp text(value), do: String.trim(value)
end
