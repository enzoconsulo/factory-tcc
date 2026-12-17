defmodule Factory.Provider.ClaudeCLI.RealTransportTest do
  # FAB-305.4 (R-F1), the probe by the REAL path: one real `claude -p` session, the cheapest
  # model of the fork, one `run` call answered by a double that takes 75 s. Without `timeout` in
  # the server entry of `--mcp-config` the CLI closes the connection at 60.0 s ("The operation
  # timed out.") and the server's work goes on with nobody to receive it; with it, the call comes
  # back with the double's text.
  #
  # Costs cents and uses the `claude` of the PATH: excluded from the plain `mix test`
  # (`test/test_helper.exs`); `mix test --only real_cli test/factory/provider/claude_cli/real_transport_test.exs`
  # runs it.
  use ExUnit.Case, async: false

  alias Factory.Provider.ClaudeCLI
  alias Factory.Provider.ClaudeCLI.ToolServer
  alias Factory.Provider.Request
  alias Factory.Tools.Command

  @moduletag :real_cli
  @moduletag timeout: 300_000

  @marker "PROBE-75-DONE"
  @wait_ms 75_000

  setup do
    base = Path.join(System.tmp_dir!(), "real-transport-#{System.unique_integer([:positive])}")
    root = Path.join(base, "project")
    File.mkdir_p!(root)
    on_exit(fn -> File.rm_rf(base) end)
    %{root: root}
  end

  def forward(name, measurements, metadata, pid),
    do: send(pid, {:telemetry, name, measurements, metadata})

  test "a 75 s `run` call comes back to the model, not abandoned", %{root: root} do
    id = "real-transport-#{System.unique_integer([:positive])}"
    :telemetry.attach(id, [:factory, :tool_server, :abandoned], &__MODULE__.forward/4, self())
    on_exit(fn -> :telemetry.detach(id) end)

    {:ok, calls} = Agent.start_link(fn -> [] end)

    double = fn args, _root ->
      start = System.monotonic_time(:millisecond)
      Process.sleep(@wait_ms)
      elapsed = System.monotonic_time(:millisecond) - start
      Agent.update(calls, &[{args, elapsed} | &1])
      {:ok, %{code: 0, stdout: @marker, reason: :normal}}
    end

    # `read` keeps the server up on a platform where `run` is not served (it is only on native
    # Windows, where the CLI's own Bash has no sandbox); the probe asserts `run` was called.
    tools = %{"run" => double, "read" => fn _, _ -> {:ok, "nothing here"} end}

    prompt =
      "Call the tool mcp__factory__run exactly once, with program \"probe\" and no args. " <>
        "It takes about 75 seconds: wait for it. Then answer with the exact text it returned " <>
        "and nothing else."

    request = %Request{
      role: "builder",
      model: "haiku-4.5",
      vocabulary: ["run", "read"],
      max_turns: 4,
      messages: [%{role: :user, content: prompt}]
    }

    started = System.monotonic_time(:millisecond)

    result =
      ClaudeCLI.chat(request,
        root: root,
        tools: tools,
        run_prefixes: ["probe"],
        max_actions: 3,
        timeout: 240_000
      )

    duration = System.monotonic_time(:millisecond) - started

    IO.puts(
      "\n[real_cli] claude #{cli_version()} | session #{duration} ms | " <>
        "client limit #{ToolServer.call_timeout_ms()} ms | result: #{summary(result)}"
    )

    assert {:ok, response} = result
    assert [{_args, elapsed}] = Agent.get(calls, & &1)
    assert elapsed >= @wait_ms
    refute_received {:telemetry, [:factory, :tool_server, :abandoned], _, _}

    text = response.final_text || Enum.map_join(response.blocks, "\n", &(&1[:text] || ""))
    assert text =~ @marker
    refute text =~ "timed out"
  end

  defp summary({:ok, response}) do
    "ok, cost #{inspect(response.usage.reported_cost_usd)} USD, final #{inspect(response.final_text)}"
  end

  defp summary(other), do: inspect(other, limit: 20)

  # Through `Command`: on Windows the CLI is a `claude.cmd`, which `System.cmd/3` cannot start.
  defp cli_version do
    case Command.run(File.cwd!(), ClaudeCLI.executable(), ["--version"]) do
      {:ok, %{code: 0, stdout: out}} -> String.trim(out)
      _ -> "unknown"
    end
  end
end
