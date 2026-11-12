defmodule Factory.SimulatedUsersTest do
  @moduledoc """
  FAB-705.4 (R-E4c): an approved phase milestone ENQUEUES the simulated users run (never a gate);
  the run measures the reference path, drives the personas, writes the report in evidence and
  turns `Rules.decide/1` into corrective tasks that replay the reference path.

  The provider and the browser are doubles (`Provider.Fake`, `Browser.Fake`); the app is
  `with_app: fn _p, fun -> fun.("http://stub") end`. The Playwright adapter with a stub driver is
  in `playwright_test.exs`.

  `async: false`: the Oban instance is global and the tests change the application env.
  """

  use Factory.DataCase, async: false
  use Oban.Testing, repo: Factory.Repo

  import Ecto.Query, only: [from: 2]

  alias Factory.Projects.Milestone
  alias Factory.Projects.Phase
  alias Factory.Projects.PlanningRun
  alias Factory.Projects.Project
  alias Factory.Provider.Fake
  alias Factory.SimulatedUsers
  alias Factory.SimulatedUsers.Browser.Fake, as: Browser
  alias Factory.SimulatedUsers.Browser.Playwright
  alias Factory.SimulatedUsers.Profile
  alias Factory.SimulatedUsers.Report
  alias Factory.SimulatedUsers.Worker
  alias Factory.Tasks.Area
  alias Factory.Tasks.Criterion
  alias Factory.Tasks.Task
  alias Factory.Tools.ProcessTree

  @stub Path.expand("../../support/fixtures/simulated_users/stub_driver.mjs", __DIR__)

  @tasks [
    %{
      "id" => "T1",
      "goal" => "Enviar o formulário",
      "start_path" => "/",
      "success" => %{"role" => "heading", "name" => "Pronto"},
      "reference" => [
        %{"kind" => "click", "role" => "button", "name" => "Começar"},
        %{"kind" => "click", "role" => "button", "name" => "Enviar"}
      ]
    },
    %{"id" => "T2", "goal" => "Sem caminho de referência", "start_path" => "/"}
  ]

  @screens %{
    "/" => %{snapshot: ~s(button "Começar"), on: %{{"click", "Começar"} => "/form"}},
    "/form" => %{
      snapshot: ~s(textbox "Nome"\nbutton "Enviar"),
      on: %{{"click", "Enviar"} => "/done"}
    },
    "/done" => %{snapshot: ~s(heading "Pronto"), on: %{}}
  }

  setup do
    previous = Application.get_env(:factory, :simulated_users)
    on_exit(fn -> restore(previous) end)

    root = Path.join(System.tmp_dir!(), "simusers-#{System.unique_integer([:positive])}")
    File.mkdir_p!(root)
    on_exit(fn -> File.rm_rf(root) end)

    project =
      %Project{}
      |> Project.changeset(%{name: "simusers-#{System.unique_integer([:positive])}", path: root})
      |> Repo.insert!()

    phases =
      for {version, i} <- Enum.with_index(~w(P1 P2 P3), 1) do
        %Phase{}
        |> Phase.changeset(%{
          project_id: project.id,
          version: version,
          title: version,
          position: i
        })
        |> Repo.insert!()
      end

    roadmap = %{"phases" => Enum.map(~w(P1 P2 P3), &%{"id" => &1, "title" => &1})}
    %{project: project, root: root, phases: phases, roadmap: roadmap}
  end

  defp restore(nil), do: Application.delete_env(:factory, :simulated_users)
  defp restore(value), do: Application.put_env(:factory, :simulated_users, value)

  defp enable(overrides \\ %{}) do
    Application.put_env(:factory, :simulated_users, Map.merge(%{enabled: true}, overrides))
  end

  defp write_tasks(root, tasks \\ @tasks) do
    dir = Path.join([root, "_management", "simulated_users"])
    File.mkdir_p!(dir)
    File.write!(Path.join(dir, "tasks.json"), Jason.encode!(tasks))
  end

  defp entry(roadmap, id), do: Enum.find(roadmap["phases"], &(&1["id"] == id))

  describe "maybe_enqueue/3" do
    test "on, first phase and tasks.json: one job, once; middle phase, no tasks.json, off: none",
         %{project: project, root: root, roadmap: roadmap, phases: [p1 | _]} do
      enable(%{at: [:first, :last]})

      assert {:ok, 0} = SimulatedUsers.maybe_enqueue(project, roadmap, entry(roadmap, "P1"))
      refute_enqueued(worker: Worker)

      write_tasks(root)
      assert {:ok, 1} = SimulatedUsers.maybe_enqueue(project, roadmap, entry(roadmap, "P1"))
      assert {:ok, 0} = SimulatedUsers.maybe_enqueue(project, roadmap, entry(roadmap, "P1"))
      assert [_one] = all_enqueued(worker: Worker, args: %{project_id: project.id})
      assert_enqueued(worker: Worker, args: %{phase_id: p1.id})

      assert {:ok, 0} = SimulatedUsers.maybe_enqueue(project, roadmap, entry(roadmap, "P2"))
      assert {:ok, 1} = SimulatedUsers.maybe_enqueue(project, roadmap, entry(roadmap, "P3"))

      enable(%{enabled: false})
      assert :disabled = SimulatedUsers.maybe_enqueue(project, roadmap, entry(roadmap, "P1"))
    end

    test "the job is never retried by itself: max_attempts 1, on its own queue",
         %{project: project, root: root, roadmap: roadmap} do
      enable()
      write_tasks(root)
      {:ok, 1} = SimulatedUsers.maybe_enqueue(project, roadmap, entry(roadmap, "P1"))

      assert [%Oban.Job{max_attempts: 1, queue: "simulated_users"}] =
               all_enqueued(worker: Worker)
    end
  end

  describe "run/3" do
    setup %{project: project, phases: [p1 | _]} do
      task =
        %Task{}
        |> Task.changeset(%{project_id: project.id, code: "T-001", title: "form", status: :done})
        |> Repo.insert!()

      Repo.insert!(Area.changeset(%Area{}, %{task_id: task.id, path: "lib/form.ex"}))

      Repo.insert!(
        Milestone.changeset(%Milestone{}, %{
          phase_id: p1.id,
          title: "m",
          task_code: "T-001",
          position: 1
        })
      )

      :ok
    end

    defp reply(map) do
      Fake.response(
        blocks: [%{type: :text, text: Jason.encode!(map)}],
        input_tokens: 1_000,
        cache_read_tokens: 0,
        output_tokens: 200
      )
    end

    defp act(kind, name),
      do: reply(%{"thought" => "vou", "action" => %{"kind" => kind, "name" => name}})

    defp give_up,
      do: reply(%{"thought" => "não achei o botão", "action" => %{"kind" => "give_up"}})

    defp built, do: reply(%{"narrative" => "Uma pessoa comum.", "cannot" => []})
    defp answer, do: reply(%{"answer" => "Um formulário."})
    defp answers, do: reply(%{"answers" => ["Travei.", "Igual."]})

    defp succeeds,
      do: [built(), act("click", "Começar"), answer(), act("click", "Enviar"), answers()]

    defp fails, do: [built(), act("click", "Começar"), answer(), give_up(), answers()]

    defp profiles do
      for i <- 1..3 do
        %Profile{
          id: "u0#{i}",
          age_band: :"30-49",
          digital_familiarity: :medium,
          hurry: :medium,
          skepticism: :low,
          accessibility: :none,
          device: :desktop,
          audience: :target
        }
      end
    end

    defp run(project, phase, script, extra \\ []) do
      {:ok, needle} = Fake.start(script: script)
      {:ok, fake} = Browser.start(screens: @screens)

      opts =
        Keyword.merge(
          [
            needle: needle,
            browser: Browser,
            browser_opts: [fake: fake],
            with_app: fn _project, fun -> fun.("http://stub") end,
            profiles: profiles(),
            seed: 42
          ],
          extra
        )

      {SimulatedUsers.run(project, phase, opts), fake}
    end

    test "two personas stuck on the same element: report, one corrective that replays T1, spend",
         %{project: project, root: root, phases: [p1 | _]} do
      enable(%{personas: 3, tasks_per_persona: 5})
      write_tasks(root)

      {result, fake} = run(project, p1, succeeds() ++ fails() ++ fails())

      assert {:ok, %{status: :ran, path: path}} = result
      assert path =~ ~r"_management/evidence/simulated-users-P1-\d{4}-\d{2}-\d{2}\.md$"
      report = File.read!(path)
      assert report =~ Report.limits()
      assert report =~ "T2"
      assert report =~ "no reference"
      refute File.exists?(path <> ".tmp")
      refute Browser.open?(fake)

      assert File.exists?(Path.join([root, "_management", "simulated_users", "driver.mjs"]))

      assert [corrective] =
               Repo.all(from(t in Task, where: t.project_id == ^project.id and t.code != "T-001"))

      assert %{status: :ready, priority: :high, code: "T-002"} = corrective
      assert corrective.context =~ "Começar"
      assert corrective.context =~ "u02"
      assert corrective.context =~ "u03"
      assert corrective.context =~ Path.relative_to(path, root)

      assert ["lib/form.ex"] =
               Repo.all(from(a in Area, where: a.task_id == ^corrective.id, select: a.path))

      assert [%Criterion{level: :executed, command: command, needs_app: true}] =
               Repo.all(from(c in Criterion, where: c.task_id == ^corrective.id))

      assert command == "node _management/simulated_users/driver.mjs replay T1"

      assert [%PlanningRun{reason: "simulated users, phase P1, usability"} = spend] =
               Repo.all(from(r in PlanningRun, where: r.project_id == ^project.id))

      assert Decimal.compare(spend.cost_usd, Decimal.new(0)) == :gt
      assert spend.model == "sonnet-5"
    end

    test "a reference that does not reach its success drops the task with a note",
         %{project: project, root: root, phases: [p1 | _]} do
      enable(%{personas: 3})
      broken = put_in(hd(@tasks), ["reference"], [%{"kind" => "click", "name" => "Começar"}])
      write_tasks(root, [broken])

      {result, _fake} = run(project, p1, [])

      assert {:ok, %{status: :not_run, path: path}} = result
      assert File.read!(path) =~ "reference broken"
      assert Repo.aggregate(from(t in Task, where: t.project_id == ^project.id), :count) == 1
    end

    test "the app that does not come up: report not run, no task, no spend",
         %{project: project, root: root, phases: [p1 | _]} do
      enable(%{personas: 3})
      write_tasks(root)

      {result, _fake} =
        run(project, p1, [], with_app: fn _project, _fun -> {:failed, %{reason: :exited}} end)

      assert {:ok, %{status: :not_run, path: path}} = result
      assert File.read!(path) =~ "not run"
      assert Repo.aggregate(from(t in Task, where: t.project_id == ^project.id), :count) == 1
      assert Repo.all(from(r in PlanningRun, where: r.project_id == ^project.id)) == []
    end
  end

  describe "run/3 with the Playwright adapter" do
    test "an unavailable browser: the report says not run and why, no task, no provider call",
         %{project: project, root: root, phases: [p1 | _]} do
      enable(%{personas: 6})
      write_tasks(root)
      pid_file = Path.join(root, "driver.pid")
      {:ok, needle} = Fake.start(script: [])

      assert {:ok, %{status: :not_run, path: path}} =
               SimulatedUsers.run(project, p1,
                 needle: needle,
                 browser: Playwright,
                 browser_opts: [
                   driver: @stub,
                   env: [{"STUB_MODE", "unavailable"}, {"STUB_PID_FILE", pid_file}]
                 ],
                 with_app: fn _project, fun -> fun.("http://stub") end
               )

      report = File.read!(path)
      assert report =~ "not run"
      assert report =~ "browser_unavailable"
      assert report =~ Report.limits()
      assert Repo.aggregate(from(t in Task, where: t.project_id == ^project.id), :count) == 0
      assert Fake.seen(needle) == []

      pid = pid_file |> File.read!() |> String.trim() |> String.to_integer()

      assert Enum.find_value(1..20, fn _ ->
               not ProcessTree.alive?(pid) or (Process.sleep(100) && nil)
             end)
    end
  end
end
