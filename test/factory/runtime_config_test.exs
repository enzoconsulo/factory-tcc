defmodule Factory.RuntimeConfigTest do
  @moduledoc """
  `FACTORY_MAX_BUILDERS` moves the builder cap and the widths of the `builder` AND `reviewer`
  queues together (the reviewer's queue is as wide as the builders that feed it). Without it the
  cap stays `:auto` and `Factory.Capacity` sizes both queues at boot (see `capacity_test.exs`).

  `FACTORY_ISOLATION=shared` picks the reserve (the single shared tree) for that boot; without
  it the default of `config.exs` stands: a task in its own worktree (R-W10).
  """

  use ExUnit.Case, async: false

  import ExUnit.CaptureIO

  @runtime Path.expand("../../config/runtime.exs", __DIR__)
  @config Path.expand("../../config/config.exs", __DIR__)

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

  defp isolation_with(value) do
    previous = System.get_env("FACTORY_ISOLATION")

    if value,
      do: System.put_env("FACTORY_ISOLATION", value),
      else: System.delete_env("FACTORY_ISOLATION")

    try do
      @runtime
      |> Config.Reader.read!(env: :test, target: :host)
      |> Keyword.get(:factory, [])
      |> Keyword.fetch(:isolation)
    after
      if previous,
        do: System.put_env("FACTORY_ISOLATION", previous),
        else: System.delete_env("FACTORY_ISOLATION")
    end
  end

  defp default_isolation(env) do
    @config |> Config.Reader.read!(env: env, target: :host) |> get_in([:factory, :isolation])
  end

  test "out of the box a task works in its own worktree; the suite pins the shared tree" do
    assert default_isolation(:dev) == :worktree
    assert default_isolation(:test) == :shared
  end

  test "FACTORY_ISOLATION=shared picks the reserve, and worktree names the default" do
    assert isolation_with("shared") == {:ok, :shared}
    assert isolation_with("worktree") == {:ok, :worktree}
  end

  test "without FACTORY_ISOLATION, runtime.exs leaves the isolation to config.exs" do
    assert isolation_with(nil) == :error
  end

  test "any other FACTORY_ISOLATION is ignored with a warning that names the two values" do
    warning =
      capture_io(:stderr, fn ->
        assert isolation_with("both") == :error
      end)

    assert warning =~ "FACTORY_ISOLATION"
    assert warning =~ "shared"
    assert warning =~ "worktree"
  end

  # R-F8 / FAB-704.7: `FACTORY_NO_RELOAD=1` brings the dev app up without the code reloader, the
  # asset watchers and the live reload (a real run measured 30-55 s per request with them on).
  # R-F8b: `code_reloader` is compile env of the endpoint, so it stays `true` (flipping it stops
  # the boot of a build compiled the other way); the request reloader is the runtime switch
  # `:reload_requests` of `FactoryWeb.CodeReloaderSwitch`. The boot itself, alternating the
  # variable on one build, is proved in `test/factory_web/no_reload_test.exs`.
  @dev Path.expand("../../config/dev.exs", __DIR__)

  defp endpoint_with_no_reload(value) do
    previous = System.get_env("FACTORY_NO_RELOAD")

    if value,
      do: System.put_env("FACTORY_NO_RELOAD", value),
      else: System.delete_env("FACTORY_NO_RELOAD")

    try do
      dev = Config.Reader.read!(@dev, env: :dev, target: :host)
      runtime = Config.Reader.read!(@runtime, env: :dev, target: :host)
      endpoint = get_in(dev, [:factory, FactoryWeb.Endpoint])
      live_reload = get_in(runtime, [:factory, FactoryWeb.Endpoint, :live_reload])
      reload_requests = Keyword.get(runtime[:factory] || [], :reload_requests, true)
      {endpoint[:code_reloader], reload_requests, endpoint[:watchers], live_reload}
    after
      if previous,
        do: System.put_env("FACTORY_NO_RELOAD", previous),
        else: System.delete_env("FACTORY_NO_RELOAD")
    end
  end

  test "config/dev.exs reads FACTORY_NO_RELOAD" do
    assert File.read!(@dev) =~ ~s{System.get_env("FACTORY_NO_RELOAD")}
  end

  test "without FACTORY_NO_RELOAD the dev endpoint reloads as before" do
    assert {true, true, watchers, live_reload} = endpoint_with_no_reload(nil)
    assert Keyword.has_key?(watchers, :esbuild)
    assert Keyword.has_key?(watchers, :tailwind)
    assert live_reload[:patterns] != []
  end

  test "FACTORY_NO_RELOAD=1: no request reloader, no watchers, no live reload" do
    assert {true, false, [], nil} = endpoint_with_no_reload("1")
  end

  test "FACTORY_NO_RELOAD never moves the compile-time code_reloader" do
    for value <- [nil, "1", "0"] do
      assert {true, _, _, _} = endpoint_with_no_reload(value)
    end
  end

  test "FACTORY_NO_RELOAD with any other value changes nothing" do
    assert {true, true, [_ | _], [_ | _]} = endpoint_with_no_reload("0")
  end

  # FAB-505.2: `FACTORY_QUIET=1` gives `mix run` and `iex -S mix` the mode of the command-line
  # tasks (`Factory.Quiet`): no boot recovery, Oban with no queue and no plugin.
  defp quiet_with(vars, env \\ :dev) do
    keys = Map.keys(vars)
    previous = Map.new(keys, &{&1, System.get_env(&1)})

    Enum.each(vars, fn
      {key, nil} -> System.delete_env(key)
      {key, value} -> System.put_env(key, value)
    end)

    try do
      @runtime |> Config.Reader.read!(env: env, target: :host) |> Keyword.get(:factory, [])
    after
      Enum.each(previous, fn
        {key, nil} -> System.delete_env(key)
        {key, value} -> System.put_env(key, value)
      end)
    end
  end

  test "FACTORY_QUIET=1 reads the quiet configuration" do
    factory = quiet_with(%{"FACTORY_QUIET" => "1", "FACTORY_MAX_BUILDERS" => nil})

    assert factory[:quiet] == true
    assert factory[:boot_recovery] == false
    assert factory[Oban][:queues] == false
    assert factory[Oban][:plugins] == false
  end

  test "FACTORY_QUIET=1 wins over FACTORY_MAX_BUILDERS: still no queue" do
    factory = quiet_with(%{"FACTORY_QUIET" => "1", "FACTORY_MAX_BUILDERS" => "6"})

    assert factory[:max_builders] == 6
    assert factory[Oban][:queues] == false
  end

  test "FACTORY_QUIET=1 does not change the :test environment (R-CI21)" do
    factory = quiet_with(%{"FACTORY_QUIET" => "1", "FACTORY_MAX_BUILDERS" => nil}, :test)

    refute Keyword.has_key?(factory, :quiet)
    refute Keyword.has_key?(factory, :boot_recovery)
    refute Keyword.has_key?(factory, Oban)
  end

  test "without FACTORY_QUIET (or with another value) runtime.exs leaves boot and queues alone" do
    for value <- [nil, "0"] do
      factory = quiet_with(%{"FACTORY_QUIET" => value, "FACTORY_MAX_BUILDERS" => nil})

      refute Keyword.has_key?(factory, :quiet)
      refute Keyword.has_key?(factory, :boot_recovery)
      refute Keyword.has_key?(factory, Oban)
    end
  end
end
