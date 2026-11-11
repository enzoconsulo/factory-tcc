defmodule Factory.RuntimeConfigTest do
  @moduledoc """
  `FACTORY_MAX_BUILDERS` moves the builder cap and the widths of the `builder` AND `reviewer`
  queues together (the reviewer's queue is as wide as the builders that feed it).
  """

  use ExUnit.Case, async: false

  import ExUnit.CaptureIO

  @runtime Path.expand("../../config/runtime.exs", __DIR__)

  defp read_with(value) do
    previous = System.get_env("FACTORY_MAX_BUILDERS")
    System.put_env("FACTORY_MAX_BUILDERS", value)

    try do
      result = Config.Reader.read!(@runtime, env: :test, target: :host)
      factory = Keyword.get(result, :factory, [])
      {factory[:max_builders], factory[Oban][:queues]}
    after
      if previous,
        do: System.put_env("FACTORY_MAX_BUILDERS", previous),
        else: System.delete_env("FACTORY_MAX_BUILDERS")
    end
  end

  test "the default queues give the reviewer the builders' width" do
    queues = Application.fetch_env!(:factory, Oban)[:queues]
    max = Application.fetch_env!(:factory, :max_builders)

    assert queues[:builder] == max
    assert queues[:reviewer] == max
    assert queues[:verifier] == 1
  end

  test "FACTORY_MAX_BUILDERS=6 sets builder and reviewer to 6" do
    assert {6, queues} = read_with("6")
    assert queues[:builder] == 6
    assert queues[:reviewer] == 6
    refute Keyword.has_key?(queues, :verifier)
  end

  test "16 is the new ceiling" do
    assert {16, queues} = read_with("16")
    assert queues[:reviewer] == 16
  end

  test "17 is ignored with a warning" do
    warning =
      capture_io(:stderr, fn ->
        assert {nil, nil} = read_with("17")
      end)

    assert warning =~ "FACTORY_MAX_BUILDERS"
    assert warning =~ "1 to 16"
  end
end
