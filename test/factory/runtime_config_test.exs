defmodule Factory.RuntimeConfigTest do
  @moduledoc """
  `FACTORY_MAX_BUILDERS` moves the builder cap and the widths of the `builder` AND `reviewer`
  queues together (the reviewer's queue is as wide as the builders that feed it). Without it the
  cap stays `:auto` and `Factory.Capacity` sizes both queues at boot (see `capacity_test.exs`).
  """

  use ExUnit.Case, async: false

  import ExUnit.CaptureIO

  @runtime Path.expand("../../config/runtime.exs", __DIR__)

  defp read_with(value) do
    previous = System.get_env("FACTORY_MAX_BUILDERS")

    if value,
      do: System.put_env("FACTORY_MAX_BUILDERS", value),
      else: System.delete_env("FACTORY_MAX_BUILDERS")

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

  test "without FACTORY_MAX_BUILDERS, runtime.exs leaves the cap and the queues alone (:auto)" do
    assert {nil, nil} = read_with(nil)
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
