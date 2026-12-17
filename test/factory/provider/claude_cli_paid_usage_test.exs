defmodule Factory.Provider.ClaudeCLIPaidUsageTest do
  @moduledoc """
  Usage already paid is never thrown away (FAB-305.5): a quota wall, a stream cut short and a
  late timeout all keep what the session measured. Fed with raw CLI output, no process.
  """

  use ExUnit.Case, async: false

  @moduletag :capture_log

  alias Factory.Agents.Loop
  alias Factory.Provider
  alias Factory.Provider.ClaudeCLI
  alias Factory.Provider.Response
  alias Factory.Provider.Usage

  @sample "priv/probes/samples/session-with-tool.jsonl"

  defmodule RecordedCLIProvider do
    @moduledoc false
    @behaviour Factory.Provider

    @impl Factory.Provider
    def family, do: ClaudeCLI.family()

    @impl Factory.Provider
    def chat(_request, opts),
      do:
        ClaudeCLI.build_response(
          Keyword.fetch!(opts, :needle),
          Keyword.fetch!(opts, :root)
        )
  end

  defmodule WrappedWallProvider do
    @moduledoc false
    @behaviour Factory.Provider

    @impl Factory.Provider
    def chat(_request, opts), do: Keyword.fetch!(opts, :needle)
  end

  defp wall_line do
    Jason.encode!(%{
      "type" => "result",
      "subtype" => "usage_limit",
      "is_error" => true,
      "resetsAt" => "2026-08-28T21:00:00Z",
      "duration_ms" => 900,
      "usage" => %{
        "input_tokens" => 120,
        "cache_creation_input_tokens" => 4_000,
        "cache_read_input_tokens" => 90_000,
        "output_tokens" => 300,
        "cache_creation" => %{
          "ephemeral_5m_input_tokens" => 4_000,
          "ephemeral_1h_input_tokens" => 0
        }
      }
    })
  end

  defp without_result(stdout) do
    stdout
    |> String.split("\n", trim: true)
    |> Enum.reject(&(Jason.decode!(&1)["type"] == "result"))
    |> Enum.join("\n")
  end

  # Two assistant lines with usage and text only (no tool path to confine), no `result`.
  defp cut_short do
    line = fn id ->
      Jason.encode!(%{
        "type" => "assistant",
        "message" => %{
          "id" => id,
          "content" => [%{"type" => "text", "text" => "working"}],
          "usage" => %{
            "input_tokens" => 10,
            "output_tokens" => 4,
            "cache_creation_input_tokens" => 500,
            "cache_read_input_tokens" => 2_000,
            "cache_creation" => %{
              "ephemeral_5m_input_tokens" => 0,
              "ephemeral_1h_input_tokens" => 500
            }
          }
        }
      })
    end

    Enum.join([line.("m1"), line.("m2")], "
")
  end

  defp loop_summary(output) do
    {:ok, summary} =
      Loop.run(
        needle: output,
        provider: RecordedCLIProvider,
        model: "haiku-4.5",
        root: ".",
        tools: %{},
        quota: nil
      )

    summary
  end

  describe "F2: a quota wall keeps the usage the session had measured" do
    test "build_response wraps the wall with the result's usage" do
      assert {:error, {:with_usage, {:quota, %DateTime{hour: 21}}, %Usage{} = usage}} =
               ClaudeCLI.build_response(%{stdout: wall_line(), stderr: ""}, ".")

      assert usage.output_tokens == 300
      assert usage.cache_read_tokens == 90_000
    end

    test "the loop records the usage AND reports the wall as its error" do
      summary = loop_summary(%{stdout: wall_line(), stderr: ""})

      assert summary.outcome == :error
      assert {:quota, %DateTime{}} = summary.error_reason
      assert summary.spent_usd > 0
      assert length(summary.usages) == 1
    end

    test "a wall with nothing measured stays a bare quota error" do
      text = "Claude usage limit reached. Your limit will reset at 2026-08-28T22:30:00Z"

      assert {:error, {:quota, %DateTime{hour: 22}}} =
               ClaudeCLI.build_response(%{stdout: "", stderr: text}, ".")
    end

    test "Provider.chat/2 hands direct callers the bare wall they always matched" do
      wrapped = {:error, {:with_usage, {:quota, nil}, %Usage{output_tokens: 5}}}
      previous = Application.get_env(:factory, :provider)
      Application.put_env(:factory, :provider, WrappedWallProvider)

      on_exit(fn ->
        if previous,
          do: Application.put_env(:factory, :provider, previous),
          else: Application.delete_env(:factory, :provider)
      end)

      request = %Provider.Request{model: "haiku-4.5", messages: []}
      assert {:error, {:quota, nil}} = Provider.chat(request, needle: wrapped)
    end
  end

  describe "F3: a stream with blocks and no result is not a finished session" do
    test "it is an incomplete_stream error carrying the estimated usage" do
      partial = without_result(File.read!(@sample))

      assert {:error, {:with_usage, :incomplete_stream, %Usage{} = usage}} =
               ClaudeCLI.build_response(%{stdout: partial, stderr: ""}, nil)

      assert usage.cache_write_tokens > 0

      summary = loop_summary(%{stdout: cut_short(), stderr: ""})
      assert summary.outcome == :error
      assert summary.error_reason == :incomplete_stream
      assert summary.spent_usd > 0
    end
  end

  describe "F4: a timeout after the result was printed keeps the answer" do
    test "the finished response is returned as if the process had exited" do
      stdout = File.read!(@sample)

      assert {:ok, %Response{} = expected} = ClaudeCLI.parse(%{stdout: stdout, stderr: ""})

      assert {:ok, ^expected} =
               ClaudeCLI.build_response(%{stdout: stdout, stderr: "", reason: :timeout}, nil)
    end
  end

  describe "F11: the TTL multiplier compares same-source numbers" do
    test "an auxiliary model's cache write does not turn a 5-minute dispatch into 2.0x" do
      result =
        Jason.encode!(%{
          "type" => "result",
          "subtype" => "success",
          "is_error" => false,
          "result" => "ok",
          "usage" => %{
            "input_tokens" => 5,
            "output_tokens" => 5,
            "cache_read_input_tokens" => 0,
            "cache_creation_input_tokens" => 1_000,
            "cache_creation" => %{
              "ephemeral_5m_input_tokens" => 1_000,
              "ephemeral_1h_input_tokens" => 0
            }
          },
          "modelUsage" => %{
            "claude-sonnet-5-5" => %{"cacheCreationInputTokens" => 1_000},
            "claude-haiku-4-5" => %{"cacheCreationInputTokens" => 700}
          }
        })

      assert {:ok, %Response{usage: usage}} = ClaudeCLI.parse(%{stdout: result, stderr: ""})
      assert usage.cache_write_tokens == 1_700
      assert usage.cache_ttl == :five_minutes
    end
  end
end
