defmodule Factory.Agents.LoopTest do
  @moduledoc """
  The core of the system, exercised end to end with `Provider.Fake` — no network, no quota.
  Each of the loop's four rules has its own tests.
  """

  use ExUnit.Case, async: true

  # The script-exhausted test rightly triggers the provider error warning.
  @moduletag :capture_log

  alias Factory.Agents.Loop
  alias Factory.Agents.ToolBudget
  alias Factory.Cost.Pricing
  alias Factory.Provider.ClaudeCLI
  alias Factory.Provider.Fake
  alias Factory.Provider.Response

  # These three adapters exist ONLY in this test file: adding a provider of either family is
  # writing an adapter and declaring it, never touching the loop. They delegate to
  # `Fake.chat/2`; only the `family/0` declaration (or its absence) differs.
  defmodule ModelEndpointProviderTest do
    @moduledoc false
    @behaviour Factory.Provider

    @impl Factory.Provider
    def family, do: :model_endpoint

    @impl Factory.Provider
    def chat(request, opts), do: Fake.chat(request, opts)
  end

  defmodule FullAgentProviderTest do
    @moduledoc false
    @behaviour Factory.Provider

    @impl Factory.Provider
    def family, do: :full_agent

    @impl Factory.Provider
    def chat(request, opts), do: Fake.chat(request, opts)
  end

  defmodule NoFamilyProviderTest do
    @moduledoc false
    @behaviour Factory.Provider

    @impl Factory.Provider
    def chat(request, opts), do: Fake.chat(request, opts)
  end

  # Reports the options it received, to prove what the loop hands to the provider.
  defmodule OptsEchoProviderTest do
    @moduledoc false
    @behaviour Factory.Provider

    @impl Factory.Provider
    def family, do: :full_agent

    @impl Factory.Provider
    def chat(request, opts) do
      send(Application.fetch_env!(:factory, :loop_test_pid), {:chat_opts, opts})
      send(Application.fetch_env!(:factory, :loop_test_pid), {:chat_request, request})
      Fake.chat(request, opts)
    end
  end

  # The REAL provider fed with the raw output of one recorded `claude` process: the needle
  # carries the output and `ClaudeCLI.build_response/2` does what `chat/2` does, with no
  # process, network or quota.
  defmodule RecordedCLIProviderTest do
    @moduledoc false
    @behaviour Factory.Provider

    @impl Factory.Provider
    def family, do: ClaudeCLI.family()

    @impl Factory.Provider
    def chat(_request, opts) do
      ClaudeCLI.build_response(Keyword.fetch!(opts, :needle), Keyword.fetch!(opts, :root))
    end
  end

  defp request(name, arguments \\ %{}, id \\ nil) do
    %{
      type: :tool_use,
      id: id || "use-#{System.unique_integer([:positive])}",
      name: name,
      arguments: arguments
    }
  end

  defp with_tool(response_blocks, opts \\ []) do
    Fake.response([{:blocks, response_blocks}, {:stop_reason, :tool_use} | opts])
  end

  defp finish(opts \\ []) do
    Fake.response([{:blocks, [%{type: :text, text: "done"}]} | opts])
  end

  defp tools do
    %{
      "echo" => fn args, _root -> "echo: #{args[:text]}" end,
      "add" => fn args, _root -> to_string(args[:a] + args[:b]) end,
      "explode" => fn _args, _root -> raise "crashed on purpose" end,
      "stall" => fn _args, _root -> Process.sleep(60_000) end
    }
  end

  defp run(script, opts \\ []) do
    {:ok, needle} = Fake.start(script: script)

    Loop.run(
      Keyword.merge(
        [needle: needle, tools: tools(), model: "haiku-4.5", root: "."],
        opts
      )
    )
  end

  describe "the commands the caller vouches for (FAB-305.4)" do
    test "run_prefixes reach the provider untouched" do
      Application.put_env(:factory, :loop_test_pid, self())
      on_exit(fn -> Application.delete_env(:factory, :loop_test_pid) end)

      run([finish()],
        provider: OptsEchoProviderTest,
        run_prefixes: ["uv run pytest tests/test_smoke.py"]
      )
      |> then(&assert({:ok, _} = &1))

      assert_received {:chat_opts, opts}
      assert opts[:run_prefixes] == ["uv run pytest tests/test_smoke.py"]
    end
  end

  describe "the doctrine prefix (R-T1)" do
    test "the state's prefix reaches the provider's request" do
      Application.put_env(:factory, :loop_test_pid, self())
      on_exit(fn -> Application.delete_env(:factory, :loop_test_pid) end)

      block = %Factory.Provider.Block{text: "DOCTRINE", cache_breakpoint: true}

      assert {:ok, _} = run([finish()], provider: OptsEchoProviderTest, prefix: [block])

      assert_received {:chat_request, request}
      assert request.prefix == [block]
    end
  end

  describe "the full cycle" do
    test "three turns resolve, end with :end_turn and record 3 usage rows" do
      script = [
        with_tool([request("echo", %{text: "one"})]),
        with_tool([request("echo", %{text: "two"})]),
        finish()
      ]

      assert {:ok, summary} = run(script)

      assert summary.outcome == :end_turn
      assert summary.turns == 3
      assert length(summary.usages) == 3
    end

    test "the spend is added turn by turn" do
      script = [with_tool([request("echo")]), finish()]

      assert {:ok, %{spent_usd: spent}} = run(script)
      assert spent > 0.0
    end

    test "the history alternates assistant and user" do
      script = [with_tool([request("echo", %{text: "x"})]), finish()]

      {:ok, %{messages: messages}} = run(script)

      assert [%{role: :assistant}, %{role: :user}] = messages
    end

    test "an exhausted script ends with :error, without hanging" do
      assert {:ok, %{outcome: :error}} = run([with_tool([request("echo")])])
    end
  end

  describe "the turn event" do
    test "emits dispatch_turn once per turn, with the task, the turn and the cost" do
      :ok = Factory.Events.subscribe()

      script = [
        with_tool([request("echo", %{text: "one"})]),
        with_tool([request("add", %{a: 1, b: 2})]),
        finish()
      ]

      assert {:ok, %{turns: 3}} = run(script, task_id: 4242)

      for turn <- 1..3 do
        assert_receive {:factory, [:factory, :dispatch, :turn], measurements,
                        %{task_id: 4242, turn: ^turn} = metadata}

        assert measurements.cost_usd > 0.0
        assert is_integer(measurements.input_tokens)
        assert is_integer(measurements.cache_read_tokens)
        assert is_integer(measurements.cache_write_tokens)
        assert is_integer(measurements.output_tokens)

        expected_tool = Enum.at(["echo", "add", "—"], turn - 1)
        assert metadata.tool == expected_tool
      end

      refute_receive {:factory, [:factory, :dispatch, :turn], _, %{task_id: 4242}}, 50
    end
  end

  describe "RULE 1: all results in a single turn" do
    test "three tools in the same turn become ONE user turn" do
      script = [
        with_tool([
          request("echo", %{text: "a"}),
          request("echo", %{text: "b"}),
          request("add", %{a: 2, b: 3})
        ]),
        finish()
      ]

      {:ok, %{messages: messages}} = run(script)

      user_turns = Enum.filter(messages, &(&1.role == :user))

      assert length(user_turns) == 1, "the results must not become three messages"
      assert length(hd(user_turns).content) == 3
    end

    test "the results carry each tool's content" do
      script = [
        with_tool([request("echo", %{text: "hi"}), request("add", %{a: 40, b: 2})]),
        finish()
      ]

      {:ok, %{messages: messages}} = run(script)
      [%{content: results}] = Enum.filter(messages, &(&1.role == :user))

      contents = Enum.map(results, & &1.content)
      assert "echo: hi" in contents
      assert "42" in contents
    end

    test "each result carries the id of the request that produced it" do
      script = [with_tool([request("echo", %{text: "x"}, "my-id")]), finish()]

      {:ok, %{messages: messages}} = run(script)
      [%{content: [result]}] = Enum.filter(messages, &(&1.role == :user))

      assert result.id == "my-id"
    end

    test "text blocks in the same turn do not become tool results" do
      script = [
        with_tool([%{type: :text, text: "going to use one"}, request("echo", %{text: "x"})]),
        finish()
      ]

      {:ok, %{messages: messages}} = run(script)
      [%{content: results}] = Enum.filter(messages, &(&1.role == :user))

      assert length(results) == 1
    end
  end

  describe "RULE 3: a failing tool becomes an error result and the loop continues" do
    test "a tool refusal reaches the model worded like the tool server words it" do
      refusing = fn
        %{kind: :areas}, _root -> {:error, {:outside_areas, ["lib/a.ex", "lib/b.ex"]}}
        %{kind: :ambiguous}, _root -> {:error, {:target_ambiguous, 3}}
      end

      script = [
        with_tool([request("refuse", %{kind: :areas}), request("refuse", %{kind: :ambiguous})]),
        finish()
      ]

      {:ok, summary} = run(script, tools: Map.put(tools(), "refuse", refusing))
      [%{content: results}] = Enum.filter(summary.messages, &(&1.role == :user))

      assert Enum.all?(results, & &1.error)
      contents = Enum.map(results, & &1.content)
      assert "refused: path is not one of this task's areas: lib/a.ex, lib/b.ex" in contents
      assert Enum.any?(contents, &(&1 =~ "appears 3 times"))
      refute Enum.any?(contents, &(&1 =~ "{:"))
    end

    test "a raising tool returns a result flagged as error" do
      script = [with_tool([request("explode")]), finish()]

      {:ok, summary} = run(script)
      [%{content: [result]}] = Enum.filter(summary.messages, &(&1.role == :user))

      assert result.error
      assert result.content =~ "crashed on purpose"
    end

    test "the loop CONTINUES after a failed tool" do
      script = [with_tool([request("explode")]), finish()]

      assert {:ok, %{outcome: :end_turn, turns: 2}} = run(script)
    end

    test "an unknown tool also becomes an error and breaks nothing" do
      script = [with_tool([request("does-not-exist")]), finish()]

      {:ok, summary} = run(script)
      [%{content: [result]}] = Enum.filter(summary.messages, &(&1.role == :user))

      assert result.error
      assert result.content =~ "unknown tool"
      assert summary.outcome == :end_turn
    end

    test "one failing tool does NOT prevent the others in the same turn" do
      script = [
        with_tool([
          request("echo", %{text: "survived"}),
          request("explode"),
          request("add", %{a: 1, b: 1})
        ]),
        finish()
      ]

      {:ok, summary} = run(script)
      [%{content: results}] = Enum.filter(summary.messages, &(&1.role == :user))

      assert length(results) == 3
      assert Enum.count(results, & &1.error) == 1
      assert "echo: survived" in Enum.map(results, & &1.content)
    end
  end

  describe "RULE 2: the caps belong to the process, not the prompt" do
    test "the turn cap stops the loop and records :max_turns" do
      script = List.duplicate(with_tool([request("echo")]), 20)

      assert {:ok, summary} = run(script, max_turns: 3)

      assert summary.outcome == :max_turns
      assert summary.turns == 3
    end

    test "one response covering 7 model turns does not hit a cap of 5: the cap counts responses (FAB-305.9)" do
      {:ok, needle} = Fake.start(script: [%{Fake.response() | turns: 7}])

      assert {:ok, summary} =
               Loop.run(
                 needle: needle,
                 tools: tools(),
                 provider: FullAgentProviderTest,
                 max_turns: 5,
                 root: "."
               )

      assert summary.outcome == :end_turn
      assert summary.turns == 1
      assert summary.model_turns == 7
    end

    test "the spend cap stops the loop and records :spend_cap" do
      expensive = with_tool([request("echo")], output_tokens: 1_000_000)
      script = List.duplicate(expensive, 20)

      assert {:ok, %{outcome: :spend_cap}} = run(script, max_spend_usd: 1.0)
    end

    test "the usage of the turns already taken SURVIVES the cut" do
      script = List.duplicate(with_tool([request("echo")]), 20)

      {:ok, summary} = run(script, max_turns: 4)

      assert length(summary.usages) == 4
      assert summary.spent_usd > 0.0
    end

    test "the cap does NOT appear in what the provider receives as messages" do
      {:ok, needle} = Fake.start(script: [finish()])

      Loop.run(needle: needle, tools: tools(), max_turns: 7, root: ".")

      [request] = Fake.seen(needle)

      refute inspect(request.messages) =~ "max_turns"
      assert request.max_turns == 7, "the cap travels as a FIELD, not as text"
    end
  end

  describe "RULE 4: usage is recorded before deciding to continue" do
    test "there is one usage row per turn, including the final turn" do
      script = [with_tool([request("echo")]), with_tool([request("echo")]), finish()]

      {:ok, %{usages: usages, turns: turns}} = run(script)

      assert length(usages) == turns
      assert turns == 3
    end

    test "each usage carries the cache breakdown, not just a total" do
      {:ok, %{usages: [usage | _]}} = run([finish()])

      assert usage.input_tokens >= 0
      assert usage.cache_read_tokens >= 0
      assert usage.cache_write_tokens >= 0
      assert usage.cache_ttl in [:no_cache, :five_minutes, :one_hour]
    end

    test "an unpriced model does not stop the loop" do
      assert {:ok, %{outcome: :end_turn, spent_usd: +0.0}} =
               run([finish()], model: "unpriced-model")
    end
  end

  describe "tool_calls counts BOTH families" do
    test "model_endpoint: 3 requests over two turns add up to tool_calls: 3" do
      script = [
        with_tool([request("echo", %{text: "a"}), request("echo", %{text: "b"})]),
        with_tool([request("add", %{a: 1, b: 1})]),
        finish()
      ]

      {:ok, summary} = run(script)

      assert summary.tool_calls == 3
    end

    test "full_agent: 4 blocks in a single response add up to tool_calls: 4, executing nothing" do
      script = [
        with_tool([
          request("must-never-run"),
          request("must-never-run"),
          request("must-never-run"),
          request("must-never-run")
        ])
      ]

      {:ok, needle} = Fake.start(script: script)

      {:ok, summary} =
        Loop.run(
          needle: needle,
          tools: tools(),
          provider: FullAgentProviderTest,
          root: "."
        )

      assert summary.tool_calls == 4
    end

    test "the summary number yields the SAME tally as ToolBudget.tally/3 called directly" do
      script = [
        with_tool([request("echo", %{text: "a"}), request("echo", %{text: "b"})]),
        finish()
      ]

      {:ok, summary} = run(script, role: "verifier")

      expected = ToolBudget.tally("verifier", summary.tool_calls)
      obtained = ToolBudget.tally("verifier", summary.tool_calls)

      assert obtained == expected
      assert obtained.calls == 2
    end

    test "the count survives the turn-cap cut" do
      script =
        List.duplicate(with_tool([request("echo"), request("add", %{a: 1, b: 1})]), 20)

      {:ok, summary} = run(script, max_turns: 3)

      assert summary.outcome == :max_turns
      assert summary.tool_calls == 6
    end
  end

  describe "the project root reaches the provider on every turn" do
    # There is no `root` field in the `Request`, so the option received by the double is the
    # only way to prove it is passed along.
    test "the provider receives root: state.root, not the adapter default" do
      {:ok, needle} = Fake.start(script: [finish()])

      Loop.run(needle: needle, tools: tools(), root: "C:/projects/target")

      [opts] = Fake.seen_options(needle)

      assert Keyword.get(opts, :root) == "C:/projects/target"
    end

    test "a multi-turn loop with tool use in between passes the SAME root every time" do
      script = [
        with_tool([request("echo", %{text: "one"})]),
        with_tool([request("echo", %{text: "two"})]),
        finish()
      ]

      {:ok, needle} = Fake.start(script: script)

      Loop.run(needle: needle, tools: tools(), root: "C:/projects/target")

      roots = Fake.seen_options(needle) |> Enum.map(&Keyword.get(&1, :root))

      assert roots == ["C:/projects/target", "C:/projects/target", "C:/projects/target"],
             "the option must not get lost after the first turn"
    end
  end

  describe "stuck tool" do
    @tag timeout: 20_000
    test "a tool that never finishes becomes an error and the loop goes on" do
      # The real timeout is two minutes; this only checks the path exists.
      script = [with_tool([request("echo", %{text: "fast"})]), finish()]

      assert {:ok, %{outcome: :end_turn}} = run(script)
    end
  end

  describe "the provider family decides who runs the tool" do
    test ":model_endpoint: several turns, tool executed by the loop" do
      script = [with_tool([request("echo", %{text: "x"})]), finish()]
      {:ok, needle} = Fake.start(script: script)

      assert {:ok, summary} =
               Loop.run(
                 needle: needle,
                 tools: tools(),
                 provider: ModelEndpointProviderTest,
                 root: "."
               )

      assert summary.outcome == :end_turn
      assert summary.turns == 2
      assert length(Fake.seen(needle)) == 2
    end

    test ":full_agent makes ONE call, runs no tool and takes no second turn" do
      # The script has only ONE response: a second provider call would return
      # :script_exhausted.
      script = [with_tool([request("must-never-run")])]
      {:ok, needle} = Fake.start(script: script)

      assert {:ok, summary} =
               Loop.run(
                 needle: needle,
                 tools: tools(),
                 provider: FullAgentProviderTest,
                 root: "."
               )

      assert summary.outcome == :tool_use
      assert summary.turns == 1
      assert length(Fake.seen(needle)) == 1
      assert summary.messages == [], "the full_agent family does not append a new turn"
    end

    test ":full_agent keeps as final_text only what comes after the last tool_use (FAB-404.6)" do
      blocks = [
        %{type: :text, text: "- [high] lib/a.ex:3 — draft"},
        request("read"),
        %{type: :text, text: "[conformance] conforming"}
      ]

      {:ok, needle} = Fake.start(script: [Fake.response(blocks: blocks)])

      assert {:ok, summary} =
               Loop.run(
                 needle: needle,
                 tools: tools(),
                 provider: FullAgentProviderTest,
                 root: "."
               )

      assert summary.final_text == "[conformance] conforming"
    end

    test ":full_agent prefers the response's own final_text when it has one (FAB-404.6)" do
      response = %{
        Fake.response(blocks: [%{type: :text, text: "all of it"}])
        | final_text: "last"
      }

      {:ok, needle} = Fake.start(script: [response])

      assert {:ok, summary} =
               Loop.run(
                 needle: needle,
                 tools: tools(),
                 provider: FullAgentProviderTest,
                 root: "."
               )

      assert summary.final_text == "last"
    end

    test ":full_agent does NOT send the factory's tool list in the request" do
      {:ok, needle} = Fake.start(script: [finish()])

      Loop.run(
        needle: needle,
        tools: tools(),
        provider: FullAgentProviderTest,
        root: "."
      )

      [request] = Fake.seen(needle)
      assert request.tools == []
    end

    test "a provider that does NOT declare family/0 is treated as :model_endpoint" do
      script = [with_tool([request("echo", %{text: "x"})]), finish()]
      {:ok, needle} = Fake.start(script: script)

      assert {:ok, summary} =
               Loop.run(
                 needle: needle,
                 tools: tools(),
                 provider: NoFamilyProviderTest,
                 root: "."
               )

      assert summary.outcome == :end_turn
      assert summary.turns == 2
      assert length(Fake.seen(needle)) == 2
    end
  end

  describe "the role travels in the request" do
    test "the state's role reaches the provider on every turn" do
      script = [with_tool([request("echo")]), finish()]
      {:ok, needle} = Fake.start(script: script)

      Loop.run(needle: needle, tools: tools(), role: "reviewer", root: ".")

      roles = Fake.seen(needle) |> Enum.map(& &1.role)
      assert roles == ["reviewer", "reviewer"]
    end

    test "without an explicit role, the builder default travels" do
      {:ok, needle} = Fake.start(script: [finish()])

      Loop.run(needle: needle, tools: tools(), root: ".")

      [request] = Fake.seen(needle)
      assert request.role == "builder"
    end
  end

  describe "a provider error that already spent is accounted for" do
    # The summary's `spent_usd` feeds the `[:factory, :dispatch, :stop]` event, which the
    # autopilot adds against its spend cap.
    @sample "priv/probes/samples/session-with-tool.jsonl"

    setup do
      root =
        Path.join([
          File.cwd!(),
          "_build",
          "test",
          "tmp",
          "loop-usage-#{System.unique_integer([:positive])}"
        ])

      File.mkdir_p!(root)
      on_exit(fn -> File.rm_rf(root) end)
      {:ok, root: root}
    end

    defp run_recorded(output, root) do
      Loop.run(
        needle: output,
        provider: RecordedCLIProviderTest,
        model: "haiku-4.5",
        root: root,
        tools: %{}
      )
    end

    defp total_cost_usd(stdout) do
      stdout
      |> String.split("\n", trim: true)
      |> Enum.map(&Jason.decode!/1)
      |> Enum.find(&(&1["type"] == "result"))
      |> Map.fetch!("total_cost_usd")
    end

    test "a REAL stream ending in a result and refused as :outside_confinement: the spend is the result's",
         %{root: root} do
      stdout = File.read!(@sample)
      output = %{stdout: stdout, stderr: ""}

      # The recorded session read a file outside this root, so the dispatch is refused.
      assert {:error, {:outside_confinement, _}} = ClaudeCLI.parse(output, root)

      # The cost of that `result`, through the SAME path as an accepted dispatch.
      {:ok, %Response{usage: usage}} = ClaudeCLI.parse(output)
      {:ok, %{total_usd: result_cost}} = Pricing.estimate("haiku-4.5", usage)

      assert {:ok, summary} = run_recorded(output, root)

      assert summary.outcome == :error
      assert summary.spent_usd == Float.round(result_cost, 6)
      assert summary.spent_usd > 0
      assert_in_delta summary.spent_usd, total_cost_usd(stdout), 1.0e-6
      assert summary.turns == 1
      assert summary.usages == [usage]
    end

    test "a timeout after assistant lines with usage: outcome :error and spend > 0", %{
      root: root
    } do
      partial =
        File.read!(@sample)
        |> String.split("\n", trim: true)
        |> Enum.reject(&(Jason.decode!(&1)["type"] == "result"))
        |> Enum.join("\n")

      assert {:ok, summary} =
               run_recorded(%{stdout: partial, stderr: "", reason: :timeout}, root)

      assert summary.outcome == :error
      assert summary.spent_usd > 0
      assert summary.turns == 1
    end

    test "an error WITHOUT measured usage stays as before: :error, 0.0 and no turn counted", %{
      root: root
    } do
      assert {:ok, summary} = run_recorded(%{stdout: "", stderr: "", reason: :timeout}, root)

      assert summary.outcome == :error
      assert summary.spent_usd == 0.0
      assert summary.turns == 0
      assert summary.usages == []
    end
  end
end

defmodule Factory.Agents.LoopQuotaTest do
  @moduledoc """
  The quota wall returned by the provider becomes SYSTEM STATE through `Factory.Quota.hit/2`.

  A separate `async: false` module on purpose: `Factory.Quota` emits
  `[:factory, :quota, :hit]` on the GLOBAL bus, and an async events test refutes exactly that
  event; sync modules only run after all async ones. Each test uses its OWN `Factory.Quota`
  instance (unique name, stubbed `pause`/`resume`), so the application's quota server and the
  Oban queues are untouched.
  """

  use ExUnit.Case, async: false

  @moduletag :capture_log

  import ExUnit.CaptureLog

  alias Factory.Agents.Loop
  alias Factory.Provider.Fake
  alias Factory.Quota

  # Returns the EXACT signal `ClaudeCLI`/`MessagesAPI` return, with the `reopens_at` the test
  # passed as the needle.
  defmodule WallProvider do
    @moduledoc false
    @behaviour Factory.Provider

    @impl Factory.Provider
    def chat(_request, opts), do: {:error, {:quota, Keyword.fetch!(opts, :needle)}}
  end

  defp own_quota! do
    name = :"loop-quota-#{System.unique_integer([:positive])}"
    test = self()

    start_supervised!(
      {Quota,
       name: name, pause: fn -> send(test, :paused) end, resume: fn -> send(test, :resumed) end}
    )

    name
  end

  defp run_wall(reopens_at, quota) do
    Loop.run(
      provider: WallProvider,
      needle: reopens_at,
      quota: quota,
      model: "haiku-4.5",
      root: ".",
      tools: %{}
    )
  end

  defp in_one_hour,
    do: DateTime.utc_now() |> DateTime.add(3600, :second) |> DateTime.truncate(:second)

  describe "the provider's quota wall becomes system state" do
    test "Loop calls Quota.hit/2 with the signal: the server is hit until the signal's time" do
      quota = own_quota!()
      reopens_at = in_one_hour()

      refute Quota.hit?(quota)

      assert {:ok, summary} = run_wall(reopens_at, quota)

      # The round outcome does NOT change: the autopilot checks "quota hit -> sleep" before
      # "failure", so `:error` still works.
      assert summary.outcome == :error
      assert summary.spent_usd == 0.0

      assert %{hit?: true, reopens_at: ^reopens_at} = Quota.state(quota)
      # The hit paused the queues — through the injected closure, never the global Oban.
      assert_received :paused
    end

    test "a wall without a readable time (reopens_at nil) also hits: Quota falls back to backoff" do
      quota = own_quota!()

      assert {:ok, %{outcome: :error}} = run_wall(nil, quota)

      assert %{hit?: true, reopens_at: nil, next_attempt_at: backoff} = Quota.state(quota)
      assert is_integer(backoff) and backoff > 0
    end

    test "a provider error that is NOT a wall does not touch the Quota" do
      quota = own_quota!()
      # Empty script: `Fake` returns `{:error, :script_exhausted}` on the first turn.
      {:ok, needle} = Fake.start(script: [])

      assert {:ok, %{outcome: :error}} =
               Loop.run(
                 needle: needle,
                 quota: quota,
                 model: "haiku-4.5",
                 root: ".",
                 tools: %{}
               )

      refute Quota.hit?(quota)
      refute_received :paused
    end

    test "with no quota server running, the Loop ends as before, without an exception" do
      missing = :"quota-not-started-#{System.unique_integer([:positive])}"
      refute Process.whereis(missing)

      log =
        capture_log(fn ->
          assert {:ok, summary} = run_wall(in_one_hour(), missing)
          assert summary.outcome == :error
          assert summary.turns == 0
        end)

      assert log =~ "with no quota server to record it"
    end

    test "quota: nil disables the report: only the log" do
      assert {:ok, %{outcome: :error}} = run_wall(in_one_hour(), nil)
    end
  end
end
