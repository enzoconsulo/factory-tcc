defmodule Factory.Queue.Worker.Lots do
  @moduledoc """
  The verification lot (`Factory.Queue.Integration`): in `:worktree` the verifier of one task
  also verifies, with one battery, the other mechanical tasks waiting in `in_testing`. Their
  commits are chained on the integration bench, proven once on the top and fast-forwarded into
  the main together; a red top is split in halves. A screen task meets the interface gate here
  too (FAB-404.12), before the chain: a blocking finding takes it out of the lot.

  Part of `Factory.Queue.Worker`, which holds the job and the orchestration; the functions here
  are called by it and by its other parts, never from outside the queue.
  """

  require Logger

  alias Factory.Events
  alias Factory.InterfaceGate
  alias Factory.Publishing.Git
  alias Factory.Publishing.Worktree
  alias Factory.Queue.Integration
  alias Factory.Queue.Worker
  alias Factory.Queue.Worker.Judge
  alias Factory.Queue.Worker.Mainline
  alias Factory.Queue.Worker.MechanicalPass
  alias Factory.Queue.Worker.Plan
  alias Factory.Queue.Worker.Session
  alias Factory.Queue.Worker.Settle
  alias Factory.Queue.Worker.Walls
  alias Factory.Queue.Workspace
  alias Factory.Repo
  alias Factory.Tasks.Task
  alias Factory.Tools.Command

  # --- The verification LOT (`Factory.Queue.Integration`) ---------------------------------------
  #
  # In `:worktree` the verifier of a task also verifies, with ONE battery, the other mechanical
  # tasks waiting in `in_testing`: their commits are chained on the integration bench, the
  # criteria and the suite run once on the top, and a green top is fast-forwarded into the main
  # in one go. A red top is never judged: the lot is split in halves, each a new lot. A lot of one
  # is the plain path (`run_and_judge/5`). `config :factory, :verify_batch` is its size (1 = off).

  @doc false
  def lot_mode?(role, opts) do
    role == :verifier and Workspace.isolation(opts) == :worktree and Integration.limit(opts) > 1
  end

  @doc false
  def verify_in_lots(task, work, plan, opts) do
    lead = %{task: task, work: work, plan: plan}

    if Integration.mechanical?(task, Session.verifier_agent_mode(opts)) and not loose_work?(work) do
      opts = Keyword.put(opts, :lot_lead, task)

      lot_guarded(task, fn ->
        run_members([lead | lot_companions(task, opts)], opts)
      end)
    else
      Worker.run_and_judge(work, :verifier, plan, opts, &Worker.plan_in(&1, task, work, opts))
    end
  end

  # Work still loose in the areas means the builder's commit was refused: the plain path repeats it.
  defp loose_work?(work) do
    match?({:ok, [_ | _]}, Git.uncommitted(work.project.path, Enum.map(work.areas, & &1.path)))
  end

  defp lot_companions(lead, opts) do
    lead
    |> Integration.companions(Integration.limit(opts) - 1, Session.verifier_agent_mode(opts))
    |> Enum.flat_map(&companion_member(&1, opts))
  end

  defp companion_member(other, opts) do
    with {:ok, %{mode: :worktree, root: tree}} <- Workspace.for_task(other, :verifier, opts),
         work = put_in(other.project.path, tree),
         false <- loose_work?(work) do
      [%{task: other, work: work, plan: nil}]
    else
      _not_ready_or_loose -> []
    end
  end

  # An exception while the lot runs is the factory's failure, never a rejection. It is the lead's
  # job that carries it (a counted wall); when the lead is already settled the others are not
  # touched and the error is only logged.
  defp lot_guarded(lead, fun) do
    fun.()
  rescue
    exception ->
      if Repo.get!(Task, lead.id).status == :in_testing do
        Events.dispatch_start(%{task_id: lead.id, role: :verifier, model: "none"})

        case Walls.recover_from_exception(lead, :verifier, exception, __STACKTRACE__) do
          :reraise -> reraise exception, __STACKTRACE__
          outcome -> outcome
        end
      else
        Logger.error(
          "queue: a verification lot raised after the lead settled: " <>
            Exception.message(exception)
        )

        :ok
      end
  end

  defp run_members(members, opts) do
    {landed, pending} = Enum.split_with(members, &landed?(&1, opts))
    Enum.each(landed, &settle_landed(&1, opts))
    run_group(pending, opts)
  end

  defp run_group([], _opts), do: :ok
  defp run_group([member], opts), do: single(member, opts)
  defp run_group(members, opts), do: gate_lot(members, opts)

  # The interface gate of each screen member (FAB-404.12), BEFORE the chain: it is the detector
  # alone over the member's own tree, static, so it needs neither the battery slot nor the
  # exclusive gate. A member with a blocking finding leaves the lot and is verified alone by the
  # plain path (`single/2`: criteria, suite and gate, one full cycle); the others go on as a lot,
  # carrying the gate's result and note to their own cycle. A member is gated once: the halves of
  # a red top keep what they carry.
  defp gate_lot(members, opts) do
    {blocked, kept} = members |> Enum.map(&gated/1) |> Enum.split_with(&gate_blocked?/1)

    case one_by_one(blocked, opts) do
      :ok when length(kept) > 1 -> run_lot(kept, opts)
      :ok -> run_group(kept, opts)
      wall -> wall
    end
  end

  defp gated(%{gate: _} = member), do: member

  defp gated(member) do
    case InterfaceGate.verify(member.work) do
      :skip -> Map.merge(member, %{gate: [], gate_note: nil})
      {results, note} -> Map.merge(member, %{gate: results, gate_note: note})
    end
  end

  defp gate_blocked?(member), do: Enum.any?(member.gate, &(&1.state == :failed))

  # A wall one of them returns stops and is returned, as in `without_lot/4`.
  defp one_by_one(members, opts) do
    Enum.reduce_while(members, :ok, fn member, :ok ->
      case single(member, opts) do
        :ok -> {:cont, :ok}
        wall -> {:halt, wall}
      end
    end)
  end

  # Integrating is idempotent: a task whose commits are already on the main (the verifier died
  # between the fast-forward and the transition) is approved without a new battery.
  defp landed?(member, opts), do: Integration.landed?(opts[:main_root], member.task.code)

  defp settle_landed(member, opts) do
    main_root = opts[:main_root]
    {:ok, head} = main_head(main_root)
    reset_branch(member, head)

    results = [
      %{
        text: "its commits are already on the main",
        command: "git cherry main task/#{member.task.code}",
        state: :passed,
        refusal: nil,
        class: nil,
        rerun: false,
        implicit: true,
        output: "",
        exit_status: 0,
        mirror: false
      }
    ]

    note = "Integrated into #{Mainline.main_name(main_root)}: `#{head}` (already on the main)"
    settle_member(member, results, note, opts)
  end

  @doc false
  def main_head(main_root) do
    case Command.run(main_root, "git", ["rev-parse", "HEAD"]) do
      {:ok, %{code: 0, stdout: out}} -> {:ok, String.trim(out)}
      other -> {:error, other}
    end
  end

  defp single(member, opts) do
    {:ok, plan} =
      if member.plan, do: {:ok, member.plan}, else: Plan.plan(member.task, :verifier, opts)

    Worker.run_and_judge(
      member.work,
      :verifier,
      plan,
      opts,
      &Worker.plan_in(&1, member.task, member.work, opts)
    )
  end

  # The verdict of a member is recorded exactly as the plain path does: its own cycle, its own
  # dispatch (model "none"), its own start and stop events. What the interface gate could not
  # check rides the cycle's note through the same `:commit_retry_note` as the plain path.
  defp settle_member(member, results, integrated_note, opts) do
    Events.dispatch_start(%{task_id: member.task.id, role: :verifier, model: "none"})

    opts =
      if integrated_note,
        do: Keyword.put(opts, :pre_integrated, integrated_note),
        else: opts

    opts =
      case Map.get(member, :gate_note) do
        nil -> opts
        note -> Keyword.put(opts, :commit_retry_note, note)
      end

    Settle.finish(
      member.work,
      :verifier,
      Session.no_session_summary(results),
      %{model: "none", note: nil},
      DateTime.utc_now(),
      opts
    )
  end

  defp reset_branch(member, commit) do
    case Command.run(member.work.project.path, "git", ["reset", "--hard", commit]) do
      {:ok, %{code: 0}} ->
        :ok

      other ->
        Logger.warning(
          "queue: task #{member.task.code}: its branch stays behind the main: #{inspect(other)}"
        )
    end
  end

  defp run_lot(members, opts) do
    project_id = hd(members).task.project_id
    wt_opts = Workspace.worktree_opts(opts)

    guard = fn work -> Workspace.exclusively(project_id, opts, work) end

    case Integration.start(opts[:main_root], project_id, wt_opts, guard) do
      {:ok, bench, head} ->
        chain_lot(members, %{bench: bench, head: head}, opts)

      {:wait, :gate_busy, seconds} ->
        lot_wall(seconds, opts)

      {:error, reason} ->
        without_lot(members, "the integration bench could not be prepared", reason, opts)
    end
  end

  # The bench belongs to every task of the project, so a bench that cannot be prepared is not a
  # failure of the lead: no wall is counted, the bench is set aside to be rebuilt by the next lot,
  # and the group is verified one by one, as if it had no lot. A wall one of them returns stops
  # and is returned, as in `split_lot/2`.
  defp without_lot(members, motive, reason, opts) do
    Logger.warning("queue: #{motive}; the group is verified without a lot: #{inspect(reason)}")
    set_bench_aside(hd(members).task.project_id, opts)
    one_by_one(members, opts)
  end

  defp set_bench_aside(project_id, opts) do
    root = opts[:main_root]
    wt_opts = Workspace.worktree_opts(opts)

    aside = fn ->
      Worktree.detach(root, project_id, Integration.bench_code(), wt_opts)
    end

    case Workspace.exclusively(project_id, opts, aside) do
      {:ok, _aside} ->
        :ok

      other ->
        Logger.warning("queue: the integration bench could not be set aside: #{inspect(other)}")
    end
  end

  defp chain_lot(members, built, opts) do
    main_root = opts[:main_root]
    codes = Enum.map(members, & &1.task.code)

    case Integration.chain(built.bench, main_root, built.head, codes) do
      {:ok, %{chained: chained, conflicts: conflicts, top: top}} ->
        # `deferred` is not settled here: that task conflicts only with a neighbour not proven yet,
        # so it stays in `in_testing` for its own job, with no cycle and no event.
        by_code = Map.new(members, &{&1.task.code, &1})

        for %{code: code, files: files} <- conflicts do
          output = "conflict with the main in: " <> Enum.join(files, ", ")

          _ =
            settle_member(
              Map.fetch!(by_code, code),
              [Mainline.integration_failure(main_root, output)],
              nil,
              opts
            )
        end

        survivors = Enum.map(chained, &Map.put(Map.fetch!(by_code, &1.code), :link, &1))
        prove_lot(survivors, Map.put(built, :top, top), opts)

      {:error, reason} ->
        without_lot(members, "the chain of the lot failed", reason, opts)
    end
  end

  defp prove_lot(survivors, _built, opts) when length(survivors) < 2,
    do: run_group(survivors, opts)

  defp prove_lot(survivors, built, opts) do
    lists =
      Enum.map(survivors, fn member ->
        Enum.map(member.task.criteria, &MechanicalPass.mechanical_criterion/1)
      end)

    lead = Keyword.fetch!(opts, :lot_lead)

    # The chain may bring the lockfile of a task not integrated yet: the bench installs again.
    _ = Integration.refresh_setup(opts[:main_root], built, Workspace.worktree_opts(opts))

    case MechanicalPass.with_battery(lead, opts, fn ->
           Integration.run_criteria(lists, built.bench)
         end) do
      {:wall, seconds} ->
        lot_wall(seconds, opts)

      per_task ->
        proven =
          survivors
          |> Enum.zip(per_task)
          |> Enum.map(fn {member, results} -> {member, results ++ Map.get(member, :gate, [])} end)

        if Enum.all?(proven, &green?/1),
          do: integrate_lot(proven, built, opts),
          else: split_lot(survivors, opts)
    end
  end

  defp green?({member, results}) do
    match?(
      {:in_review, _, _},
      Judge.judge(:verifier, member.work, Session.no_session_summary(results))
    )
  end

  # No verdict comes out of a red top: each half is a lot of its own, the second one rebuilt on
  # the main the first one left.
  defp split_lot(survivors, opts) do
    {first, second} = Enum.split(survivors, div(length(survivors) + 1, 2))

    case run_group(first, opts) do
      :ok -> run_group(second, opts)
      wall -> wall
    end
  end

  # Under the exclusive gate: the loose management files are committed; if the main moved only in
  # `_management/` since the bench was built, the chain is rebuilt on it WITHOUT a new battery;
  # moved in code, the lot starts over (a wall counted on the lead). Then the main fast-forwards
  # to the top.
  defp integrate_lot(proven, built, opts) do
    main_root = opts[:main_root]
    lead = Keyword.fetch!(opts, :lot_lead)
    wt_opts = Workspace.worktree_opts(opts)
    gate_opts = Keyword.put_new(opts, :gate_attempts, Mainline.integration_gate_attempts())

    result =
      Workspace.exclusively(lead.project_id, gate_opts, fn ->
        Worktree.clear_stale_lock(main_root, wt_opts)

        with :ok <- Workspace.sync_management(main_root),
             {:ok, chain} <- current_chain(proven, built, lead, opts),
             {:ok, from} <- main_head(main_root),
             {:ok, hash} <- Worktree.fast_forward(main_root, "batch", chain.top) do
          record_lot(main_root, proven, from, chain.commits)
          {:ok, hash, chain.commits}
        end
      end)

    case result do
      {:ok, hash, commits} ->
        settle_lot(proven, hash, commits, opts)

      {:wait, :gate_busy, seconds} ->
        lot_wall(seconds, opts)

      {:wall, seconds} ->
        lot_wall(seconds, opts)

      {:error, :not_fast_forward} ->
        lot_wall(Mainline.integration_wall_seconds(), opts)

      {:moved, motive} ->
        Logger.warning("queue: task #{lead.id} - the integration hit a wall: " <> motive)
        lot_failure(Mainline.integration_wall_seconds(), motive, opts)

      {:error, reason} ->
        lot_error("the integration of the lot failed: " <> inspect(reason), opts)
    end
  end

  # The chain is linear: each member's commits sit between the previous member's and its own.
  defp record_lot(main_root, proven, from, commits) do
    Enum.reduce(proven, from, fn {member, _results}, previous ->
      to = Map.fetch!(commits, member.task.code)
      Mainline.record_range(main_root, member.task.code, previous, to)
      to
    end)
  end

  defp current_chain(proven, built, lead, opts) do
    main_root = opts[:main_root]
    commits = Map.new(proven, fn {member, _results} -> {member.task.code, member.link.commit} end)

    with {:ok, current} <- main_head(main_root) do
      cond do
        current == built.head ->
          {:ok, %{top: built.top, commits: commits}}

        management_only?(main_root, built.head, current) ->
          rebuild_chain(proven, lead, opts)

        true ->
          {:moved, "the main moved in code since the lot's chain was built"}
      end
    end
  end

  @doc false
  def management_only?(main_root, from, to) do
    case Integration.moved_paths(main_root, from, to) do
      {:ok, paths} -> Enum.all?(paths, &String.starts_with?(&1, "_management/"))
      _ -> false
    end
  end

  defp rebuild_chain(proven, lead, opts) do
    main_root = opts[:main_root]
    codes = Enum.map(proven, fn {member, _results} -> member.task.code end)

    with {:ok, bench, head} <-
           Integration.start(main_root, lead.project_id, Workspace.worktree_opts(opts)),
         {:ok, %{chained: chained, conflicts: [], deferred: [], top: top}} <-
           Integration.chain(bench, main_root, head, codes) do
      {:ok, %{top: top, commits: Map.new(chained, &{&1.code, &1.commit})}}
    else
      {:ok, _left_out} -> {:wall, Mainline.integration_wall_seconds()}
      error -> error
    end
  end

  # The main already has the lot. From here a fall is harmless: the next job finds the commits
  # on the main and approves without a battery. The branches move only now, and the cycles follow.
  defp settle_lot(proven, hash, commits, opts) do
    if lot_hook(opts) == :crash do
      :ok
    else
      main_root = opts[:main_root]

      note =
        "Integrated into #{Mainline.main_name(main_root)}: `#{hash}` (batch of #{length(proven)})"

      for {member, results} <- proven do
        reset_branch(member, Map.fetch!(commits, member.task.code))
        _ = settle_member(member, results, note, opts)
      end

      :ok
    end
  end

  # A seam for tests: called once the main has the lot; `:crash` stops before any transition.
  defp lot_hook(opts) do
    case Keyword.get(opts, :after_ff) do
      fun when is_function(fun, 0) -> fun.()
      _none -> :go
    end
  end

  # Nothing was judged: the lead's job goes back to the queue (no transition, no attempt). The
  # stop event is the lead's, and only if the lead was not settled in the meantime.
  defp lot_wall(seconds, opts) do
    lead = Keyword.fetch!(opts, :lot_lead)

    if Repo.get!(Task, lead.id).status == :in_testing do
      Events.dispatch_start(%{task_id: lead.id, role: :verifier, model: "none"})

      Events.dispatch_stop(%{
        task_id: lead.id,
        outcome: {:wall, :integration},
        turns: 0,
        spent_usd: 0.0
      })
    end

    {:wall, seconds}
  end

  defp lot_error(motive, opts),
    do: lot_failure(Mainline.integration_error_wall_seconds(), motive, opts)

  defp lot_failure(seconds, motive, opts) do
    lead = Keyword.fetch!(opts, :lot_lead)

    case Walls.integration_wall(lead, :verifier, seconds, motive) do
      {:halt, reason} ->
        Walls.halt_integration(lead, reason)
        :ok

      {:wall, seconds} ->
        lot_wall(seconds, opts)
    end
  end
end
