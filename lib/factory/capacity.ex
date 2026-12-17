defmodule Factory.Capacity do
  @moduledoc """
  How many agents the machine holds in flight (FAB-503.4).

  `plan/2` is pure: from the machine (`%{ram_mb, cores}`) and the configuration it derives
  `%{builders, reviewers}`:

      sessions  = floor((ram_mb − reserve_mb) / session_mb)
      builders  = ceil(sessions × 2/3), between 1 and the ceiling, and at most 2 × cores
      reviewers = sessions − builders, between 1 and builders

  `memory_room/2` is the autopilot's admission reducer: how many MORE sessions fit in the free
  memory now, above `free_floor_mb` (default 1000).

  The defaults (`reserve_mb` 3500, `session_mb` 1200, `ceiling` 12) give today's rule on 8 GB
  (2 and 1) and 7 and 3 on 16 GB. They are overridden by `config :factory, Factory.Capacity`.

  `apply/1` runs once at boot (this module is a child of `Factory.Application`, right after
  Oban): it reads the machine through `:memsup`, stores the plan (read by
  `Factory.Tasks.Scheduler.default_max_builders/0` through `current/0`) and scales the Oban
  `builder` and `reviewer` queues (not in the quiet mode of `Factory.Quiet`: there is no queue).
  The `verifier` queue is never scaled: the lot's integration bench is one per project, without
  a lock of its own, and two verifier jobs of the same project would share it.

  `config :factory, :max_builders` is `:auto` (the plan above) or an integer — which is what
  `FACTORY_MAX_BUILDERS` sets in `config/runtime.exs` — and an integer still rules: builders and
  reviewers both get it, as before this module.
  """

  require Logger

  @type machine :: %{ram_mb: pos_integer(), cores: pos_integer()}
  @type plan :: %{builders: pos_integer(), reviewers: pos_integer()}

  @defaults [reserve_mb: 3_500, session_mb: 1_200, ceiling: 12, free_floor_mb: 1_000]

  # The widths the Oban queues boot with in `config/config.exs` (the 8 GB plan), before
  # `apply/1` scales them; also the plan when the machine cannot be read.
  @boot_plan %{builders: 2, reviewers: 1}

  @scaled_queues [:builder, :reviewer]

  # The slot of `heavy/2` this process holds, and how often a waiting caller looks again.
  @heavy_key {__MODULE__, :heavy_slot}
  @heavy_poll_ms 500

  @doc false
  def child_spec(opts) do
    %{id: __MODULE__, start: {__MODULE__, :start_link, [opts]}, restart: :transient}
  end

  @doc "Runs `apply/1` once under the supervisor and leaves no process behind."
  @spec start_link(keyword()) :: :ignore
  def start_link(opts) do
    _ = apply(opts)
    :ignore
  end

  @doc "The plan used when the machine cannot be read; the queues boot with these widths."
  @spec boot_plan() :: plan()
  def boot_plan, do: @boot_plan

  @doc """
  Builders and reviewers for `machine`. `opts` (`:reserve_mb`, `:session_mb`, `:ceiling`)
  override `config :factory, Factory.Capacity`, which overrides the defaults.
  """
  @spec plan(machine(), keyword()) :: plan()
  def plan(%{ram_mb: ram_mb, cores: cores}, opts \\ []) do
    config = config(opts)
    sessions = max(div(ram_mb - config[:reserve_mb], config[:session_mb]), 0)

    builders =
      (sessions * 2)
      |> ceil_div(3)
      |> min(config[:ceiling])
      |> min(2 * cores)
      |> max(1)

    reviewers = (sessions - builders) |> min(builders) |> max(1)

    %{builders: builders, reviewers: reviewers}
  end

  @doc """
  Computes the plan, stores it and scales the `builder` and `reviewer` queues.

  Options (for the tests): `:machine` (a `t:machine/0` or `:unknown`; default `machine/0`),
  `:scale` (`fn queue, limit -> ... end`; default `Oban.scale_queue/2` on the instance named by
  `:oban`, default `Oban`). A scaler that fails —
  the suite's manual Oban has no running queue — is logged and does not stop the plan.
  """
  @spec apply(keyword()) :: plan()
  def apply(opts \\ []) do
    plan =
      case Application.get_env(:factory, :max_builders, :auto) do
        cap when is_integer(cap) -> %{builders: cap, reviewers: cap}
        _auto -> opts |> Keyword.get_lazy(:machine, &machine/0) |> plan_for()
      end

    Application.put_env(:factory, :capacity_plan, plan)

    # The quiet mode (`Factory.Quiet`, a command line) starts Oban with no queue: nothing to scale.
    if not Factory.Quiet.enabled?() do
      scale =
        Keyword.get_lazy(opts, :scale, fn -> oban_scaler(Keyword.get(opts, :oban, Oban)) end)

      Enum.each(@scaled_queues, &safe_scale(scale, &1, Map.fetch!(plan, plural(&1))))
    end

    plan
  end

  @doc """
  How many MORE sessions fit in `free_mb` of free memory now (the autopilot's admission
  reducer): `floor((free_mb − free_floor_mb) / session_mb)`, never below 0. `opts`
  (`:free_floor_mb`, `:session_mb`) override `config :factory, Factory.Capacity`.
  """
  @spec memory_room(integer(), keyword()) :: non_neg_integer()
  def memory_room(free_mb, opts \\ []) do
    config = config(opts)
    max(div(free_mb - config[:free_floor_mb], config[:session_mb]), 0)
  end

  @doc """
  Is `free_mb` below `free_floor_mb` (default 1000)? The memory the machine keeps for itself is
  already being eaten: what dies now may have died of it. `opts` as in `memory_room/2`.
  """
  @spec below_floor?(integer(), keyword()) :: boolean()
  def below_floor?(free_mb, opts \\ []), do: free_mb < config(opts)[:free_floor_mb]

  @doc """
  The free memory now, as the commands of the machine read it: the `:free_memory` option (a
  0-arity function), else `config :factory, :machine_free_memory` (a function, or `:unknown`,
  which the suite sets so the host's memory never decides its tests), else `free_mb/0`.
  """
  @spec machine_free_mb(keyword()) :: integer() | :unknown
  def machine_free_mb(opts \\ []) do
    reader =
      Keyword.get_lazy(opts, :free_memory, fn ->
        Application.get_env(:factory, :machine_free_memory, &free_mb/0)
      end)

    with reader when is_function(reader, 0) <- reader,
         free when is_integer(free) <- reader.() do
      free
    else
      _unknown -> :unknown
    end
  end

  @doc """
  Runs `fun` under the machine's gate for HEAVY commands (FAB-503.7): the project suite and the
  criteria (`Factory.Criteria`), the verifier's install (`Factory.Queue.Setup`), an agent's
  installer (`Factory.Queue.ManagedInstall`) and the verification's app server
  (`Factory.Milestone.Server`).

  The width is `max(memory_room(free), 1)`, read when entering: with room they run side by
  side as before, with the memory tight one at a time. Never 0, so someone always runs; whoever
  waits neither fails nor spends an attempt, it only starts later (it looks again every
  `:poll_ms`, default 500). Free memory unknown (`machine_free_mb/1`): no gate. A process that
  already holds a slot enters again without waiting (the app server's criteria). The slots are
  `:global` locks of this VM, released when their holder dies; a width that shrank while slots
  were held lets the holders finish, it never cuts them.

  `opts`: `:free_memory` (see `machine_free_mb/1`), `:poll_ms`, `:deadline` (a
  `System.monotonic_time(:millisecond)`: a caller still waiting past it gives up and `heavy/2`
  returns `:deadline` without running `fun`), and those of `memory_room/2`.
  """
  @spec heavy((-> result), keyword()) :: result | :deadline when result: term()
  def heavy(fun, opts \\ []) do
    if Process.get(@heavy_key) do
      fun.()
    else
      case machine_free_mb(opts) do
        :unknown -> fun.()
        _known -> hold_slot(fun, opts)
      end
    end
  end

  defp hold_slot(fun, opts) do
    case take_slot(opts) do
      nil ->
        :deadline

      slot ->
        Process.put(@heavy_key, slot)

        try do
          fun.()
        after
          Process.delete(@heavy_key)
          :global.del_lock(slot, [node()])
        end
    end
  end

  defp take_slot(opts) do
    width =
      case machine_free_mb(opts) do
        :unknown -> 1
        free -> max(memory_room(free, opts), 1)
      end

    taken =
      Enum.find_value(0..(width - 1)//1, fn index ->
        slot = {{__MODULE__, :heavy, index}, self()}
        if :global.set_lock(slot, [node()], 0), do: slot
      end)

    deadline = Keyword.get(opts, :deadline)

    cond do
      taken ->
        taken

      deadline && System.monotonic_time(:millisecond) >= deadline ->
        nil

      true ->
        Process.sleep(Keyword.get(opts, :poll_ms, @heavy_poll_ms))
        take_slot(opts)
    end
  end

  @doc """
  The free memory now, in MB (`:memsup`: the available memory when the OS reports it, else the
  free memory). `:unknown` when it cannot be read.
  """
  @spec free_mb() :: non_neg_integer() | :unknown
  def free_mb do
    {:ok, _} = Application.ensure_all_started(:os_mon)
    data = :memsup.get_system_memory_data()
    bytes = Keyword.get(data, :available_memory) || Keyword.get(data, :free_memory)
    if is_integer(bytes) and bytes >= 0, do: div(bytes, 1024 * 1024), else: :unknown
  catch
    _, _ -> :unknown
  end

  @doc "The stored plan, or `boot_plan/0` before `apply/1` has run."
  @spec current() :: plan()
  def current, do: Application.get_env(:factory, :capacity_plan, @boot_plan)

  @doc """
  The machine as `plan/2` reads it: total RAM in MB (`:memsup`, the same `:os_mon` the
  `Worktree` uses for the disk) and logical cores. `:unknown` when the RAM cannot be read.
  """
  @spec machine() :: machine() | :unknown
  def machine do
    {:ok, _} = Application.ensure_all_started(:os_mon)
    data = :memsup.get_system_memory_data()
    bytes = Keyword.get(data, :system_total_memory) || Keyword.get(data, :total_memory)

    if is_integer(bytes) and bytes > 0,
      do: %{ram_mb: div(bytes, 1024 * 1024), cores: cores()},
      else: :unknown
  catch
    _, _ -> :unknown
  end

  defp config(opts) do
    @defaults
    |> Keyword.merge(Application.get_env(:factory, __MODULE__, []))
    |> Keyword.merge(opts)
  end

  defp plan_for(:unknown) do
    Logger.warning("capacity: the machine could not be read; using #{inspect(@boot_plan)}")
    @boot_plan
  end

  defp plan_for(machine), do: plan(machine)

  defp cores do
    Enum.find_value(
      [:logical_processors_available, :logical_processors],
      System.schedulers_online(),
      fn key ->
        case :erlang.system_info(key) do
          n when is_integer(n) and n > 0 -> n
          _unknown -> nil
        end
      end
    )
  end

  defp safe_scale(scale, queue, limit) do
    scale.(queue, limit)
  rescue
    error -> Logger.debug("capacity: #{queue} not scaled to #{limit}: #{inspect(error)}")
  catch
    kind, reason -> Logger.debug("capacity: #{queue} not scaled: #{inspect({kind, reason})}")
  end

  # A producer only listens for signals after its `handle_continue`; right after Oban starts (the
  # boot) a scale signal sent before that is lost. `check_queue/2` is a call to the producer, so
  # it returns only once the producer is listening.
  defp oban_scaler(oban) do
    fn queue, limit ->
      _ = Oban.check_queue(oban, queue: queue)
      Oban.scale_queue(oban, queue: queue, limit: limit)
    end
  end

  defp plural(:builder), do: :builders
  defp plural(:reviewer), do: :reviewers

  defp ceil_div(n, d), do: div(n + d - 1, d)
end
