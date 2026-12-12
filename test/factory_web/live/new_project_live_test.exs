defmodule FactoryWeb.NewProjectLiveTest do
  @moduledoc """
  A valid form creates the project with the chosen domain and navigates to its page; an
  invalid name or an empty request shows the error WITHOUT calling the planner; and `/board`
  links to `/projects/new`.

  The configured provider (`:provider` in the `:factory` env) is swapped for a forwarder that
  delegates to `Factory.Provider.Fake` with this test's needle: the exercised path
  (`start_async/3` inside the LiveView) takes no provider by parameter. This touches GLOBAL
  state, so `on_exit` restores it and nothing else in this file runs in parallel with it
  (`FactoryWeb.ConnCase` is not `async: true`).
  """

  use FactoryWeb.ConnCase

  import Ecto.Query, only: [from: 2]
  import Phoenix.LiveViewTest

  alias Factory.Projects.Project
  alias Factory.Provider.Fake
  alias Factory.Repo
  alias Factory.Tasks.Task
  alias Mix.Tasks.Factory.Plan

  defmodule ForwardingProvider do
    @moduledoc false
    @behaviour Factory.Provider

    @impl Factory.Provider
    def chat(request, opts) do
      needle = Application.fetch_env!(:factory, :new_project_test_needle)
      Fake.chat(request, Keyword.put(opts, :needle, needle))
    end
  end

  setup do
    provider_before = Application.get_env(:factory, :provider)
    Application.put_env(:factory, :provider, ForwardingProvider)

    on_exit(fn ->
      case provider_before do
        nil -> Application.delete_env(:factory, :provider)
        module -> Application.put_env(:factory, :provider, module)
      end

      Application.delete_env(:factory, :new_project_test_needle)
    end)

    :ok
  end

  defp task_json(id) do
    %{
      "id" => id,
      "title" => "task #{id}",
      "goal" => "part #{id} of the system exists",
      "context" => "builds on what already exists",
      "areas" =>
        ["lib/example_#{id}.ex", "test/example_#{id}_test.exs"] ++
          if(id == 1, do: ["_management/ci.json"], else: []),
      "criteria" => [
        %{
          "text" => "part #{id} works",
          "command" => "mix test test/example_#{id}_test.exs"
        }
      ],
      "dependencies" => []
    }
  end

  defp valid_plan(count), do: %{"tasks" => Enum.map(1..count, &task_json/1)}

  defp script_provider!(map) do
    text = "Here is the plan:\n\n```json\n#{Jason.encode!(map)}\n```\n"

    {:ok, needle} =
      Fake.start(script: [Fake.response(blocks: [%{type: :text, text: text}])])

    Application.put_env(:factory, :new_project_test_needle, needle)
    needle
  end

  defp submit(view, params) do
    view
    |> form("#new-project-form", new_project: params)
    |> render_submit()
  end

  describe "valid form" do
    test "creates the project with the chosen domain and navigates to its page", %{conn: conn} do
      name = "project-#{System.unique_integer([:positive])}"
      script_provider!(valid_plan(8))

      {:ok, view, _html} = live(conn, ~p"/projects/new")

      submit(view, %{
        "name" => name,
        "domain" => "presentation",
        "request" => "build a presentation deck"
      })

      {new_path, _flash} = assert_redirect(view, 30_000)

      project = Repo.get_by!(Project, name: name)
      assert project.domain == "presentation"
      assert new_path == ~p"/board?project_id=#{project.id}"

      assert Repo.aggregate(from(t in Task, where: t.project_id == ^project.id), :count) == 8
    end
  end

  describe "blank domain" do
    test "falls back to software instead of persisting an empty string", %{conn: conn} do
      name = "project-#{System.unique_integer([:positive])}"
      script_provider!(valid_plan(8))

      {:ok, view, _html} = live(conn, ~p"/projects/new")

      submit(view, %{"name" => name, "domain" => "", "request" => "do something"})

      assert_redirect(view, 30_000)

      project = Repo.get_by!(Project, name: name)
      assert project.domain == "software"
    end
  end

  describe "invalid form — does not call the planner" do
    test "an invalid name shows the error and neither creates a project nor calls the provider",
         %{conn: conn} do
      needle = script_provider!(valid_plan(8))

      {:ok, view, _html} = live(conn, ~p"/projects/new")

      html =
        submit(view, %{
          "name" => "Project With Spaces",
          "domain" => "software",
          "request" => "do something"
        })

      assert html =~ "slug"
      refute Repo.get_by(Project, name: "Project With Spaces")
      assert Fake.seen(needle) == []
    end

    test "an empty request shows the error and does not call the provider", %{conn: conn} do
      needle = script_provider!(valid_plan(8))
      name = "project-#{System.unique_integer([:positive])}"

      {:ok, view, _html} = live(conn, ~p"/projects/new")

      html = submit(view, %{"name" => name, "domain" => "software", "request" => "  "})

      assert html =~ "empty"
      refute Repo.get_by(Project, name: name)
      assert Fake.seen(needle) == []
    end
  end

  describe "a conception stopped at step E (R-F10)" do
    defp text_response(body), do: Fake.response(blocks: [%{type: :text, text: body}])

    defp chained_critic do
      phase = %{
        "id" => "P5",
        "title" => "checkout",
        "objective" => "the buyer pays",
        "deliverables" => ["checkout"],
        "milestone" => %{
          "criterion" => "checkout works",
          "command" => "npm test -- tests/pix && npm run test:e2e -- e2e/checkout.spec.ts"
        },
        "planned_tasks" => Enum.map(1..8, &"task #{&1}"),
        "depends_on" => []
      }

      text_response(
        "## Critique\n- x\n\n## Revised conception\nrevised\n\n```json\n" <>
          Jason.encode!(%{"phases" => [phase]}) <> "\n```\n"
      )
    end

    defp research(front) do
      text_response(
        "```json\n" <>
          Jason.encode!(%{
            "front" => front,
            "summary" => "s",
            "findings" => ["f"],
            "sources" => ["https://x.dev"],
            "gaps" => []
          }) <> "\n```\n"
      )
    end

    test "shows the refusal as a sentence, without an Elixir tuple", %{conn: conn} do
      name = "project-#{System.unique_integer([:positive])}"
      root = Path.join(System.tmp_dir!(), "new-project-#{System.unique_integer([:positive])}")
      on_exit(fn -> File.rm_rf(root) end)
      {:ok, _project} = Plan.ensure_project(name, root, "software")

      {:ok, needle} =
        Fake.start(
          script: [
            text_response("## Objective\nx\n\n## Assumptions\n- Assumption: web"),
            research("market"),
            research("platform"),
            research("visual"),
            text_response("## Audience\nsomeone\n"),
            chained_critic(),
            chained_critic()
          ]
        )

      Application.put_env(:factory, :new_project_test_needle, needle)

      {:ok, view, _html} = live(conn, ~p"/projects/new")

      view
      |> form("#new-project-form",
        new_project: %{
          "name" => name,
          "domain" => "software",
          "request" => "a shop",
          "pictures" => "drawings"
        }
      )
      |> render_submit(%{"mode" => "conceive"})

      render_async(view, 30_000)
      error = view |> element("#new-project-error") |> render()
      assert hd(hd(Fake.seen(needle)).messages).content =~ "The client chose no photographs"

      assert error =~ "the roadmap&#39;s milestone for P5 chains commands"
      assert error =~ "run again to let the critic fix it"
      refute error =~ "{:"
      refute error =~ "{&quot;"
    end
  end

  describe "/board links to /projects/new" do
    test "the project list shows the New project button", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/board")

      assert has_element?(view, "#new-project-link[href='/projects/new']")
    end
  end

  test "the page draws the road of the project: seven steps, the request first", %{conn: conn} do
    {:ok, view, _html} = live(conn, ~p"/projects/new")

    assert has_element?(view, ".road li", "Conceive")
    assert has_element?(view, ".road li", "Deliver")
    assert view |> render() |> String.split("<li style=\"--i:") |> length() == 8
    assert has_element?(view, "#new-project-form textarea")
  end
end
