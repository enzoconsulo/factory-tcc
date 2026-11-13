defmodule Factory.Bench.ThroughputTest do
  @moduledoc """
  Throughput bench: how long does the real engine take to push a plan through, when the model is
  a scripted double that only takes TIME.

  `milestone_worktree_test.exs` proves CORRECTNESS (three in flight, main green); this proves
  SPEED. Everything is real but the model: a git repository, `isolation: :worktree`, an Oban
  instance of its own, the real `Factory.Autopilot.Server` dispatching through `build_round/2`
  (so the refill of a free slot is part of what is measured), real `node` commands as suite and
  criteria. `BenchProvider` sleeps the latency of its role - there `Process.sleep/1` IS the
  object measured (the duration of a session), never a synchronisation.

  Durations are production's (`PARALELISMO.md` 1.2: builder 32 s, reviewer 17 s, suite 6 s,
  criterion 1.5 s) times `FACTORY_BENCH_SCALE` (default 0.1). The autopilot's own retry wait
  (5 s in production) is scaled the same way, otherwise it would weigh ten times more here.

  Excluded from `mix test` and from `mix factory.ci`. Run it with

      mix test --only bench test/factory/bench/throughput_test.exs

  `FACTORY_BENCH_ONLY=<name prefix>` runs only the scenarios whose name starts with it.
  `FACTORY_BENCH_STALL_S` (default 180) is how long a scenario may go with no task changing state
  before it FAILS with a snapshot of the pilot, the project gate, the Oban jobs and the tasks.
  `FACTORY_BENCH_OUT=<path>` also writes the results as JSON. `FACTORY_BENCH_DISPATCH=manual`
  swaps the autopilot for a poller that enqueues every ready builder at once (the mutation that
  proves the bench sees the slot refill).
  """

  use ExUnit.Case, async: false

  import Ecto.Query

  alias Ecto.Adapters.SQL.Sandbox
  alias Factory.Repo

  # Every process of a scenario (the workers, the pilot, Oban's stager, the polls of this test) is
  # on the ONE connection of the shared sandbox, whose proxy drops, once a second, whoever has
  # waited for it more than twice `queue_target`: 100 ms by default, a rule the pool of production
  # does not have. The stager alone holds the connection in a transaction every 50 ms, for up to
  # 95 ms on an idle machine (13/11); under load the wait passed the 100 ms and the drop took the
  # poll of this test, the sweep, a reviewer and a verifier. The sandbox only reads the option from
  # the Repo's own, so the Repo is restarted with it for this module. A request waits its turn; one
  # that waits `@held_too_long_ms` still fails: a holder that keeps the connection while it does
  # something else is not hidden.
  @held_too_long_ms 10_000

  setup_all do
    previous = Application.fetch_env!(:factory, Repo)
    restart_repo(Keyword.put(previous, :queue_target, div(@held_too_long_ms, 2)))
    on_exit(fn -> restart_repo(previous) end)
  end

  defp restart_repo(config) do
    Application.put_env(:factory, Repo, config)
    :ok = Supervisor.terminate_child(Factory.Supervisor, Repo)
    {:ok, _pid} = Supervisor.restart_child(Factory.Supervisor, Repo)
    Sandbox.mode(Repo, :manual)
  end

  # A scenario outlives the sandbox's default 120 s ownership timeout.
  setup do
    owner = Sandbox.start_owner!(Repo, shared: true, ownership_timeout: :infinity)
    on_exit(fn -> Sandbox.stop_owner(owner) end)
  end

  @moduletag :bench
  @moduletag :capture_log
  @moduletag timeout: :infinity

  alias Factory.Autopilot.Server
  alias Factory.Projects.Project
  alias Factory.Publishing.Worktree
  alias Factory.Queue.Integration
  alias Factory.Queue.ProjectGate
  alias Factory.Tasks.Area
  alias Factory.Tasks.Criterion
  alias Factory.Tasks.Cycle
  alias Factory.Tasks.Dependency
  alias Factory.Tasks.Task
  alias Factory.Tools.Command

  @builder_ms 32_000
  @reviewer_ms 17_000
  @suite_ms 6_000
  @criterion_ms 1_500
  @production_retry_ms 5_000
  @deadline_ms :timer.minutes(30)
  @default_stall_s 180

  @env_keys [
    :isolation,
    :worktree_root,
    :worktree_min_free_mb,
    :provider,
    :max_builders,
    :verify_batch,
    :bench_config
  ]

  @events [
    [:factory, :task, :transition],
    [:factory, :dispatch, :start],
    [:factory, :dispatch, :stop]
  ]

  defmodule BenchProvider do
    @moduledoc false
    @behaviour Factory.Provider

    alias Factory.Provider.Fake

    # `bench_config`: `latency` by role, or by `{role, code}` (which wins); optional `refuse`, an
    # Agent holding `code => sessions to refuse` (the first reviewer sessions of that code answer
    # nonconforming); optional `needs`, `code => file` (its builder also writes `<code>.needs`
    # naming that file, which the suite then requires); optional `hold`, `{role, code} => file`
    # with `main`: that session also lasts until the main's tree holds the file (the ORDER of a
    # scenario, made a condition instead of a bet on latencies the machine's load bends).
    @impl Factory.Provider
    def chat(request, opts) do
      %{latency: latency, stats: stats} = config = Application.fetch_env!(:factory, :bench_config)
      first? = length(request.messages) <= 1
      # In `:worktree` the root is the task's tree, which ends in its code.
      code = Path.basename(Keyword.fetch!(opts, :root))
      ms = Map.get(latency, {request.role, code}) || Map.get(latency, request.role, 0)

      Agent.update(stats, fn s ->
        %{s | current: s.current + 1, peak: max(s.peak, s.current + 1)}
      end)

      try do
        # The session's duration IS the measure: the only sleep of the bench.
        if first?, do: Process.sleep(ms)
        if first?, do: hold(config, {request.role, code})
      after
        Agent.update(stats, fn s -> %{s | current: s.current - 1} end)
      end

      reply(request.role, first?, code, config)
    end

    defp reply("builder", true, code, config) do
      writes = [{"#{code}.txt", "ok"} | needs(config, code)]

      blocks =
        for {{path, content}, id} <- Enum.with_index(writes, 1) do
          %{
            type: :tool_use,
            id: Integer.to_string(id),
            name: "write",
            arguments: %{"path" => path, "content" => content}
          }
        end

      {:ok, Fake.response(blocks: blocks, stop_reason: :tool_use)}
    end

    defp reply("builder", false, _code, _config), do: text("built")

    defp reply("reviewer", first?, code, config) do
      if first? and refuse?(config, code),
        do: text("[conformance] nonconforming — bench refusal"),
        else: text("[conformance] conforming\nNo findings.")
    end

    defp reply(_role, _first, _code, _config), do: text("checked")

    defp needs(config, code) do
      case config |> Map.get(:needs, %{}) |> Map.get(code) do
        nil -> []
        file -> [{"#{code}.needs", file}]
      end
    end

    defp refuse?(%{refuse: refuse}, code) do
      Agent.get_and_update(refuse, fn left ->
        case Map.get(left, code, 0) do
          0 -> {false, left}
          n -> {true, Map.put(left, code, n - 1)}
        end
      end)
    end

    defp refuse?(_config, _code), do: false

    @hold_ms 120_000

    defp hold(config, key) do
      case config |> Map.get(:hold, %{}) |> Map.get(key) do
        nil ->
          :ok

        file ->
          await_file(Path.join(config.main, file), System.monotonic_time(:millisecond) + @hold_ms)
      end
    end

    # Gives up at the deadline: the scenario's own check then fails, naming the step.
    defp await_file(path, deadline) do
      if File.exists?(path) or System.monotonic_time(:millisecond) > deadline,
        do: :ok,
        else: Process.sleep(100) && await_file(path, deadline)
    end

    defp text(text), do: {:ok, Fake.response(blocks: [%{type: :text, text: text}])}
  end

  # With the label `suite` it also fails (exit 1) when a `*.needs` of the tree names a file the tree
  # does not have: a task that uses another one breaks the suite of a main without it.
  @wait_js """
  const fs = require('fs');
  const [, , msFile, counter, label, file, wanted] = process.argv;
  const ms = Number(fs.readFileSync(msFile, 'utf8'));
  setTimeout(() => {
    fs.appendFileSync(counter, label + '\\n');
    if (label === 'suite') {
      const orphans = fs.readdirSync('.')
        .filter((name) => name.endsWith('.needs'))
        .filter((name) => !fs.existsSync(fs.readFileSync(name, 'utf8').trim()));
      if (orphans.length > 0) { console.error('needs a missing file: ' + orphans.join(', ')); process.exit(1); }
    }
    if (file !== undefined) {
      const found = fs.existsSync(file) ? fs.readFileSync(file, 'utf8') : '(missing)';
      if (found !== wanted) { console.error(file + ' is ' + found + ', wanted ' + wanted); process.exit(1); }
    }
  }, ms);
  """

  # --- plans ---------------------------------------------------------------------------------

  @doc """
  Inserts a plan of the given shape for `project` and returns its tasks in code order.
  `command_for.(file)` gives the command of the (single) criterion of the task that writes `file`.
  Tasks without a dependency are `:ready`, the others `:backlog`. `extra_areas` (`code => [path]`)
  gives a task more areas than its own file.
  """
  def plan!(project, shape, command_for, extra_areas \\ %{}) do
    layout = layout(shape)
    count = length(layout)

    tasks =
      for {{_deps, _}, index} <- Enum.with_index(layout, 1) do
        {deps, _} = Enum.at(layout, index - 1)
        {index, deps}
      end

    created =
      Enum.reduce(tasks, %{}, fn {index, deps}, acc ->
        code = code(index)
        file = "#{code}.txt"

        task =
          %Task{}
          |> Task.changeset(%{
            project_id: project.id,
            code: code,
            title: "write #{file}",
            status: if(deps == [], do: :ready, else: :backlog)
          })
          |> Repo.insert!()

        for path <- [file | Map.get(extra_areas, code, [])],
            do: Repo.insert!(%Area{task_id: task.id, path: path})

        Repo.insert!(%Criterion{
          task_id: task.id,
          text: "#{file} holds ok",
          command: command_for.(file),
          level: :executed
        })

        for dep <- deps do
          Repo.insert!(%Dependency{task_id: task.id, depends_on_id: Map.fetch!(acc, dep).id})
        end

        Map.put(acc, index, task)
      end)

    for index <- 1..count, do: Map.fetch!(created, index)
  end

  defp code(index), do: "T-" <> String.pad_leading(Integer.to_string(index), 3, "0")

  # [{dependency indexes, _}] by task index (1-based order).
  defp layout({:chain, n}) do
    for i <- 1..n, do: {if(i == 1, do: [], else: [i - 1]), nil}
  end

  # T-001 -> {T-002 .. T-n}, nothing after.
  defp layout({:star, n}) do
    [{[], nil}] ++ for(_ <- 2..n//1, do: {[1], nil})
  end

  defp layout({:fan, n}) do
    middle = Enum.to_list(2..(n - 1)//1)
    [{[], nil}] ++ Enum.map(middle, fn _ -> {[1], nil} end) ++ [{middle, nil}]
  end

  defp layout({:levels, widths}) do
    {rows, _} =
      Enum.reduce(widths, {[], []}, fn width, {rows, previous} ->
        first = length(rows) + 1
        current = Enum.to_list(first..(first + width - 1))

        {rows ++ Enum.map(level_deps(current, previous), &{&1, nil}), current}
      end)

    rows
  end

  # Each task of a level depends on ONE task of the previous one, in rotation.
  defp level_deps(current, []), do: Enum.map(current, fn _ -> [] end)

  defp level_deps(current, previous) do
    for position <- 0..(length(current) - 1),
        do: [Enum.at(previous, rem(position, length(previous)))]
  end

  # --- provider seam -------------------------------------------------------------------------

  @doc """
  `n` simultaneous provider calls in `role` (latency 100 ms): `%{peak:, durations:}`.
  """
  def provider_call(role, n) do
    {:ok, stats} = Agent.start_link(fn -> %{current: 0, peak: 0} end)
    previous = Application.fetch_env(:factory, :bench_config)
    Application.put_env(:factory, :bench_config, %{latency: %{role => 100}, stats: stats})

    try do
      request = %{role: role, messages: [:first]}

      durations =
        1..n
        |> Enum.map(fn _ ->
          Elixir.Task.async(fn ->
            started = System.monotonic_time(:millisecond)
            {:ok, _} = BenchProvider.chat(request, root: "/x/p/T-001")
            System.monotonic_time(:millisecond) - started
          end)
        end)
        |> Enum.map(&Elixir.Task.await/1)

      %{peak: Agent.get(stats, & &1.peak), durations: durations}
    after
      restore_env(:bench_config, previous)
    end
  end

  # --- one scenario --------------------------------------------------------------------------

  @doc """
  Runs one scenario (`%{name:, shape:, k:, r:}`) at `scale` and returns its measures.

  Optional keys script the double: `latency` (`{role, code} => production ms`), `hold`
  (`{role, code} => file`: that first session ends only once the main holds the file), `refuse`
  (`code => reviewer sessions that answer nonconforming`), `needs` (`code => file` the task uses)
  and `expect` (`:refuse_after_integration`, the path the scenario must have taken; a step that did
  not happen FAILS the bench, saying which).
  """
  def run_scenario(%{name: _, shape: _, k: _, r: _} = scenario, scale) do
    saved = Enum.map(@env_keys, &{&1, Application.fetch_env(:factory, &1)})
    dir = tmp("bench")
    paths = %{root: Path.join(dir, "repo"), base: Path.join(dir, "trees"), dir: dir}
    File.mkdir_p!(paths.root)
    File.mkdir_p!(paths.base)

    try do
      measure(scenario, scale, paths)
    after
      Enum.each(saved, fn {key, previous} -> restore_env(key, previous) end)
      File.rm_rf(dir)
    end
  end

  defp measure(%{name: name, shape: shape, k: k, r: r} = scenario, scale, paths) do
    %{root: root, base: base, dir: dir} = paths
    ms = fn base_ms -> max(round(base_ms * scale), 1) end
    counter = Path.join(dir, "batteries.txt")
    File.write!(Path.join(dir, "suite-ms.txt"), Integer.to_string(ms.(@suite_ms)))
    File.write!(Path.join(dir, "criterion-ms.txt"), Integer.to_string(ms.(@criterion_ms)))

    wait = fn label, file_ms, rest ->
      "node tools/wait.js #{Path.join(dir, file_ms)} #{counter} #{label}#{rest}"
    end

    init_repo!(root, wait.("suite", "suite-ms.txt", ""))
    project = project!(root)
    {:ok, stats} = Agent.start_link(fn -> %{current: 0, peak: 0} end)
    {:ok, events} = Agent.start_link(fn -> [] end)

    Application.put_env(:factory, :isolation, :worktree)
    Application.put_env(:factory, :worktree_root, base)
    Application.put_env(:factory, :worktree_min_free_mb, 1)
    Application.put_env(:factory, :provider, BenchProvider)
    Application.put_env(:factory, :max_builders, k)
    Application.put_env(:factory, :verify_batch, batch_size())

    needs = Map.get(scenario, :needs, %{})

    scripted =
      Map.new(Map.get(scenario, :latency, %{}), fn {key, base_ms} -> {key, ms.(base_ms)} end)

    Application.put_env(
      :factory,
      :bench_config,
      %{
        latency:
          Map.merge(%{"builder" => ms.(@builder_ms), "reviewer" => ms.(@reviewer_ms)}, scripted),
        stats: stats,
        needs: needs,
        hold: Map.get(scenario, :hold, %{}),
        main: root
      }
      |> with_refusals(scenario)
    )

    tasks =
      plan!(
        project,
        shape,
        fn file -> wait.("criterion", "criterion-ms.txt", " #{file} ok") end,
        Map.new(needs, fn {code, _file} -> {code, ["#{code}.needs"]} end)
      )

    oban = :"oban_bench_#{unique()}"

    start_supervised!(
      {Oban,
       name: oban,
       repo: Repo,
       testing: :disabled,
       notifier: Oban.Notifiers.PG,
       peer: Oban.Peers.Global,
       plugins: [],
       poll_interval: 50,
       shutdown_grace_period: 0,
       queues: [builder: k, verifier: 1, reviewer: r]},
      id: oban,
      restart: :temporary
    )

    handler = "bench-#{unique()}"
    :telemetry.attach_many(handler, @events, &__MODULE__.handle_event/4, events)

    {:ok, marks} = Agent.start_link(fn -> MapSet.new() end)
    watch = marks_watch(scenario, root, marks)

    t0 = now()
    driver = start_driver(project, dir, scale)
    all_done = await_all_done(tasks, project, driver, watch)
    :telemetry.detach(handler)

    log = events |> Agent.get(& &1) |> Enum.reverse()
    info = %{name: name, shape: shape, scale: scale, stats: stats, counter: counter, ms: ms}
    result = result(info, tasks, log, t0)
    assert all_done

    seen = %{tasks: tasks, log: log, marks: Agent.get(marks, & &1), dir: dir, base: base}
    expect!(Map.get(scenario, :expect), root, seen)

    # The driver's next round is what sweeps the last worktrees: stop it only after they are gone.
    assert_clean(root, project)
    expect_discarded!(Map.get(scenario, :expect), base)
    stop_driver(driver)
    assert result.sessions_peak <= k + r + 1
    stop_supervised!(oban)
    result
  end

  def handle_event(name, _measurements, metadata, events) do
    Agent.update(events, &[{now(), name, metadata} | &1])
  end

  defp start_driver(project, dir, scale) do
    if System.get_env("FACTORY_BENCH_DISPATCH") == "manual" do
      {:poller, spawn_link(fn -> poll(project.id) end)}
    else
      {:ok, server} =
        start_supervised(
          {Server,
           project_id: project.id,
           name: nil,
           dir: Path.join(dir, "autopilot"),
           retry_ms: max(round(@production_retry_ms * scale), 1)},
          id: {:autopilot, unique()},
          restart: :temporary
        )

      {:ok, _state} = Server.enable(server, 1_000_000.0, 100_000)
      {:server, server}
    end
  end

  defp poll(project_id) do
    receive do
      :stop -> :ok
    after
      20 ->
        Server.build_round(project_id)
        poll(project_id)
    end
  end

  defp stop_driver({:poller, pid}), do: send(pid, :stop)
  defp stop_driver({:server, pid}), do: GenServer.stop(pid)

  # `tick` runs at every poll (the scenario's watch of the refusal marks, or nothing).
  defp await_all_done(tasks, project, driver, tick) do
    ids = Enum.map(tasks, & &1.id)
    deadline = now() + @deadline_ms
    {:ok, watch} = Agent.start_link(fn -> {statuses(ids), now()} end)

    await_until(
      fn ->
        tick.()
        current = statuses(ids)
        Enum.all?(current, &(elem(&1, 1) == :done)) or stalled!(watch, current, project, driver)
      end,
      deadline
    )
  end

  defp with_refusals(config, %{refuse: refuse}) do
    {:ok, left} = Agent.start_link(fn -> refuse end)
    Map.put(config, :refuse, left)
  end

  defp with_refusals(config, _scenario), do: config

  # A mark lives from the refused review to the end of the rework: polling the main sees it.
  defp marks_watch(%{refuse: _}, root, marks) do
    fn -> Agent.update(marks, &MapSet.union(&1, MapSet.new(Integration.refused(root)))) end
  end

  defp marks_watch(_scenario, _root, _marks), do: fn -> :ok end

  defp statuses(ids),
    do: Repo.all(from(t in Task, where: t.id in ^ids, order_by: t.id, select: {t.id, t.status}))

  defp stall_ms,
    do: String.to_integer(System.get_env("FACTORY_BENCH_STALL_S") || "#{@default_stall_s}") * 1000

  # False while some task changed state within the stall window; past it, fails with the picture
  # of everything that could be holding the scenario, instead of waiting for the 30 min deadline.
  defp stalled!(watch, current, project, driver) do
    idle_ms =
      Agent.get_and_update(watch, fn {previous, since} ->
        if current == previous,
          do: {now() - since, {previous, since}},
          else: {0, {current, now()}}
      end)

    if idle_ms > stall_ms() do
      flunk(
        "no task changed state for #{div(stall_ms(), 1000)} s
" <>
          snapshot(project, driver, current)
      )
    end

    false
  end

  defp snapshot(project, driver, current) do
    jobs =
      Repo.all(
        from(j in Oban.Job,
          group_by: [j.queue, j.state],
          order_by: [j.queue, j.state],
          select: {j.queue, j.state, count(j.id)}
        )
      )

    pilot =
      case driver do
        {:server, pid} -> inspect(Server.state(pid), pretty: true)
        {:poller, _pid} -> "(manual poller: no pilot)"
      end

    """
    pilot: #{pilot}
    project gate: #{inspect(ProjectGate.state(project.id), pretty: true)}
    oban jobs (queue, state, count): #{inspect(jobs)}
    tasks by status: #{inspect(current |> Enum.frequencies_by(&elem(&1, 1)))}
    tasks: #{inspect(current)}
    """
  end

  defp await_until(condition, deadline) do
    cond do
      condition.() ->
        true

      now() > deadline ->
        flunk("the plan did not finish in time")

      true ->
        Process.sleep(50) && await_until(condition, deadline)
    end
  end

  # --- measures ------------------------------------------------------------------------------

  defp result(info, tasks, log, t0) do
    %{name: name, shape: shape, scale: scale, stats: stats, counter: counter, ms: ms} = info
    ids = Enum.map(tasks, & &1.id)
    entered = entered(log, ids, t0)
    n = length(tasks)
    done_at = for id <- ids, do: Map.fetch!(entered[id], :done)
    makespan = Enum.max(done_at) - t0

    waits = fn from, to ->
      mean(for id <- ids, do: Map.fetch!(entered[id], to) - Map.fetch!(entered[id], from))
    end

    base_total = ms.(@builder_ms) + ms.(@suite_ms) + ms.(@criterion_ms) + ms.(@reviewer_ms)

    %{
      scenario: name,
      shape: inspect(shape),
      tasks: n,
      scale: scale,
      makespan_ms: makespan,
      sessions_peak: Agent.get(stats, & &1.peak),
      batteries: batteries(counter),
      dispatches: for({_, [:factory, :dispatch, :start], _} <- log, do: 1) |> length(),
      ready_to_in_progress_ms: waits.(:ready, :in_progress),
      in_testing_ms: waits.(:in_testing, :in_review),
      in_review_ms: waits.(:in_review, :done),
      overhead_per_task_ms:
        case shape do
          {:chain, _} -> Float.round(makespan / n - base_total, 1)
          _ -> nil
        end
    }
  end

  # task id => %{state => time of the FIRST entry}; `:ready` defaults to the start of the run.
  defp entered(log, ids, t0) do
    Map.new(ids, fn id ->
      times =
        for {time, [:factory, :task, :transition], %{task_id: ^id, to: to}} <- log,
            reduce: %{ready: t0} do
          acc -> Map.put_new(acc, to, time) |> keep_ready(to, time, t0)
        end

      {id, times}
    end)
  end

  # A task promoted from the backlog became ready when the event says so, not at the start.
  defp keep_ready(acc, :ready, time, t0) do
    if acc.ready == t0 and time != t0, do: Map.put(acc, :ready, time), else: acc
  end

  defp keep_ready(acc, _to, _time, _t0), do: acc

  defp mean(values), do: Float.round(Enum.sum(values) / length(values), 1)

  # The size of the verification lot the scenarios run with (`FACTORY_BENCH_BATCH=1` measures the
  # plain path: one battery per task).
  defp batch_size, do: String.to_integer(System.get_env("FACTORY_BENCH_BATCH") || "8")

  defp batteries(counter) do
    case File.read(counter) do
      {:ok, text} -> text |> String.split(~r/\r?\n/, trim: true) |> Enum.count(&(&1 == "suite"))
      {:error, _} -> 0
    end
  end

  # --- invariants ----------------------------------------------------------------------------

  defp assert_clean(root, project) do
    assert git!(root, ["rev-list", "--merges", "HEAD"]) == ""
    deadline = now() + 60_000

    await_until(
      fn ->
        match?({:ok, [_]}, Worktree.list(root)) and
          git!(root, ["branch", "--list", "task/*"]) == ""
      end,
      deadline
    )

    assert project.id
  end

  # The path of `refuse-after-integration` (R-W2b in a whole run): T-004, used by nobody, is
  # reverted with the proof green; T-002, used by T-003 that reached the main first, is kept on
  # the main and marked (the proof red), reworked, completed, and the mark released.
  defp expect!(nil, _root, _seen), do: :ok

  defp expect!(:refuse_after_integration, root, seen) do
    ids = Map.new(seen.tasks, &{&1.code, &1.id})

    refused = fn code ->
      first_time(seen.log, ids[code], &(&1.from == :in_review and &1.to != :done))
    end

    t2_refused = refused.("T-002")
    t3_integrated = first_time(seen.log, ids["T-003"], &(&1.to == :in_review))

    step!(
      t2_refused,
      "the reviewer never refused T-002 (no transition out of in_review but done)"
    )

    step!(
      refused.("T-004"),
      "the reviewer never refused T-004 (no transition out of in_review but done)"
    )

    step!(
      t3_integrated && t3_integrated < t2_refused,
      "T-003 did not reach the main before T-002's first review ended: the order of the " <>
        "scenario did not hold. Transitions (ms, code, from, to):\n" <> timeline(seen.log, ids)
    )

    t2_reviews = review_reports(ids["T-002"])
    t4_reviews = review_reports(ids["T-004"])

    step!(
      length(t2_reviews) >= 2,
      "T-002 was not reviewed again after the refusal: #{inspect(t2_reviews)}"
    )

    step!(
      length(t4_reviews) >= 2,
      "T-004 was not reviewed again after the refusal: #{inspect(t4_reviews)}"
    )

    step!(
      hd(t2_reviews) =~ "refs/factory/refused/T-002",
      "the note of T-002's refused review does not cite its mark (the proof did not go red?):\n" <>
        hd(t2_reviews)
    )

    step!(
      MapSet.member?(seen.marks, "T-002"),
      "the mark refs/factory/refused/T-002 was never seen on the main"
    )

    step!(
      hd(t4_reviews) =~ "Reverted from" and not MapSet.member?(seen.marks, "T-004"),
      "T-004 was not reverted with the proof green (marks seen: #{inspect(MapSet.to_list(seen.marks))}):\n" <>
        hd(t4_reviews)
    )

    step!(
      subjects(root, "Revert T-004: the reviewer refused it") != "",
      "no commit `Revert T-004: the reviewer refused it` on the main"
    )

    step!(subjects(root, "Revert T-002") == "", "the main has a revert of T-002, kept by T-003")

    step!(
      Integration.refused(root) == [],
      "marks left after every task completed: #{inspect(Integration.refused(root))}"
    )

    suite = [
      "tools/wait.js",
      Path.join(seen.dir, "suite-ms.txt"),
      Path.join(seen.dir, "final.txt"),
      "suite"
    ]

    {:ok, %{code: code, stdout: out}} = Command.run(root, "node", suite)
    step!(code == 0, "the suite is red on the final main:\n#{out}")

    IO.puts(
      "\nrefuse-after-integration, transitions (ms, code, from, to):\n" <>
        timeline(seen.log, ids) <>
        "\nT-002 refused review:\n" <>
        hd(t2_reviews) <> "\nT-004 refused review:\n" <> hd(t4_reviews)
    )
  end

  defp expect_discarded!(:refuse_after_integration, base) do
    left = leftovers(base, now() + 60_000)
    step!(left == [], "leftovers *.removing-* in the worktree base after 60 s: #{inspect(left)}")
  end

  defp expect_discarded!(_expect, _base), do: :ok

  defp leftovers(base, deadline) do
    # The base and each project directory under it (`Worktree.path/3`).
    found =
      Enum.flat_map(["*.removing-*", "*/*.removing-*"], &Path.wildcard(Path.join(base, &1)))

    if found == [] or now() > deadline,
      do: found,
      else: Process.sleep(200) && leftovers(base, deadline)
  end

  defp step!(holds, message) do
    if !holds, do: flunk("refuse-after-integration: " <> message)
  end

  defp first_time(log, id, match?) do
    Enum.find_value(log, fn
      {time, [:factory, :task, :transition], %{task_id: ^id} = meta} -> if match?.(meta), do: time
      _event -> nil
    end)
  end

  defp timeline(log, ids) do
    codes = Map.new(ids, fn {code, id} -> {id, code} end)
    transitions = for {time, [:factory, :task, :transition], meta} <- log, do: {time, meta}
    t0 = transitions |> Enum.map(&elem(&1, 0)) |> Enum.min(fn -> 0 end)

    Enum.map_join(transitions, "\n", fn {time, meta} ->
      "  #{time - t0} #{codes[meta.task_id]} #{meta.from} -> #{meta.to}"
    end)
  end

  defp review_reports(id) do
    Repo.all(
      from(c in Cycle,
        where: c.task_id == ^id and c.role == "reviewer",
        order_by: c.number,
        select: c.report
      )
    )
    |> Enum.map(&to_string/1)
  end

  defp subjects(root, grep),
    do: git!(root, ["log", "--format=%s", "-F", "--grep=" <> grep])

  # --- environment ---------------------------------------------------------------------------

  defp init_repo!(root, suite_command) do
    git!(root, ["init", "-b", "main"])
    git!(root, ["config", "user.email", "factory@test.local"])
    git!(root, ["config", "user.name", "Test Factory"])
    File.mkdir_p!(Path.join(root, "tools"))
    File.mkdir_p!(Path.join(root, "_management"))
    File.write!(Path.join(root, "tools/wait.js"), @wait_js)

    File.write!(
      Path.join(root, "_management/ci.json"),
      Jason.encode!(%{stages: [%{name: "tests", command: suite_command}]})
    )

    git!(root, ["add", "-A"])
    git!(root, ["commit", "-m", "initial"])
  end

  defp git!(root, args) do
    {:ok, %{code: 0, stdout: out}} = Command.run(root, "git", args)
    String.trim(out)
  end

  defp project!(root) do
    %Project{}
    |> Project.changeset(%{name: "bench-#{unique()}", path: root})
    |> Repo.insert!()
  end

  defp tmp(prefix) do
    System.tmp_dir!()
    |> Path.join("#{prefix}-#{System.os_time(:millisecond)}-#{unique()}")
    |> String.replace("\\", "/")
  end

  defp unique, do: System.unique_integer([:positive])
  defp now, do: System.monotonic_time(:millisecond)

  defp restore_env(key, {:ok, value}), do: Application.put_env(:factory, key, value)
  defp restore_env(key, :error), do: Application.delete_env(:factory, key)

  # --- output --------------------------------------------------------------------------------

  defp table(results) do
    header = [
      "| scenario | tasks | makespan s | peak | batteries | ready->in_progress s | in_testing s | in_review s | overhead/task s |",
      "|---|---|---|---|---|---|---|---|---|"
    ]

    rows =
      for r <- results do
        cells = [
          r.scenario,
          r.tasks,
          secs(r.makespan_ms),
          r.sessions_peak,
          r.batteries,
          secs(r.ready_to_in_progress_ms),
          secs(r.in_testing_ms),
          secs(r.in_review_ms),
          if(r.overhead_per_task_ms, do: secs(r.overhead_per_task_ms), else: "-")
        ]

        "| " <> Enum.join(cells, " | ") <> " |"
      end

    "\n" <> Enum.join(header ++ rows, "\n") <> "\n"
  end

  defp secs(ms), do: :erlang.float_to_binary(ms / 1000, decimals: 1)

  # --- the tests -----------------------------------------------------------------------------

  defp edges(tasks) do
    ids = Map.new(tasks, &{&1.id, &1.code})

    Repo.all(from(d in Dependency, where: d.task_id in ^Map.keys(ids)))
    |> Enum.map(&{ids[&1.task_id], ids[&1.depends_on_id]})
    |> Enum.sort()
  end

  test "plan! builds the four shapes with the right dependencies and extra areas" do
    project = project!(System.tmp_dir!())
    command = fn file -> "node tools/wait.js #{file}" end

    chain = plan!(project, {:chain, 3}, command)
    assert edges(chain) == [{"T-002", "T-001"}, {"T-003", "T-002"}]
    assert Enum.map(chain, & &1.status) == [:ready, :backlog, :backlog]

    fan = plan!(project_again(), {:fan, 4}, command)
    [root, left, right, sink] = Enum.map(fan, & &1.code)
    assert edges(fan) == Enum.sort([{left, root}, {right, root}, {sink, left}, {sink, right}])

    levels = plan!(project_again(), {:levels, [2, 2, 3]}, command)
    assert length(levels) == 7
    [a, b, c, d, e, f, g] = Enum.map(levels, & &1.code)
    assert edges(levels) == Enum.sort([{c, a}, {d, b}, {e, c}, {f, d}, {g, c}])

    star = plan!(project_again(), {:star, 4}, command, %{"T-003" => ["T-003.needs"]})
    assert edges(star) == [{"T-002", "T-001"}, {"T-003", "T-001"}, {"T-004", "T-001"}]
    third = Enum.at(star, 2)

    assert Repo.all(from(a in Area, where: a.task_id == ^third.id, select: a.path)) |> Enum.sort() ==
             ["T-003.needs", "T-003.txt"]
  end

  test "the suite of wait.js fails while a *.needs names a missing file; a criterion does not look" do
    dir = tmp("wait")
    File.mkdir_p!(Path.join(dir, "tools"))
    File.write!(Path.join(dir, "tools/wait.js"), @wait_js)
    File.write!(Path.join(dir, "ms.txt"), "1")

    run = fn label ->
      {:ok, %{code: code}} = Command.run(dir, "node", ["tools/wait.js", "ms.txt", "n.txt", label])
      code
    end

    try do
      assert run.("suite") == 0
      File.write!(Path.join(dir, "T-003.needs"), "T-002.txt")
      assert run.("suite") == 1
      assert run.("criterion") == 0
      File.write!(Path.join(dir, "T-002.txt"), "ok")
      assert run.("suite") == 0
    after
      File.rm_rf(dir)
    end
  end

  defp project_again, do: project!(System.tmp_dir!())

  test "BenchProvider: three simultaneous calls reach peak 3 and each lasts the role latency" do
    assert %{peak: 3, durations: durations} = provider_call("builder", 3)
    assert Enum.all?(durations, &(&1 >= 100))
  end

  test "a request waits its turn at the shared connection for more than a second" do
    test = self()

    holder =
      Elixir.Task.async(fn ->
        Repo.transaction(fn ->
          send(test, :held)
          Process.sleep(1_300)
        end)
      end)

    assert_receive :held, 5_000
    assert %{rows: [[1]]} = Repo.query!("SELECT 1")
    assert {:ok, _} = Elixir.Task.await(holder, 5_000)
  end

  test "a minimal scenario runs end to end and reports every measure" do
    result = run_scenario(%{name: "fan-4/K2/R1", shape: {:fan, 4}, k: 2, r: 1}, 0.05)
    IO.puts(table([result]))

    for key <-
          ~w(scenario tasks scale makespan_ms sessions_peak batteries
             ready_to_in_progress_ms in_testing_ms in_review_ms overhead_per_task_ms)a do
      assert Map.has_key?(result, key), "missing #{key}"
    end

    assert result.makespan_ms > 0
    assert result.batteries >= 4
  end

  # The reviewer refuses T-002 and T-004 once, both already on the main. T-003 uses T-002 (its
  # `.needs`): its build ends only once T-002 is on the main, and T-002's (slow) first review only
  # once T-003 is there too, so the revert of T-002 breaks the suite and the one of T-004 does not.
  # The order is a condition (`hold`), not a bet on latencies: under load those let T-002's review
  # end first (seen on 13/11, a run with K4 reaching a peak of 2).
  @refuse_after_integration %{
    name: "refuse-after-integration/K4/R2",
    shape: {:star, 5},
    k: 4,
    r: 2,
    refuse: %{"T-002" => 1, "T-004" => 1},
    needs: %{"T-003" => "T-002.txt"},
    latency: %{{"reviewer", "T-002"} => 2 * @reviewer_ms},
    hold: %{{"builder", "T-003"} => "T-002.txt", {"reviewer", "T-002"} => "T-003.txt"},
    expect: :refuse_after_integration
  }

  test "the full list of scenarios prints the table and writes the JSON" do
    scale = String.to_float(System.get_env("FACTORY_BENCH_SCALE") || "0.1")

    scenarios = [
      %{name: "chain-10/K3/R1", shape: {:chain, 10}, k: 3, r: 1},
      %{name: "fan-12/K3/R1", shape: {:fan, 12}, k: 3, r: 1},
      %{name: "fan-12/K8/R1", shape: {:fan, 12}, k: 8, r: 1},
      %{name: "fan-12/K8/R8", shape: {:fan, 12}, k: 8, r: 8},
      %{name: "levels/K8/R8", shape: {:levels, [2, 2, 3, 4, 3, 4, 2, 1, 1]}, k: 8, r: 8},
      @refuse_after_integration
    ]

    only = System.get_env("FACTORY_BENCH_ONLY")
    selected = Enum.filter(scenarios, &(is_nil(only) or String.starts_with?(&1.name, only)))
    results = Enum.map(selected, &run_scenario(&1, scale))
    IO.puts(table(results))

    if out = System.get_env("FACTORY_BENCH_OUT") do
      File.mkdir_p!(Path.dirname(out))
      File.write!(out, Jason.encode!(results, pretty: true))
      assert {:ok, decoded} = Jason.decode(File.read!(out))
      assert length(decoded) == length(results)
      assert Enum.all?(decoded, &(&1["scale"] == scale))
    end

    with {chain, fan} <- compared(results) do
      assert fan.makespan_ms / fan.tasks < 0.8 * (chain.makespan_ms / chain.tasks)
    end
  end

  # The fan/chain ratio only means something when both ran (`FACTORY_BENCH_ONLY` may drop one).
  defp compared(results) do
    chain = Enum.find(results, &String.starts_with?(&1.scenario, "chain"))
    fan = Enum.find(results, &String.starts_with?(&1.scenario, "fan"))
    if chain && fan, do: {chain, fan}
  end

  test "the fan/chain comparison needs both scenarios" do
    row = fn name -> %{scenario: name, makespan_ms: 1, tasks: 1} end

    assert compared([row.("fan-12/K3/R1"), row.("fan-12/K8/R1")]) == nil
    assert compared([row.("chain-10/K3/R1")]) == nil

    assert {%{scenario: "chain-10" <> _}, %{scenario: "fan-12/K3" <> _}} =
             compared([row.("chain-10/K3/R1"), row.("fan-12/K3/R1")])
  end
end
