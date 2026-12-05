defmodule Factory.SimulatedUsers do
  @moduledoc """
  Simulated users at a phase milestone (FAB-705.4): AFTER the milestone of a phase is approved,
  personas drive the running app through a real browser and what they trip on becomes corrective
  tasks. Evidence, never a gate: the closing only ENQUEUES the run (`maybe_enqueue/3`, called
  from the `:passed` branch of `Factory.Conception.Phases`) and goes on planning.

  Config, `config :factory, :simulated_users` over the defaults. Two keys turn things on:

    * `script` (on by default, free: no model): the plan of every phase with a page, or with a
      terminal screen when the factory runs on Windows (FAB-705.9), carries the usage task that
      writes `tasks.json` (`required_in_plan?/3`, `planning_brief/3`), and the surface's driver
      is installed (`driver.mjs` for a page, `terminal.py` for a console); its replay runs in
      that task's verifier and at every milestone (`Factory.Conception.Phases`): a page entry
      with a `serve` stage, a terminal entry with or without one.
    * `enabled` (off by default: each milestone costs an estimated US$ 4-10): the personas run
      after an approved milestone (`maybe_enqueue/3`); it also plans the usage task.

    * `window_hours` (`[]` by default: never): the approved hours of the real-window replay
      (`window.py`, FAB-705.10), local `YYYY-MM-DDTHH:MM/YYYY-MM-DDTHH:MM` texts. Inside them,
      on Windows, the milestone repeats the terminal entries in a real console window too
      (`window_hours_now/1`); it takes the keyboard, behind the driver's own warning.

  The personas' knobs: `at` (`[:first, :last]`: which phases of the roadmap), `personas`,
  `tasks_per_persona`, `usability_model`, `scale_models`, `sessions_per_variant`, `max_steps`,
  `max_tokens_per_persona`.

  The project declares what to try in `_management/simulated_users/tasks.json`, a list (or
  `%{"tasks" => list, "product" => prose, "base_url" => url}`) of

      {"id": "T1", "goal": "...", "start_path": "/", "success": {"role": "heading", "name": "Done"},
       "reference": [{"kind": "click", "role": "button", "name": "Start"}, ...]}

  `run/3`, inside the running app (`Factory.Milestone.Server.with_server/3`):

    1. the reference path of each task runs through the same browser: `ideal_steps` is its
       length; a task without a reference, or whose reference does not reach its success, is
       left out with a note;
    2. layer (a): `personas` profiles from a recorded seed (`:erlang.phash2({project.id,
       phase.version})`), one persona and one usability session each
       (`Factory.SimulatedUsers.Session`);
    3. layer (b), only with `_management/simulated_users/variants.json` (two variants): the
       scale sessions (`Factory.SimulatedUsers.Scale`) in each of `scale_models`, the SAME
       profiles in both variants, ranked by `Factory.SimulatedUsers.Ab`.

  Then the report goes to `_management/evidence/simulated-users-<phase>-<date>.md` (atomic
  write), each corrective of `Factory.SimulatedUsers.Rules.decide/1` becomes a `:ready`, `:high`
  task over the areas of the phase's tasks whose criterion replays the reference path
  (`node _management/simulated_users/driver.mjs replay <id>`, no model), and the spend goes to
  `Factory.Projects.PlanningRun`, one row per layer. The phase is already done: the correctives
  are not milestone rows of it.

  A run that cannot happen (no `serve` stage, the app does not start, no browser, no task with
  a working reference) writes a report that says so and why, creates no task and spends nothing.
  """

  require Logger

  import Ecto.Query, only: [from: 2]

  alias Factory.Conception.Roadmap
  alias Factory.Cost.Usage, as: CostUsage
  alias Factory.Milestone.Server
  alias Factory.Projects.Milestone
  alias Factory.Projects.Phase
  alias Factory.Projects.PlanningRun
  alias Factory.Projects.Project
  alias Factory.Provider.Usage
  alias Factory.Repo
  alias Factory.SimulatedUsers.Ab
  alias Factory.SimulatedUsers.Browser.Playwright
  alias Factory.SimulatedUsers.Persona
  alias Factory.SimulatedUsers.Profile
  alias Factory.SimulatedUsers.Report
  alias Factory.SimulatedUsers.Rules
  alias Factory.SimulatedUsers.Scale
  alias Factory.SimulatedUsers.Session
  alias Factory.SimulatedUsers.Worker
  alias Factory.Tasks.Area
  alias Factory.Tasks.Criterion
  alias Factory.Tasks.Task

  @defaults %{
    script: true,
    enabled: false,
    window_hours: [],
    at: [:first, :last],
    personas: 6,
    tasks_per_persona: 5,
    usability_model: "sonnet-5",
    scale_models: ["haiku-4.5"],
    sessions_per_variant: 40,
    max_steps: 25,
    max_tokens_per_persona: 200_000
  }

  @dir ["_management", "simulated_users"]
  # The replay driver of each kind of entry, by the program it drives (FAB-705.9).
  @drivers %{page: "driver.mjs", terminal: "terminal.py", window: "window.py"}
  # The slack `window_hours_now/1` asks of an approved span: the warning and the keys fit in it.
  @window_slack_s 300

  @typedoc "What `run/3` did: `status`, the report's `path`, the corrective `tasks`, `reason`."
  @type result :: %{
          status: :ran | :not_run,
          path: Path.t(),
          tasks: [Task.t()],
          reason: term()
        }

  @doc "The config: `config :factory, :simulated_users` over the defaults."
  @spec config() :: map()
  def config,
    do: Map.merge(@defaults, Map.new(Application.get_env(:factory, :simulated_users, %{})))

  @doc "Whether the simulated users are on."
  @spec enabled?() :: boolean()
  def enabled?, do: config().enabled == true

  @doc "The directory of the simulated users inside the project."
  @spec directory(Project.t()) :: Path.t()
  def directory(%Project{path: path}), do: Path.join([path | @dir])

  @typedoc """
  Which driver replays an entry: a page in the browser, a program in a pseudoconsole, or (the
  milestone only, FAB-705.10) a program in a real console window.
  """
  @type driver :: :page | :terminal | :window

  @doc """
  The criterion command that replays the reference path of the simulated task `id` with
  `driver` (FAB-705.9): the browser's for a page, the pseudoconsole's for a terminal program.

  ## Examples

      iex> Factory.SimulatedUsers.replay_command("T1")
      "node _management/simulated_users/driver.mjs replay T1"

      iex> Factory.SimulatedUsers.replay_command("T1", :terminal)
      "uv run --script _management/simulated_users/terminal.py replay T1"

      iex> Factory.SimulatedUsers.replay_command(["T1", "T2"], :window)
      "uv run --script _management/simulated_users/window.py replay T1 T2"
  """
  @spec replay_command(String.t() | [String.t()], driver()) :: String.t()
  def replay_command(id, driver \\ :page)

  def replay_command(id, :page), do: "node " <> driver_path(:page) <> " replay #{id}"

  def replay_command(ids, driver),
    do: "uv run --script " <> driver_path(driver) <> " replay #{Enum.join(List.wrap(ids), " ")}"

  @doc """
  The id of a replay criterion command of either driver, the inverse of `replay_command/2`
  (exact match, one id without spaces); `:error` for any other command.

  ## Examples

      iex> Factory.SimulatedUsers.replay_id("node _management/simulated_users/driver.mjs replay P1-U1")
      {:ok, "P1-U1"}

      iex> Factory.SimulatedUsers.replay_id("node x.mjs replay P1-U1")
      :error
  """
  @spec replay_id(String.t()) :: {:ok, String.t()} | :error
  def replay_id(command) do
    case parse_replay(command) do
      {driver, [id]} when driver != :window -> {:ok, id}
      _other -> :error
    end
  end

  @doc """
  The driver of a replay criterion command (`replay_command/2`: one id, or one or more for the
  real window), `nil` for any other.
  """
  @spec replay_driver(String.t()) :: driver() | nil
  def replay_driver(command) do
    case parse_replay(command) do
      {driver, _ids} -> driver
      nil -> nil
    end
  end

  @doc """
  Whether a criterion command proves itself only with the app up: the page replay does (it
  drives the running app's URL); the terminal and the real-window replays launch their program.
  """
  @spec replay_needs_app?(String.t()) :: boolean()
  def replay_needs_app?(command), do: replay_driver(command) == :page

  @doc "The driver that replays the entries of a roadmap `surface` (`Roadmap.surface/1`)."
  @spec driver(atom()) :: driver()
  def driver(:terminal), do: :terminal
  def driver(_surface), do: :page

  defp parse_replay(command) when is_binary(command) do
    Enum.find_value(Map.keys(@drivers), fn driver ->
      prefix = replay_command("", driver)

      with true <- String.starts_with?(command, prefix),
           rest = String.replace_prefix(command, prefix, ""),
           true <- rest =~ ids_pattern(driver) do
        {driver, String.split(rest, " ")}
      else
        _other -> nil
      end
    end)
  end

  defp parse_replay(_command), do: nil

  # One id, or (the real window) one or more separated by single spaces.
  defp ids_pattern(:window), do: ~r/^\S+( \S+)*$/
  defp ids_pattern(_driver), do: ~r/^\S+$/

  defp driver_path(driver), do: Path.join(@dir ++ [Map.fetch!(@drivers, driver)])

  @doc """
  The approved hours of the real-window replay (`window_hours`, joined by commas: the text
  `window.py` reads in `FACTORY_WINDOW_HOURS`) when one span holds `now` with 5 minutes or more
  to spare; `nil` otherwise, and always with `window_hours: []` (FAB-705.10). Local time.
  """
  @spec window_hours_now(NaiveDateTime.t()) :: String.t() | nil
  def window_hours_now(now \\ NaiveDateTime.local_now()) do
    hours = List.wrap(config().window_hours)
    if Enum.any?(hours, &holds?(&1, now)), do: Enum.join(hours, ",")
  end

  defp holds?(span, now) do
    with [from, to] <- String.split(to_string(span), "/"),
         {:ok, from} <- NaiveDateTime.from_iso8601(from <> ":00"),
         {:ok, to} <- NaiveDateTime.from_iso8601(to <> ":00") do
      NaiveDateTime.compare(from, now) != :gt and
        NaiveDateTime.compare(NaiveDateTime.add(now, @window_slack_s), to) != :gt
    else
      _illegible -> false
    end
  end

  @doc """
  Whether the plan of the roadmap phase `entry` must carry the task that writes its usage tasks
  (FAB-705.4, FAB-705.8, FAB-705.9): the usage script or the personas are on (`script`,
  `enabled`), the phase has a screen (`"interface": true`) and a driver replays it: `roadmap`
  captures it by URL (`quality.screens` not `"stage"`: the browser driver), or its surface is
  `terminal` and the factory runs on Windows (`os_type`, `:os.type/0`: the pseudoconsole
  driver). A phone or desktop `stage` screen has no driver.
  """
  @spec required_in_plan?(map(), map(), {atom(), atom()}) :: boolean()
  def required_in_plan?(roadmap, entry, os_type \\ :os.type())

  def required_in_plan?(roadmap, entry, os_type) when is_map(roadmap) and is_map(entry) do
    cfg = config()
    terminal? = Roadmap.surface(roadmap) == :terminal

    replayed? =
      if terminal?,
        do: match?({:win32, _}, os_type),
        else: get_in(roadmap, ["quality", "screens"]) != "stage"

    (cfg.script == true or cfg.enabled == true) and entry["interface"] == true and replayed?
  end

  def required_in_plan?(_roadmap, _entry, _os_type), do: false

  @doc """
  The body of the `<usage-tasks>` section of the request of an interface phase plan
  (`version`, wrapped by `Factory.Conception.Phases`): the task
  that writes 3 to 5 simulated tasks to `tasks.json`, each `goal` from one of the roadmap's
  `flows` (`quality.flows`), each proved by its replay criterion: with the app up for a page,
  in a pseudoconsole for a terminal program (`driver`, FAB-705.9).
  """
  @spec planning_brief(String.t(), [String.t()] | nil, driver()) :: String.t()
  def planning_brief(version, flows, driver \\ :page) do
    file = Path.join(@dir ++ ["tasks.json"])

    flow_lines =
      case flows |> List.wrap() |> Enum.map(&to_string/1) |> Enum.reject(&(&1 == "")) do
        [] -> ["- (the roadmap declares no flow: take each goal from this phase's deliverables)"]
        list -> Enum.map(list, &("- " <> &1))
      end

    {replayed, entry_lines, builder} = brief_parts(version, driver)

    Enum.join(
      [
        "This phase's usage script is replayed, #{replayed}, in this task and at every " <>
          "milestone from here on. Plan ONE task " <>
          "(and only one) with `#{file}` in its `areas`: it writes 3 to 5 NEW entries to " <>
          "that file and keeps every entry already in it. An entry is",
        ""
      ] ++
        entry_lines ++
        ["Each `goal` comes from one of these flows of the roadmap:", ""] ++
        flow_lines ++
        [
          "",
          builder <>
            " give the task `reads` with the files of " <>
            "those screens (or `dependencies` on the tasks that build them). One `executed` " <>
            "criterion per entry, whose command is exactly `#{replay_command("<id>", driver)}` " <>
            "(e.g. `#{replay_command("#{version}-U1", driver)}`). A milestone of phase " <>
            "#{version} cites this task. Put the entry format above in the task's `context`."
        ],
      "\n"
    )
  end

  defp brief_parts(version, :page) do
    {"with the app up",
     [
       ~s(    {"id": "#{version}-U<n>", "goal": "...", "start_path": "/...", ) <>
         ~s("success": {"role": "...", "name": "..."}, "reference": [action, ...]}),
       "",
       ~s(and an action is `{"kind": "click"|"fill"|"press"|"type", "role": "...", ) <>
         ~s("name": "...", "value": "..."}` or `{"kind": "reload"}` \(reloads the page; ) <>
         ~s(`press` of F5 does not reload it and is refused\). The action that opens a native ) <>
         ~s(dialog \(alert, confirm, prompt\) says its answer with `"dialog": "accept"` or ) <>
         ~s(`"dismiss"`: a dialog the step does not answer fails it. A message that appears in a ) <>
         ~s(live region is written `{"role": "status", "name": "<the exact text>"}` \(or ) <>
         ~s(`alert`\), and the app gets no `aria-label` just so the script matches.)
     ],
     "Its builder writes the roles and names READING the screens already built (real " <>
       "accessible names, nothing invented):"}
  end

  # The entry format is the one `priv/simulated_users/terminal.py` reads (its docstring).
  defp brief_parts(version, :terminal) do
    {"in the real program inside a pseudoconsole",
     [
       ~s(    {"id": "#{version}-U<n>", "goal": "...", "command": ["<program>", "<arg>", ...], ) <>
         ~s("size": [80, 24], "success": {"text": "..."}, "reference": [action, ...]}),
       "",
       "run from the project root (`{tmp}` in an argument becomes a new empty directory, " <>
         "removed at the end; `size` is optional), and an action is " <>
         ~s(`{"kind": "press"|"type", "value": "..."}`: `type` sends its text; `press` sends ) <>
         "one character, `ctrl+<letter>` or a key: up, down, left, right, enter, escape, tab, backspace, delete, home, end, " <>
         "pageup, pagedown, space, f1 to f12. The keys arrive as VT input: a program in VT " <>
         "input mode (Textual) reads them all; one that reads raw key records (crossterm, " <>
         "bubbletea, `msvcrt.getwch`) gets the typed characters but not arrows, `escape` or " <>
         "function keys, so script its paths with `type` and single characters. What a person " <>
         "would check pressing keys in a real console is an entry of this script (the replay " <>
         "hands the keys to the real program through a pseudoconsole), never a criterion " <>
         "that waits for a person."
     ],
     "Its builder writes the keys and the success text READING the screens already built " <>
       "(the program's real text, nothing invented):"}
  end

  @doc """
  Installs the replay `driver` in the project (`_management/simulated_users/driver.mjs` for a
  page, `terminal.py` for a terminal program, FAB-705.9, `window.py` beside it for the real
  window, FAB-705.10) and returns its path: the run uses the
  browser's, and the replay criterion of a usage task its own.
  """
  @spec install_driver(Project.t(), driver()) :: Path.t()
  def install_driver(%Project{} = project, driver \\ :page) do
    name = Map.fetch!(@drivers, driver)
    target = Path.join(directory(project), name)
    File.mkdir_p!(Path.dirname(target))
    File.cp!(Application.app_dir(:factory, "priv/simulated_users/" <> name), target)
    target
  end

  # --- the trigger ------------------------------------------------------------------------

  @doc """
  Enqueues the run of `entry`'s phase when the simulation is on, the phase is the first and/or
  the last of `roadmap["phases"]` as `at:` says, and the project has a `tasks.json`.

  `{:ok, 1}` for a new job, `{:ok, 0}` for none (repeated, not at a chosen phase, no
  `tasks.json`), `:disabled` when off. Never fails the closing: an error is a warning.
  """
  @spec maybe_enqueue(Project.t(), map(), map()) :: {:ok, 0 | 1} | :disabled
  def maybe_enqueue(%Project{} = project, roadmap, entry) do
    cfg = config()

    if cfg.enabled == true do
      enqueue(project, roadmap, entry, cfg)
    else
      :disabled
    end
  rescue
    error ->
      Logger.warning("simulated users not enqueued: #{Exception.message(error)}")
      {:ok, 0}
  end

  defp enqueue(project, roadmap, entry, cfg) do
    with true <- chosen?(roadmap, entry, cfg.at),
         true <- File.regular?(tasks_file(project)),
         %Phase{} = phase <- Repo.get_by(Phase, project_id: project.id, version: entry["id"]) do
      case Oban.insert(Worker.new_job(phase)) do
        {:ok, %Oban.Job{conflict?: false}} ->
          {:ok, 1}

        {:ok, %Oban.Job{}} ->
          {:ok, 0}

        {:error, reason} ->
          Logger.warning("simulated users not enqueued: #{inspect(reason)}")
          {:ok, 0}
      end
    else
      _not_chosen -> {:ok, 0}
    end
  end

  defp chosen?(roadmap, entry, at) do
    ids = roadmap |> Map.get("phases", []) |> Enum.map(& &1["id"])
    id = entry["id"]
    (:first in at and List.first(ids) == id) or (:last in at and List.last(ids) == id)
  end

  defp tasks_file(project), do: Path.join(directory(project), "tasks.json")

  # --- the run ----------------------------------------------------------------------------

  @doc """
  Runs the simulated users of `phase` (see the moduledoc). `opts`: `:with_app` (a function
  `(project, (base_url | nil -> result)) -> result`; default the milestone's server), `:browser`
  (default `Factory.SimulatedUsers.Browser.Playwright`) and `:browser_opts`, `:seed`, `:needle`
  and `:embedder` (the doubles), `:profiles` (instead of sampling, for tests) and `:config`
  (over `config/0`).
  """
  @spec run(Project.t(), Phase.t(), keyword()) :: {:ok, result()}
  def run(%Project{} = project, %Phase{} = phase, opts \\ []) do
    cfg = Map.merge(config(), Map.new(Keyword.get(opts, :config, %{})))
    driver = install_driver(project)

    ctx = %{
      project: project,
      phase: phase,
      cfg: cfg,
      opts: opts,
      driver: driver,
      seed: Keyword.get(opts, :seed, :erlang.phash2({project.id, phase.version}))
    }

    outcome =
      case read_tasks(project) do
        {:ok, file} -> in_app(ctx, file)
        {:error, reason} -> {:not_run, {:tasks_file, reason}, []}
      end

    {:ok, finish(ctx, outcome)}
  end

  @doc """
  The project's `tasks.json` (`directory/1`), read: `{:ok, %{tasks: list, product: prose | nil}}`,
  or `{:error, reason}` (`:enoent` when there is none, `:invalid_json`, `:not_a_task_list`).
  """
  @spec read_tasks(Project.t()) :: {:ok, %{tasks: list(), product: term()}} | {:error, term()}
  def read_tasks(project) do
    with {:ok, text} <- File.read(tasks_file(project)),
         {:ok, decoded} <- Jason.decode(text) do
      shape(decoded)
    else
      {:error, %Jason.DecodeError{}} -> {:error, :invalid_json}
      {:error, reason} -> {:error, reason}
    end
  end

  defp shape(list) when is_list(list), do: {:ok, %{tasks: list, product: nil}}

  defp shape(%{"tasks" => list} = file) when is_list(list),
    do: {:ok, %{tasks: list, product: file["product"]}}

  defp shape(_other), do: {:error, :not_a_task_list}

  defp in_app(ctx, file) do
    with_app = Keyword.get(ctx.opts, :with_app, &with_server/2)

    case with_app.(ctx.project, fn url -> {:ran, simulate(ctx, file, url)} end) do
      {:ran, outcome} -> outcome
      other -> {:not_run, {:app, other}, []}
    end
  end

  defp with_server(project, fun) do
    Server.with_server(project.path, fn
      nil -> fun.(nil)
      %{url: url} -> fun.(url)
    end)
  end

  defp simulate(_ctx, _file, nil), do: {:not_run, :no_app, []}

  defp simulate(ctx, file, url) do
    {candidates, notes} = candidates(file.tasks)
    browser = Keyword.get(ctx.opts, :browser, Playwright)

    browser_opts =
      Keyword.merge(
        [driver: ctx.driver, cd: ctx.project.path, base_url: url],
        Keyword.get(ctx.opts, :browser_opts, [])
      )

    ctx = Map.merge(ctx, %{browser: browser, browser_opts: browser_opts, url: url})

    case references(ctx, candidates) do
      {:error, reason} ->
        {:not_run, {:browser, reason}, notes}

      {:ok, [], broken} ->
        {:not_run, :no_task_with_reference, notes ++ broken}

      {:ok, tasks, broken} ->
        ran(ctx, file, tasks, notes ++ broken)
    end
  end

  defp candidates(entries) do
    Enum.reduce(entries, {[], []}, fn entry, {ok, notes} ->
      case candidate(entry) do
        {:ok, task} -> {ok ++ [task], notes}
        {:note, note} -> {ok, notes ++ [note]}
      end
    end)
  end

  defp candidate(%{"id" => id, "reference" => [_ | _] = reference} = entry) when is_binary(id) do
    {:ok,
     %{
       id: id,
       goal: entry["goal"] || id,
       start_path: entry["start_path"] || "/",
       success: entry["success"],
       reference: reference,
       ideal_steps: length(reference)
     }}
  end

  defp candidate(%{"id" => id}) when is_binary(id),
    do: {:note, "#{id}: no reference path in tasks.json, ignored"}

  defp candidate(other),
    do: {:note, "an entry of tasks.json without an id, ignored: #{inspect(other)}"}

  # The reference paths run in ONE browser, closed on any exit.
  defp references(ctx, tasks) do
    case ctx.browser.open(ctx.browser_opts) do
      {:ok, handle} ->
        try do
          {working, broken} = Enum.split_with(tasks, &reaches?(ctx.browser, handle, &1))
          {:ok, working, Enum.map(broken, &"#{&1.id}: reference broken, the task was left out")}
        after
          ctx.browser.close(handle)
        end

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp reaches?(browser, handle, task) do
    browser.goto(handle, task.start_path) == :ok and
      Enum.all?(task.reference, &(browser.act(handle, &1) == :ok)) and
      browser.satisfied?(handle, task.success)
  end

  defp ran(ctx, file, tasks, notes) do
    case profiles(ctx) do
      {:ok, profiles} ->
        product = file.product || "o produto #{ctx.project.name}"
        {results, persona_notes} = sessions(ctx, profiles, product, tasks)
        scale = scale(ctx)
        summary = Report.summarize(results)

        {:ran,
         %{
           summary: summary,
           sessions: length(results),
           rules: Rules.decide(summary),
           scale: scale,
           tasks: tasks,
           notes: notes ++ persona_notes ++ ((scale && scale.notes) || [])
         }}

      {:error, reason} ->
        {:not_run, {:profiles, reason}, notes}
    end
  end

  defp profiles(ctx) do
    case Keyword.fetch(ctx.opts, :profiles) do
      {:ok, profiles} -> {:ok, profiles}
      :error -> Profile.sample(ctx.cfg.personas, ctx.seed)
    end
  end

  defp sessions(ctx, profiles, product, tasks) do
    tasks = Enum.take(tasks, ctx.cfg.tasks_per_persona)
    model = ctx.cfg.usability_model
    doubles = Keyword.take(ctx.opts, [:needle])

    session_opts =
      [
        browser: ctx.browser,
        browser_opts: ctx.browser_opts,
        model: model,
        max_steps: ctx.cfg.max_steps,
        max_tokens: ctx.cfg.max_tokens_per_persona
      ] ++ doubles

    Enum.reduce(profiles, {[], []}, fn profile, {results, notes} ->
      case Persona.build(profile, product, [model: model] ++ doubles) do
        {:ok, persona} ->
          {results ++ [session_result(Session.run(persona, tasks, session_opts))], notes}

        {:error, reason} ->
          {results, notes ++ ["persona #{profile.id} not written: #{inspect(reason)}"]}
      end
    end)
  end

  defp session_result({:ok, result}), do: result
  defp session_result({:error, _reason, partial}), do: partial

  # --- layer (b) --------------------------------------------------------------------------

  defp scale(ctx) do
    path = Path.join(directory(ctx.project), "variants.json")

    with true <- File.regular?(path),
         {:ok, [_, _] = raw} <- path |> File.read!() |> Jason.decode() do
      variants = Enum.map(raw, &variant/1)
      scale_run(ctx, variants)
    else
      false -> nil
      _other -> %{notes: ["variants.json is not a list of two variants: layer (b) did not run"]}
    end
  end

  defp variant(%{"id" => id, "stages" => stages}) do
    %{id: id, stages: Enum.map(stages, &%{stage: &1["stage"], text: &1["text"]})}
  end

  defp scale_run(ctx, variants) do
    case Profile.sample(ctx.cfg.sessions_per_variant, ctx.seed) do
      {:ok, profiles} ->
        per_model = Map.new(ctx.cfg.scale_models, &{&1, model_run(ctx, &1, variants, profiles)})
        by_model = Map.new(per_model, fn {model, run} -> {model, run.pair} end)
        first = per_model[hd(ctx.cfg.scale_models)]

        {ab, notes} =
          case Ab.compare(by_model, seed: ctx.seed) do
            {:ok, ab} -> {ab, []}
            {:error, reason} -> {nil, ["the A/B comparison did not run: #{inspect(reason)}"]}
          end

        %{
          funnel: Scale.funnel(variants, first.ok),
          ab: ab,
          usage: sum_usage(Enum.map(per_model, fn {_m, run} -> run.usage end)),
          cost:
            Enum.reduce(per_model, Decimal.new(0), fn {model, run}, acc ->
              Decimal.add(acc, cost(model, run.usage))
            end),
          models: ctx.cfg.scale_models,
          notes: notes
        }

      {:error, reason} ->
        %{notes: ["layer (b) did not run: #{inspect(reason)}"]}
    end
  end

  # Both variants with the same profiles; a profile whose session errored in either variant
  # leaves the pair, so the comparison stays matched.
  defp model_run(ctx, model, [a, b], profiles) do
    opts = [model: model] ++ Keyword.take(ctx.opts, [:needle, :embedder])
    runs = for p <- profiles, do: {Scale.run(p, a, opts), Scale.run(p, b, opts)}
    usage = sum_usage(for {ra, rb} <- runs, r <- [ra, rb], do: scale_usage(r))
    pairs = for {{:ok, ra}, {:ok, rb}} <- runs, do: {ra, rb}
    {as, bs} = Enum.unzip(pairs)
    %{pair: {as, bs}, ok: as ++ bs, usage: usage}
  end

  defp scale_usage({:ok, r}), do: r.usage
  defp scale_usage({:error, _reason, r}), do: r.usage

  defp sum_usage(usages) do
    Enum.reduce(usages, %{input: 0, output: 0}, fn u, acc ->
      %{input: acc.input + u.input, output: acc.output + u.output}
    end)
  end

  # --- after the run ----------------------------------------------------------------------

  defp finish(ctx, {:ran, data}) do
    path = report_path(ctx)
    meta = report_meta(ctx, data)
    report = ctx |> run_section(data.notes, nil) |> into(Report.render(data.summary, meta))
    write_report(path, report)
    created = Enum.map(data.rules.correctives, &corrective(ctx, data.tasks, &1, path))
    record_spend(ctx, data)
    %{status: :ran, path: path, tasks: created, reason: nil}
  end

  defp finish(ctx, {:not_run, reason, notes}) do
    path = report_path(ctx)

    report =
      IO.iodata_to_binary([
        "# Simulated users\n\n",
        run_section(ctx, notes, reason),
        "\n",
        Report.limits()
      ])

    write_report(path, report)
    %{status: :not_run, path: path, tasks: [], reason: reason}
  end

  defp report_path(ctx) do
    name = "simulated-users-#{ctx.phase.version}-#{Date.to_iso8601(Date.utc_today())}.md"
    Path.join([ctx.project.path, "_management", "evidence", name])
  end

  defp report_meta(ctx, data) do
    scale = data.scale || %{}

    %{
      seed: ctx.seed,
      models: models(ctx, scale),
      usage: if(scale[:usage], do: %{scale: scale.usage}, else: %{}),
      scale: scale[:funnel],
      ab: scale[:ab],
      rules: data.rules,
      calibrated?: false
    }
  end

  defp models(ctx, %{models: models}), do: %{usability: ctx.cfg.usability_model, scale: models}
  defp models(ctx, _scale), do: %{usability: ctx.cfg.usability_model}

  defp run_section(ctx, notes, reason) do
    status = if reason, do: "not run: #{why(reason)}", else: "ran"

    IO.iodata_to_binary([
      "## Run\n\n",
      "- Phase: #{ctx.phase.version}\n",
      "- Status: #{status}\n",
      Enum.map(notes, &"- Note: #{&1}\n")
    ])
  end

  # The run section goes right after the report's title.
  defp into(section, report) do
    String.replace(report, "# Simulated users\n", "# Simulated users\n\n" <> section,
      global: false
    )
  end

  defp why(:no_app),
    do: "no app to drive: the project declares no serve stage in _management/ci.json"

  defp why({:app, other}), do: "the app did not come up (#{inspect(other)})"
  defp why({:browser, reason}), do: "the browser did not open (#{inspect(reason)})"
  defp why(:no_task_with_reference), do: "no simulated task has a working reference path"
  defp why({:tasks_file, reason}), do: "tasks.json could not be read (#{inspect(reason)})"
  defp why({:profiles, reason}), do: "the profiles could not be sampled (#{inspect(reason)})"

  defp write_report(path, text) do
    File.mkdir_p!(Path.dirname(path))
    temporary = path <> ".tmp"
    File.write!(temporary, text)
    File.rename!(temporary, path)
  end

  # --- corrective tasks -------------------------------------------------------------------

  defp corrective(ctx, tasks, point, report) do
    task = Enum.find(tasks, &(&1.id == point.task_id))
    areas = phase_areas(ctx.project, ctx.phase)
    Repo.transaction(fn -> insert_corrective(ctx, task, point, report, areas) end) |> elem(1)
  end

  defp phase_areas(project, phase) do
    cited = from(m in Milestone, where: m.phase_id == ^phase.id, select: m.task_code)

    Repo.all(
      from(a in Area,
        join: t in Task,
        on: t.id == a.task_id,
        where: t.project_id == ^project.id and t.code in subquery(cited),
        distinct: true,
        order_by: a.path,
        select: a.path
      )
    )
  end

  defp insert_corrective(ctx, task, point, report, areas) do
    element = if point.element, do: ~s(, element "#{point.element}"), else: ""

    record =
      %Task{}
      |> Task.changeset(%{
        project_id: ctx.project.id,
        code: next_code(ctx.project),
        title: "#{ctx.phase.version} fix: simulated users #{point.task_id}#{element}",
        goal:
          "Make the simulated task #{point.task_id} (\"#{task.goal}\") of phase " <>
            "#{ctx.phase.version} doable for the personas that failed it.",
        context: corrective_context(ctx, task, point, report),
        status: :ready,
        priority: :high
      })
      |> Repo.insert!()

    for path <- areas,
        do: Repo.insert!(Area.changeset(%Area{}, %{task_id: record.id, path: path}))

    Repo.insert!(
      Criterion.changeset(%Criterion{}, %{
        task_id: record.id,
        text:
          "the reference path of the simulated task #{point.task_id} reaches its success " <>
            inspect(task.success),
        command: replay_command(point.task_id),
        level: :executed,
        needs_app: true
      })
    )

    record
  end

  defp corrective_context(ctx, task, point, report) do
    """
    The simulated users of phase #{ctx.phase.version} failed the task #{point.task_id}
    ("#{task.goal}", starting at #{task.start_path}). Rule: #{reason(point.reason)}.

    Element: #{point.element || "the whole task"}
    Personas: #{Enum.join(point.personas, ", ")}
    Report: #{Path.relative_to(report, ctx.project.path)}

    Screen where they stopped:
    #{point.screen || "not recorded"}

    The criterion replays the reference path (_management/simulated_users/tasks.json) in a
    real browser, without a model: the verifier starts the app of the serve stage of
    _management/ci.json for it (FACTORY_APP_URL); without the app up it exits 2 with
    "app not reachable".
    """
  end

  defp reason(:several_personas), do: "two or more personas failed at the same point"
  defp reason(:slow), do: "steps over twice the reference path for half of the personas or more"
  defp reason(:accessibility), do: "a persona with an accessibility need failed"
  defp reason(other), do: to_string(other)

  defp next_code(project) do
    number =
      from(t in Task, where: t.project_id == ^project.id, select: t.code)
      |> Repo.all()
      |> Enum.map(&code_number/1)
      |> Enum.max(fn -> 0 end)

    "T-" <> String.pad_leading(Integer.to_string(number + 1), 3, "0")
  end

  defp code_number(code) do
    case Regex.run(~r/^T-(\d+)/i, code) do
      [_, n] -> String.to_integer(n)
      _other -> 0
    end
  end

  # --- spend ------------------------------------------------------------------------------

  # The run belongs to a phase, not to a task: a project-level row per layer, which the
  # autopilot's ceiling already reads (as `Factory.Security.Audit` does).
  defp record_spend(ctx, data) do
    usability = data.summary.usage
    model = ctx.cfg.usability_model

    if usability.input + usability.output > 0,
      do: spend(ctx, "usability", model, data.sessions, cost(model, usability))

    case data.scale do
      %{usage: %{input: i, output: o}, cost: cost, models: models} when i + o > 0 ->
        spend(ctx, "scale", Enum.join(models, ", "), length(models), cost)

      _none ->
        :ok
    end
  end

  defp spend(ctx, layer, model, responses, cost) do
    _ =
      %PlanningRun{}
      |> PlanningRun.changeset(%{
        project_id: ctx.project.id,
        reason: "simulated users, phase #{ctx.phase.version}, #{layer}",
        model: model,
        responses: responses,
        cost_usd: cost
      })
      |> Repo.insert()

    :ok
  end

  defp cost(model, %{input: input, output: output}) do
    usage = %Usage{input_tokens: input, output_tokens: output}
    {:ok, record} = CostUsage.to_record(model, usage, dispatch_id: 0, turn: 1)
    record.cost_usd
  end
end
