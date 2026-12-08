defmodule Factory.DeliveryTest do
  @moduledoc """
  FAB-407.6: the delivery package of a finished project is checked by code, without a model:
  `DEPLOY.md` step by step, `.env.example` declaring every variable the code reads, a CI, a
  one-page `CHECKLIST.md` and the `## Maintenance` section of the README.
  """

  use ExUnit.Case, async: true

  alias Factory.Delivery

  setup do
    root = Path.join(System.tmp_dir!(), "delivery-#{System.unique_integer([:positive])}")
    File.mkdir_p!(root)
    on_exit(fn -> File.rm_rf(root) end)
    %{root: root}
  end

  defp put!(root, relative, text) do
    path = Path.join(root, relative)
    File.mkdir_p!(Path.dirname(path))
    File.write!(path, text)
  end

  defp complete!(root) do
    put!(root, "DEPLOY.md", "# Deploy\n\n1. Build the release.\n2. Copy it.\n3. Start it.\n")
    put!(root, ".env.example", "# the database\nDATABASE_URL=postgres://localhost/app\n")
    put!(root, ".github/workflows/ci.yml", "name: ci\non: push\n")
    put!(root, "CHECKLIST.md", "# Checklist\n\n- [ ] create the account\n- [ ] buy the domain\n")

    put!(
      root,
      "README.md",
      "# App\n\n## Maintenance\n\nAsk for a change with `mix factory.plan \"...\" --project app`.\n"
    )

    put!(root, "src/db.js", "const url = process.env.DATABASE_URL;\n")
  end

  describe "requirements/1 (R-Z53)" do
    test "names the variables the code reads, and says so when it reads none", %{root: root} do
      put!(root, "scripts/serve.mjs", "const p = process.env.PORT;
")
      put!(root, "_management/driver.mjs", "process.env.FACTORY_APP_URL
")
      assert Enum.any?(Delivery.requirements(root), &(&1 =~ "declares PORT (read by the code)"))

      empty = Path.join(root, "empty")
      File.mkdir_p!(empty)
      assert Enum.any?(Delivery.requirements(empty), &(&1 =~ "declares no variable"))
    end

    test "the phrase and check/1 agree on the same tree", %{root: root} do
      put!(root, "scripts/serve.mjs", "const p = process.env.PORT;
")
      put!(root, ".env.example", "PORT=8081
")
      assert Delivery.check(root, [".env.example"]) == :ok
      assert Enum.any?(Delivery.requirements(root), &(&1 =~ "declares PORT"))

      put!(root, ".env.example", "# PORT=8081
")
      assert {:failed, [%{item: :env_example}]} = Delivery.check(root, [".env.example"])
      assert Enum.any?(Delivery.requirements(root), &(&1 =~ "declares PORT"))
    end
  end

  test "check/2 answers only for the package files asked", %{root: root} do
    put!(root, "src/db.js", "const url = process.env.DATABASE_URL;\n")
    assert items(Delivery.check(root, ["DEPLOY.md"])) == [:deploy]
    assert items(Delivery.check(root, ["DEPLOY.md", ".env.example"])) == [:deploy, :env_example]
    assert items(Delivery.check(root, ["src/db.js"])) == []
    assert "DEPLOY.md" in Delivery.package_files()
  end

  defp items({:failed, problems}), do: Enum.map(problems, & &1.item)
  defp items(:ok), do: []

  test "a project with the five items passes", %{root: root} do
    complete!(root)
    assert Delivery.check(root) == :ok
  end

  test "a variable the code reads and .env.example lacks fails, naming it", %{root: root} do
    complete!(root)
    put!(root, "src/pay.js", "const key = process.env.STRIPE_KEY;\n")

    assert {:failed, [%{item: :env_example, detail: detail}]} = Delivery.check(root)
    assert detail =~ "STRIPE_KEY"
    refute detail =~ "DATABASE_URL"
  end

  test "a commented line does not declare the variable", %{root: root} do
    complete!(root)
    put!(root, "src/pay.js", "const key = process.env[\"STRIPE_KEY\"];\n")
    put!(root, ".env.example", "DATABASE_URL=x\n# STRIPE_KEY=\n")

    assert {:failed, [%{item: :env_example, detail: detail}]} = Delivery.check(root)
    assert detail =~ "STRIPE_KEY"

    put!(root, ".env.example", "DATABASE_URL=x\nexport STRIPE_KEY=\n")
    assert Delivery.check(root) == :ok
  end

  test "the readers of each language are found", %{root: root} do
    put!(root, "app/main.py", "import os\nA = os.getenv(\"PY_A\")\nB = os.environ[\"PY_B\"]\n")
    put!(root, "app/more.py", "C = os.environ.get(\"PY_C\")\n")
    put!(root, "config/runtime.exs", "config :app, key: System.get_env(\"EX_A\")\n")
    put!(root, "lib/app.ex", "System.fetch_env!(\"EX_B\")\n")
    put!(root, "main.go", "x := os.Getenv(\"GO_A\")\n")
    put!(root, "src/main.rs", "let v = env::var(\"RS_A\");\n")
    put!(root, "web/vite.ts", "const u = import.meta.env.VITE_URL;\n")

    assert Delivery.env_vars_read(root) ==
             ~w[EX_A EX_B GO_A PY_A PY_B PY_C RS_A VITE_URL]
  end

  test "a name only in tests, dependencies or builds is not required", %{root: root} do
    put!(root, "test/app_test.exs", "System.get_env(\"ONLY_TEST\")\n")
    put!(root, "tests/test_app.py", "os.getenv(\"ONLY_TESTS\")\n")
    put!(root, "src/__tests__/a.js", "process.env.ONLY_JEST\n")
    put!(root, "src/pay.test.js", "process.env.ONLY_DOT_TEST\n")
    put!(root, "src/pay.spec.ts", "process.env.ONLY_SPEC\n")
    put!(root, "config/test.exs", "System.get_env(\"ONLY_CONFIG_TEST\")\n")
    put!(root, "node_modules/lib/index.js", "process.env.ONLY_NODE_MODULES\n")
    put!(root, "deps/x/lib/x.ex", "System.get_env(\"ONLY_DEPS\")\n")
    put!(root, "_build/dev/x.ex", "System.get_env(\"ONLY_BUILD\")\n")
    put!(root, "dist/app.js", "process.env.ONLY_DIST\n")

    assert Delivery.env_vars_read(root) == []
  end

  test "the factory's own driver does not oblige .env.example", %{root: root} do
    put!(
      root,
      "_management/simulated_users/driver.mjs",
      "const url = process.env.FACTORY_APP_URL, x = process.env.ONLY_IN_MANAGEMENT;\n"
    )

    assert items(Delivery.check(root, [".env.example"])) == []
  end

  test "a project script reading FACTORY_APP_URL does not oblige .env.example", %{root: root} do
    put!(root, "scripts/gate.mjs", "const url = process.env.FACTORY_APP_URL;\n")

    assert items(Delivery.check(root, [".env.example"])) == []
  end

  test "PORT read by a project script is still asked", %{root: root} do
    put!(root, "scripts/serve.mjs", "const port = process.env.PORT;\n")

    assert {:failed, [%{item: :env_example, detail: detail}]} =
             Delivery.check(root, [".env.example"])

    assert detail =~ "PORT"
  end

  test "the variables every runtime sets are ignored", %{root: root} do
    put!(root, "src/a.js", "if (process.env.NODE_ENV && process.env.CI) {}\n")
    put!(root, "lib/a.ex", "System.get_env(\"MIX_ENV\")\n")
    put!(root, "a.py", "os.getenv(\"HOME\"); os.getenv(\"PATH\"); os.getenv(\"PWD\")\n")

    assert Delivery.env_vars_read(root) == []
  end

  test "no variable read and no .env.example is fine", %{root: root} do
    complete!(root)
    File.rm!(Path.join(root, ".env.example"))
    File.rm!(Path.join(root, "src/db.js"))

    assert Delivery.check(root) == :ok
  end

  test "an empty project fails every item but the env one", %{root: root} do
    assert {:failed, problems} = Delivery.check(root)
    assert Enum.sort(items({:failed, problems})) == [:checklist, :ci, :deploy, :readme]
    assert Enum.all?(problems, &(is_binary(&1.detail) and &1.detail != ""))
  end

  test "DEPLOY.md needs three numbered steps", %{root: root} do
    complete!(root)
    put!(root, "DEPLOY.md", "# Deploy\n\n1. Build.\n2. Run.\n")
    assert items(Delivery.check(root)) == [:deploy]
  end

  test "a GitLab CI counts as CI, and a .yaml workflow too", %{root: root} do
    complete!(root)
    File.rm_rf!(Path.join(root, ".github"))
    assert items(Delivery.check(root)) == [:ci]

    put!(root, ".gitlab-ci.yml", "test:\n  script: make\n")
    assert Delivery.check(root) == :ok

    File.rm!(Path.join(root, ".gitlab-ci.yml"))
    put!(root, ".github/workflows/test.yaml", "name: t\n")
    assert Delivery.check(root) == :ok
  end

  test "a CHECKLIST.md longer than one page fails", %{root: root} do
    complete!(root)
    put!(root, "CHECKLIST.md", Enum.map_join(1..61, "\n\n", &"- [ ] step #{&1}"))
    assert items(Delivery.check(root)) == [:checklist]

    put!(root, "CHECKLIST.md", Enum.map_join(1..60, "\n\n", &"- [ ] step #{&1}"))
    assert Delivery.check(root) == :ok
  end

  test "the README needs a maintenance section that cites factory.plan", %{root: root} do
    complete!(root)

    put!(
      root,
      "README.md",
      "# App\n\n## Maintenance\n\nOpen an issue.\n\n## Other\n\nfactory.plan\n"
    )

    assert items(Delivery.check(root)) == [:readme]

    put!(root, "README.md", "# App\n\n## Manutenção\n\nUse `mix factory.plan`.\n")
    assert Delivery.check(root) == :ok
  end
end

defmodule Factory.DeliveryRefusedTest do
  @moduledoc """
  FAB-503.5: a mark `refs/factory/refused/<code>` fails the package while its task is not released:
  `done`, or `cancelled` by a replan with every substitute released (recursively).
  """

  use Factory.DataCase, async: true

  alias Factory.Delivery
  alias Factory.Projects.Project
  alias Factory.Tasks.Task

  setup do
    root = Path.join(System.tmp_dir!(), "delivery-refused-#{System.unique_integer([:positive])}")
    File.mkdir_p!(root)
    on_exit(fn -> File.rm_rf(root) end)

    for args <- [
          ["init", "-q"],
          ["config", "user.email", "factory@test.local"],
          ["config", "user.name", "Factory Test"],
          ["commit", "-q", "--allow-empty", "-m", "initial"],
          ["update-ref", "refs/factory/refused/T-001", "HEAD"]
        ],
        do: {_, 0} = System.cmd("git", args, cd: root)

    project =
      %Project{}
      |> Project.changeset(%{name: "delivery-#{System.unique_integer([:positive])}", path: root})
      |> Repo.insert!()

    %{root: root, project: project}
  end

  defp task!(project, code, status, from \\ nil) do
    %Task{}
    |> Task.changeset(%{
      project_id: project.id,
      code: code,
      title: code,
      status: status,
      replanned_from_id: from && from.id
    })
    |> Repo.insert!()
  end

  defp refused_detail(root) do
    case Delivery.check(root) do
      :ok -> nil
      {:failed, problems} -> Enum.find_value(problems, &(&1.item == :refused && &1.detail))
    end
  end

  test "a cancelled original whose substitutes are all done no longer counts", %{
    root: root,
    project: project
  } do
    original = task!(project, "T-001", :cancelled)
    task!(project, "T-001a", :done, original)
    task!(project, "T-001b", :done, original)

    assert refused_detail(root) == nil
  end

  test "a substitute still blocked keeps the mark of the original", %{
    root: root,
    project: project
  } do
    original = task!(project, "T-001", :cancelled)
    task!(project, "T-001a", :done, original)
    task!(project, "T-001b", :blocked, original)

    assert refused_detail(root) =~ "the main holds work the reviewer refused: T-001"
  end

  test "a cancelled original with no substitute keeps its mark", %{root: root, project: project} do
    task!(project, "T-001", :cancelled)

    assert refused_detail(root) =~ "the main holds work the reviewer refused: T-001"
  end

  test "a substitute replanned in turn counts once its own substitutes are done", %{
    root: root,
    project: project
  } do
    original = task!(project, "T-001", :cancelled)
    task!(project, "T-001a", :done, original)
    second = task!(project, "T-001b", :cancelled, original)
    task!(project, "T-001ba", :done, second)

    assert refused_detail(root) == nil
  end
end
