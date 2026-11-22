defmodule Factory.CITest do
  @moduledoc """
  Locks the battery rules: ORDER, stopping at the first error, and skipping the slow stages
  (`foundation`, `types`) in fast mode. For those rules no real stage runs: the runner is
  injected. Only the `run_stage/1` block starts a subprocess, because its subject is the OS
  boundary.
  """

  use ExUnit.Case, async: true

  alias Factory.CI

  defp stage(name, opts \\ []) do
    %{
      name: name,
      command: "mix #{name}",
      fast: Keyword.get(opts, :fast, true),
      description: ""
    }
  end

  # Runs everything successfully and records who was called, in order.
  defp recorder(owner) do
    fn stage ->
      send(owner, {:ran, stage.name})
      {:ok, 0, ""}
    end
  end

  # Like `recorder/1`, recording the command each stage ran with.
  defp command_recorder(owner) do
    fn stage ->
      send(owner, {:ran, stage.command})
      {:ok, 0, ""}
    end
  end

  defp commands(fast?) do
    {:ok, stages} = CI.stages()
    {:ok, _} = CI.run(stages, fast: fast?, runner: command_recorder(self()))
    called()
  end

  defp called do
    Stream.repeatedly(fn ->
      receive do
        {:ran, name} -> name
      after
        0 -> :end
      end
    end)
    |> Enum.take_while(&(&1 != :end))
  end

  describe "order and success" do
    test "runs the stages in declared order and returns :ok" do
      stages = [stage("format"), stage("compile"), stage("lint")]

      {outcome, results} = CI.run(stages, runner: recorder(self()))

      assert outcome == :ok
      assert called() == ["format", "compile", "lint"]
      assert Enum.map(results, & &1.outcome) == [:ok, :ok, :ok]
      assert Enum.all?(results, &is_integer(&1.duration_ms))
    end

    test "an empty list passes" do
      assert {:ok, []} = CI.run([], runner: recorder(self()))
    end
  end

  describe "a failing stage stops the following ones" do
    test "stops at the first error and returns :error" do
      stages = [
        stage("format"),
        stage("compile"),
        stage("lint"),
        stage("test")
      ]

      owner = self()

      runner = fn stage ->
        send(owner, {:ran, stage.name})
        if stage.name == "compile", do: {:error, 1, "broke"}, else: {:ok, 0, ""}
      end

      {outcome, results} = CI.run(stages, runner: runner)

      assert outcome == :error

      # The two following stages were never called: this is the rule that matters.
      assert called() == ["format", "compile"]

      assert Enum.map(results, & &1.outcome) == [:ok, :error]
      assert length(results) == 2, "a stage not reached must not appear in the report"
    end

    test "the result keeps the exit code of the stage that broke" do
      runner = fn _ -> {:error, 42, "output"} end

      {:error, [result]} = CI.run([stage("format")], runner: runner)

      assert result.code == 42
      assert result.stage.name == "format"
    end

    test "failing at the LAST stage also returns :error" do
      runner = fn stage ->
        if stage.name == "test", do: {:error, 1, ""}, else: {:ok, 0, ""}
      end

      {outcome, results} = CI.run([stage("lint"), stage("test")], runner: runner)

      assert outcome == :error
      assert Enum.map(results, & &1.outcome) == [:ok, :error]
    end
  end

  describe "fast mode" do
    test "skips the non-fast stage and runs the others" do
      stages = [
        stage("format"),
        stage("compile"),
        stage("lint"),
        stage("test"),
        stage("types", fast: false)
      ]

      {outcome, _results} = CI.run(stages, fast: true, runner: recorder(self()))

      # Read once: `called/0` drains the mailbox, so a second call would return `[]` and any
      # `refute ... in called()` would pass vacuously.
      ran = called()

      assert outcome == :ok
      assert ran == ["format", "compile", "lint", "test"]
      refute "types" in ran
    end

    test "the skipped stage APPEARS in the report, marked" do
      stages = [stage("test"), stage("types", fast: false)]

      {:ok, results} = CI.run(stages, fast: true, runner: recorder(self()))

      assert Enum.map(results, & &1.outcome) == [:ok, :skipped]
      assert Enum.map(results, & &1.stage.name) == ["test", "types"]
    end

    test "without --fast, the non-fast stage runs" do
      stages = [stage("types", fast: false)]

      {:ok, results} = CI.run(stages, runner: recorder(self()))

      assert called() == ["types"]
      assert Enum.map(results, & &1.outcome) == [:ok]
    end
  end

  # FAB-506.2: the `foundation` stage (`mix factory.foundation`) runs `test/factory/foundation`
  # with `--only foundation`; the full battery used to run that proof twice.
  describe "the foundation proof runs once" do
    test "the tagged tests are exactly the files the foundation stage runs" do
      tagged =
        "test/**/*.exs"
        |> Path.wildcard()
        |> Enum.filter(&(File.read!(&1) =~ ~r/^\s*@(module|describe)?tag\b.*\bfoundation\b/m))

      assert tagged != []
      assert Enum.sort(tagged) == Enum.sort(Path.wildcard("test/factory/foundation/*_test.exs"))
    end

    test "the full battery leaves the tag out of the suite, because the foundation stage runs it" do
      ran = commands(false)

      assert "mix test --exclude foundation" in ran
      assert "mix factory.foundation" in ran
      refute "mix test" in ran
    end

    test "fast mode skips the foundation stage, so the suite keeps the proof" do
      ran = commands(true)

      assert "mix test" in ran
      refute "mix factory.foundation" in ran
      refute Enum.any?(ran, &(&1 =~ "--exclude"))
    end

    test "without a foundation stage the suite is left alone" do
      stages = [%{stage("x") | command: "mix test"}]
      {:ok, _} = CI.run(stages, runner: command_recorder(self()))
      assert called() == ["mix test"]
    end
  end

  describe "run_stage/1 hands out valid text" do
    # A real subprocess: the defect only exists at the OS boundary. The script writes through
    # a raw port because `IO.binwrite/2` on `:stdio` would re-encode the byte as UTF-8.
    defp failing_stage(bytes) do
      script =
        Path.join(System.tmp_dir!(), "ci_stage_#{System.unique_integer([:positive])}.exs")

      File.write!(script, """
      port = :erlang.open_port({:fd, 0, 1}, [:out, :binary])
      true = :erlang.port_command(port, #{inspect(bytes, binaries: :as_binaries)})
      :erlang.port_close(port)
      System.halt(3)
      """)

      on_exit(fn -> File.rm(script) end)
      %{name: "tests", command: "elixir #{script}", fast: true, description: ""}
    end

    test "a failing stage that writes a byte outside UTF-8 comes back printable, marked" do
      stage = failing_stage("before " <> <<0xA3>> <> " after")

      assert {:error, 3, output} = CI.run_stage(stage)

      assert String.valid?(output), "raw bytes reached the caller: #{inspect(output)}"
      assert output =~ "before � after"

      # What killed `mix factory.ci`: the task prints a failing stage through the Mix shell,
      # and `:io.put_chars/2` raises on invalid character data.
      printed = ExUnit.CaptureIO.capture_io(:stderr, fn -> Mix.Shell.IO.error(output) end)
      assert printed =~ "before � after"
    end

    test "valid UTF-8 output comes back byte for byte" do
      stage = failing_stage("falhou: não é válido")

      assert {:error, 3, output} = CI.run_stage(stage)
      assert output =~ "falhou: não é válido"
    end
  end

  describe "_management/ci.json" do
    test "is read and declares the eight stages, in order, with the real commands" do
      {:ok, stages} = CI.stages()

      assert Enum.map(stages, & &1.name) ==
               ~w[format compile lint catalog tests foundation types backup]

      assert Enum.map(stages, & &1.command) == [
               "mix format --check-formatted",
               "mix compile --warnings-as-errors",
               "mix credo --strict",
               "mix factory.catalog",
               "mix test",
               "mix factory.foundation",
               "mix dialyzer",
               "mix test.backup"
             ]
    end

    test "only the `foundation` and `types` stages are left out of fast mode" do
      {:ok, stages} = CI.stages()

      assert Enum.filter(stages, &(not &1.fast)) |> Enum.map(& &1.name) == ["foundation", "types"]
    end

    test "every stage declares a non-empty description" do
      {:ok, stages} = CI.stages()
      assert Enum.all?(stages, &(String.trim(&1.description) != ""))
    end

    test "a missing file returns a named error, not an exception" do
      assert {:error, {:ci_json_missing, "does/not/exist.json"}} =
               CI.stages(path: "does/not/exist.json")
    end

    test "the `tests` stage command is the one the factory runs on every verification" do
      # Tasks copy their `verify:` command from here instead of writing it from memory.
      {:ok, stages} = CI.stages()
      test_stage = Enum.find(stages, &(&1.name == "tests"))

      assert test_stage.command == "mix test"
    end
  end
end
