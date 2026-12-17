# Counts what `file_server_2` receives during a whole `mix test`, grouped by the `lib/` frame
# nearest the top of the sender's stack (FAB-503.5). Off by default: `test_helper.exs` loads it
# only when FILE_SERVER_CENSUS names the report file. An `.exs`, so it is never compiled into
# the test build.
#
# The sender is sampled when the trace message arrives: a caller blocked in `gen_server.call`
# still shows the frame that called `:file`. A caller that already got its answer is counted as
# "(returned before sampling)" — those are the calls that found the queue empty.
defmodule Factory.Test.FileServerCensus do
  @moduledoc false

  def start(report) do
    server = Process.whereis(:file_server_2)
    table = :ets.new(__MODULE__, [:set, :public, write_concurrency: true])
    {:ok, modules} = :application.get_key(:factory, :modules)
    own = MapSet.new(modules)
    tracer = spawn(fn -> tracer_init(table, own) end)
    sampler = spawn(fn -> sampler(server, table) end)
    # A trace session of its own (OTP 27): the tests that count the server's calls with the
    # legacy `:erlang.trace/3` take the process' single legacy tracer and do not stop this one.
    session = :trace.session_create(__MODULE__, tracer, [])
    1 = :trace.process(session, server, true, [:receive])

    ExUnit.after_suite(fn _result ->
      ref = :trace.delivered(session, server)

      receive do
        {:trace_delivered, ^server, ref2} when ref2 == ref -> :ok
      after
        5_000 -> :ok
      end

      send(tracer, {:flush, self()})

      receive do
        :flushed -> :ok
      after
        60_000 -> :ok
      end

      :trace.session_destroy(session)
      Process.exit(sampler, :kill)
      File.write!(report, render(table))
    end)
  end

  defp tracer_init(table, own) do
    Process.flag(:priority, :high)
    Process.put(:own, own)
    tracer(table)
  end

  defp tracer(table) do
    receive do
      {:trace, _server, :receive, {:"$gen_call", {pid, _tag}, request}} ->
        bump(table, {:total})
        bump(table, {:op, op(request)})
        bump(table, {:caller, caller(pid)})
        tracer(table)

      {:trace, _server, :receive, _other} ->
        bump(table, {:other})
        tracer(table)

      {:flush, from} ->
        send(from, :flushed)
    end
  end

  defp sampler(server, table) do
    case Process.info(server, :message_queue_len) do
      {:message_queue_len, len} ->
        max = :ets.lookup_element(table, {:max_queue}, 2, 0)
        if len > max, do: :ets.insert(table, {{:max_queue}, len})

      nil ->
        :ok
    end

    Process.sleep(20)
    sampler(server, table)
  end

  defp bump(table, key), do: :ets.update_counter(table, key, 1, {key, 0})

  defp op(request) when is_tuple(request), do: elem(request, 0)
  defp op(request), do: request

  defp caller(pid) do
    case Process.info(pid, :current_stacktrace) do
      {:current_stacktrace, frames} -> classify(frames)
      nil -> "(sender dead before sampling)"
    end
  end

  defp classify(frames) do
    waiting? = Enum.any?(frames, fn {m, _f, _a, _loc} -> m in [:gen, :gen_server, :file] end)

    own = Process.get(:own)
    via = Enum.find(frames, &elixir_frame?/1)
    via = if via, do: " <- " <> describe(via), else: ""

    cond do
      not waiting? -> "(returned before sampling)"
      frame = Enum.find(frames, &own?(&1, own)) -> "lib " <> describe(frame) <> via
      frame = Enum.find(frames, &from?(&1, "test/")) -> "test #{file(frame)}" <> via
      true -> "other" <> via
    end
  end

  defp own?({m, _f, _a, _loc}, own), do: MapSet.member?(own, m)

  defp from?({_m, _f, _a, loc}, prefix),
    do: String.starts_with?(to_string(loc[:file] || ""), prefix)

  defp elixir_frame?({m, _f, _a, _loc}), do: String.starts_with?(Atom.to_string(m), "Elixir.")

  defp file({_m, _f, _a, loc}), do: to_string(loc[:file])

  defp describe({m, f, a, loc}) do
    "#{inspect(m)}.#{f}/#{a} (#{loc[:file]}:#{loc[:line]})"
  end

  defp render(table) do
    rows = :ets.tab2list(table)

    total =
      Enum.find_value(rows, 0, fn
        {{:total}, n} -> n
        _ -> nil
      end)

    other =
      Enum.find_value(rows, 0, fn
        {{:other}, n} -> n
        _ -> nil
      end)

    max =
      Enum.find_value(rows, 0, fn
        {{:max_queue}, n} -> n
        _ -> nil
      end)

    section = fn kind ->
      rows
      |> Enum.filter(&match?({{^kind, _}, _}, &1))
      |> Enum.sort_by(&elem(&1, 1), :desc)
      |> Enum.map_join("\n", fn {{_, key}, n} -> "#{n}\t#{key}" end)
    end

    """
    gen_calls: #{total}
    other messages: #{other}
    max queue (sampled every 20 ms): #{max}

    ## by operation
    #{section.(:op)}

    ## by caller
    #{section.(:caller)}
    """
  end
end
