defmodule Factory.QuietGuardTest do
  @moduledoc """
  FAB-505.2: a command-line task never brings the whole development application up by itself.
  `Mix.Task.run("app.start")` lives in one place, `Factory.Quiet.start!/0`, which starts it with
  no boot recovery and no queue.
  """

  use ExUnit.Case, async: true

  @tasks Path.expand("../../lib/mix/tasks", __DIR__)
  @quiet ~w(factory.canary.ex factory.conceive.ex factory.plan.ex factory.roadmap.ex)

  defp sources do
    @tasks
    |> File.ls!()
    |> Enum.filter(&String.ends_with?(&1, ".ex"))
    |> Map.new(&{&1, File.read!(Path.join(@tasks, &1))})
  end

  test "no file of lib/mix/tasks starts the application outside the single point" do
    offenders =
      for {file, source} <- sources(),
          source =~ ~r/Mix\.Task\.run\(\s*"app\.start"/ or
            source =~ ~r/Application\.ensure_all_started\(\s*:factory\b/,
          do: file

    assert offenders == []
  end

  test "the four commands that need the application start it through Factory.Quiet.start!/0" do
    sources = sources()

    for file <- @quiet do
      assert sources[file] =~ "Factory.Quiet.start!()", "#{file} does not start quiet"
    end
  end
end
