defmodule Factory.Management.CiFileTest do
  @moduledoc """
  FAB-407.16: `_management/ci.json` has ONE schema and ONE reader (`Factory.Management.CiFile`).
  A wrong form is an `{:error, one_line}` that names the key and the fix, and every reader of the
  file takes it as absent instead of raising (the loja-3d round: `stages` written as an object
  took the verifier down three times and blocked the task with the factory's stack as motive).
  """

  use ExUnit.Case, async: true

  import ExUnit.CaptureLog

  alias Factory.CI
  alias Factory.Criteria.Suite
  alias Factory.Management.CiFile
  alias Factory.Milestone.Gates
  alias Factory.Milestone.Server
  alias Factory.Profile
  alias Factory.Provider.ClaudeCLI
  alias Factory.Queue.Setup
  alias Factory.Tools.Command

  doctest Factory.Management.CiFile

  # Each wrong form with the key its message must cite.
  @wrong [
    {"stages as an object (loja-3d)",
     ~s({"stages": {"tests": "npm test", "gate:axe": "npm run gate:axe"}}), "stages"},
    {"stages null", ~s({"stages": null}), "stages"},
    {"a stage without command", ~s({"stages": [{"name": "tests"}]}), "command"},
    {"an empty command", ~s({"stages": [{"name": "tests", "command": "  "}]}), "command"},
    {"a repeated name",
     ~s({"stages": [{"name": "tests", "command": "a"}, {"name": "tests", "command": "b"}]}),
     "name"},
    {"broken JSON", ~s({"stages": [), "JSON"},
    {"a list at the top", ~s([{"name": "tests", "command": "npm test"}]), "top level"},
    {"includes_suite with a number", ~s({"includes_suite": ["mix factory.ci", 42]}),
     "includes_suite"},
    {"timeout_ms zero", ~s({"stages": [{"name": "tests", "command": "x", "timeout_ms": 0}]}),
     "timeout_ms"}
  ]

  describe "validate/1" do
    test "every wrong form is an error of one line that cites the key" do
      for {label, text, key} <- @wrong do
        assert {:error, message} = CiFile.validate(text), label
        assert is_binary(message) and message != "", label
        refute message =~ "\n", "#{label}: #{message}"
        assert message =~ key, "#{label}: #{message}"
      end
    end

    test "stages as an object says what was found and the form to write" do
      assert {:error, message} = CiFile.validate(~s({"stages": {"tests": "npm test"}}))
      assert message =~ "stages must be a list"
      assert message =~ "got an object"
      assert message =~ ~s("stages": [{"name": "tests", "command": "npm test"}])
    end

    test "the other typed keys are checked too" do
      for {label, map} <- [
            {"port", %{"stages" => [%{"name" => "serve", "command" => "x", "port" => "abc"}]}},
            {"ready_timeout_ms",
             %{"stages" => [%{"name" => "s", "command" => "x", "ready_timeout_ms" => -1}]}},
            {"fast", %{"stages" => [%{"name" => "s", "command" => "x", "fast" => "yes"}]}},
            {"ecosystem", %{"ecosystem" => 1}},
            {"provision", %{"provision" => "npx playwright install"}},
            {"private_deps", %{"private_deps" => [1]}},
            {"name", %{"stages" => [%{"command" => "x"}]}},
            {"stages[0]", %{"stages" => ["npm test"]}}
          ] do
        assert {:error, message} = CiFile.validate(map), label
        assert message =~ label, "#{label}: #{message}"
      end
    end

    test "the fork's own ci.json, a minimal {} and an unknown key are valid" do
      assert CiFile.validate(File.read!("_management/ci.json")) == :ok
      assert CiFile.validate("{}") == :ok
      assert CiFile.validate(%{"services" => [%{"name" => "pg"}], "mine" => 1}) == :ok
    end
  end

  describe "read/1 and the accessors" do
    setup do
      root = Path.join(System.tmp_dir!(), "ci-file-#{System.unique_integer([:positive])}")
      File.mkdir_p!(Path.join(root, "_management"))
      on_exit(fn -> File.rm_rf(root) end)
      %{root: root}
    end

    test "absent is :none, wrong is the schema's error, never an exception", %{root: root} do
      assert CiFile.read(root) == :none
      File.write!(Path.join(root, CiFile.path()), ~s({"stages": {"tests": "npm test"}}))
      assert {:error, "stages must be a list" <> _} = CiFile.read(root)
    end

    test "a valid file answers each key", %{root: root} do
      File.write!(
        Path.join(root, CiFile.path()),
        Jason.encode!(%{
          "ecosystem" => "node",
          "stages" => [%{"name" => "tests", "command" => "npm test"}],
          "provision" => ["npx playwright install chromium"],
          "private_deps" => ["node_modules/lib/android"],
          "includes_suite" => ["npm run ci"]
        })
      )

      assert {:ok, ci} = CiFile.read(root)
      assert [%{"name" => "tests"}] = CiFile.stages(ci)
      assert CiFile.stage(ci, "tests")["command"] == "npm test"
      assert CiFile.stage(ci, "serve") == nil
      assert CiFile.ecosystem(ci) == "node"
      assert CiFile.provision(ci) == ["npx playwright install chromium"]
      assert CiFile.private_deps(ci) == ["node_modules/lib/android"]
      assert CiFile.includes_suite(ci) == ["npm run ci"]

      for accessor <- [:stages, :private_deps, :includes_suite],
          do: assert(apply(CiFile, accessor, [nil]) == [])

      assert CiFile.provision(nil) == nil
      assert CiFile.ecosystem(nil) == nil
    end

    test "load/1 is nil for a wrong file and warns with the schema's message", %{root: root} do
      File.write!(Path.join(root, CiFile.path()), ~s({"stages": null}))
      log = capture_log(fn -> assert CiFile.load(root) == nil end)
      assert log =~ "_management/ci.json"
      assert log =~ "stages must be a list"
    end
  end

  # Test 2 of the card: before FAB-407.16 two of these readers RAISED on some of these forms.
  describe "no reader raises on a wrong ci.json" do
    setup do
      root = Path.join(System.tmp_dir!(), "ci-readers-#{System.unique_integer([:positive])}")
      File.mkdir_p!(Path.join(root, "_management"))
      {:ok, %{code: 0}} = Command.run(root, "git", ["init", "-b", "main"])
      on_exit(fn -> File.rm_rf(root) end)
      %{root: root}
    end

    @tag :capture_log
    test "every reader returns for every wrong form", %{root: root} do
      runner = fn _dir, _program, _args, _opts ->
        {:ok, %{code: 0, stdout: "", stderr: "", duration_ms: 1, reason: :normal}}
      end

      roadmap = %{
        "quality" => %{
          "contrast" => "AA",
          "axe" => "no serious or critical",
          "performance" => %{"metric" => "lcp_ms", "limit" => 2500},
          "widths" => [375],
          "pages" => ["/"],
          "flows" => ["sign up"]
        },
        "phases" => [%{"id" => "P1", "interface" => true}]
      }

      for {label, text, _key} <- @wrong do
        File.write!(Path.join(root, CiFile.path()), text)

        assert %{proof: nil} = Profile.derive(root), label
        assert {:error, _} = CI.stages(path: Path.join(root, CiFile.path())), label
        assert {:error, :no_ecosystem} = Suite.command(root), label
        assert Suite.stage(root, "tests") == nil, label
        assert [%{command: "x"}] = Suite.with_stage_timeouts([%{command: "x"}], root), label
        assert Suite.criterion(root) == nil, label
        assert Setup.refresh(root, root, "main", touched: :unknown, runner: runner), label
        assert is_list(ClaudeCLI.run_prefixes(root, [])), label
        assert is_list(ClaudeCLI.windows_bash_prefixes(root)), label
        assert Server.declared(root) == :none, label

        assert Enum.all?(
                 Gates.criteria(roadmap, hd(roadmap["phases"]), root),
                 & &1.missing
               ),
               label
      end
    end
  end
end
