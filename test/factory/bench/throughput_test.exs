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
  alias Factory.Queue.ProjectGate
  alias Factory.Tasks.Area
  alias Factory.Tasks.Criterion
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

    @impl Factory.Provider
    def chat(request, opts) do
      %{latency: latency, stats: stats} = Application.fetch_env!(:factory, :bench_config)
      first? = length(request.messages) <= 1

      Agent.update(stats, fn s ->
        %{s | current: s.current + 1, peak: max(s.peak, s.current + 1)}
      end)

      try do
        # The session's duration IS the measure: the only sleep of the bench.
        if first?, do: Process.sleep(Map.get(latency, request.role, 0))
      after
        Agent.update(stats, fn s -> %{s | current: s.current - 1} end)
      end

      reply(request.role, first?, Path.basename(Keyword.fetch!(opts, :root)))
    end

    defp reply("builder", true, code) do
      {:ok,
       Fake.response(
         blocks: [
           %{
             type: :tool_use,
             id: "1",
             name: "write",
             arguments: %{"path" => "#{code}.txt", "content" => "ok"}
           }
         ],
         stop_reason: :tool_use
       )}
    end

    defp reply("builder", false, _code), do: text("built")
    defp reply("reviewer", _first, _code), do: text("[conformance] conforming\nNo findings.")
    defp reply(_role, _first, _code), do: text("checked")

    defp text(text), do: {:ok, Fake.response(blocks: [%{type: :text, text: text}])}
  end

  @wait_js """
  const fs = require('fs');
  const [, , msFile, counter, label, file, wanted] = process.argv;
  const ms = Number(fs.readFileSync(msFile, 'utf8'));
  setTimeout(() => {
    fs.appendFileSync(counter, label + '\\n');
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
  Tasks without a dependency are `:ready`, the others `:backlog`.
  """
  def plan!(project, shape, command_for) do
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

        Repo.insert!(%Area{task_id: task.id, path: file})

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
  """
  def run_scenario(%{name: name, shape: shape, k: k, r: r}, scale) do
    saved = Enum.map(@env_keys, &{&1, Application.fetch_env(:factory, &1)})
    dir = tmp("bench")
    paths = %{root: Path.join(dir, "repo"), base: Path.join(dir, "trees"), dir: dir}
    File.mkdir_p!(paths.root)
    File.mkdir_p!(paths.base)

    try do
      measure(name, shape, k, r, scale, paths)
    after
      Enum.each(saved, fn {key, previous} -> restore_env(key, previous) end)
      File.rm_rf(dir)
    end
  end

  defp measure(name, shape, k, r, scale, paths) do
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

    Application.put_env(:factory, :bench_config, %{
      latency: %{"builder" => ms.(@builder_ms), "reviewer" => ms.(@reviewer_ms)},
      stats: stats
    })

    tasks =
      plan!(project, shape, fn file ->
        wait.("criterion", "criterion-ms.txt", " #{file} ok")
      end)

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

    t0 = now()
    driver = start_driver(project, dir, scale)
    all_done = await_all_done(tasks, project, driver)
    :telemetry.detach(handler)

    log = events |> Agent.get(& &1) |> Enum.reverse()
    info = %{name: name, shape: shape, scale: scale, stats: stats, counter: counter, ms: ms}
    result = result(info, tasks, log, t0)
    assert all_done

    # The driver's next round is what sweeps the last worktrees: stop it only after they are gone.
    assert_clean(root, project)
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

  defp await_all_done(tasks, project, driver) do
    ids = Enum.map(tasks, & &1.id)
    deadline = now() + @deadline_ms
    {:ok, watch} = Agent.start_link(fn -> {statuses(ids), now()} end)

    await_until(
      fn ->
        done?(ids) or stalled!(watch, ids, project, driver)
      end,
      deadline
    )
  end

  defp statuses(ids),
    do: Repo.all(from(t in Task, where: t.id in ^ids, order_by: t.id, select: {t.id, t.status}))

  defp stall_ms,
    do: String.to_integer(System.get_env("FACTORY_BENCH_STALL_S") || "#{@default_stall_s}") * 1000

  # False while some task changed state within the stall window; past it, fails with the picture
  # of everything that could be holding the scenario, instead of waiting for the 30 min deadline.
  defp stalled!(watch, ids, project, driver) do
    current = statuses(ids)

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

  defp done?(ids) do
    Repo.all(from(t in Task, where: t.id in ^ids, select: t.status)) |> Enum.all?(&(&1 == :done))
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

  test "plan!/3 builds the three shapes with the right dependencies" do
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
  end

  defp project_again, do: project!(System.tmp_dir!())

  test "BenchProvider: three simultaneous calls reach peak 3 and each lasts the role latency" do
    assert %{peak: 3, durations: durations} = provider_call("builder", 3)
    assert Enum.all?(durations, &(&1 >= 100))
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

  test "the full list of scenarios prints the table and writes the JSON" do
    scale = String.to_float(System.get_env("FACTORY_BENCH_SCALE") || "0.1")

    scenarios = [
      %{name: "chain-10/K3/R1", shape: {:chain, 10}, k: 3, r: 1},
      %{name: "fan-12/K3/R1", shape: {:fan, 12}, k: 3, r: 1},
      %{name: "fan-12/K8/R1", shape: {:fan, 12}, k: 8, r: 1},
      %{name: "fan-12/K8/R8", shape: {:fan, 12}, k: 8, r: 8},
      %{name: "levels/K8/R8", shape: {:levels, [2, 2, 3, 4, 3, 4, 2, 1, 1]}, k: 8, r: 8}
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
