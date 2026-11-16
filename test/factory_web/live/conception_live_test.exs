defmodule FactoryWeb.ConceptionLiveTest do
  @moduledoc """
  FAB-407.4 part 2, the panel side of the conception: a project `awaiting_approval` shows its
  SUMMARY, the tile thumbnails and one Approve button per tile, and approving releases the plan
  with the chosen tile; the new-project form can start a conception, in a supervised task.
  """

  use FactoryWeb.ConnCase

  import Phoenix.LiveViewTest

  alias Factory.Conception
  alias Factory.Projects.Project
  alias Factory.Provider.Fake
  alias Factory.Repo

  # How long the whole conception started by the form may take until the page redirects: seven
  # fake answers, the artifacts written, the project created and committed (git process spawns),
  # the two tiles, the capture refused at once by the missing browser. The property is the order
  # (the redirect comes when `Conception.run` is over), not the time. Measured on Windows in the
  # same partition: alone 1.8-2.2 s (11 runs); with `mix test test/factory/conception` beside it
  # 1.9-2.9 s (12 runs); with `test/factory/conception test/factory/autopilot` and `test/factory/
  # queue test/factory/publishing` in two loops beside it 2.7-6.2 s (15 runs), past the old 5 s
  # bound as in the CI, and then the whole test (mount and submit included) 4.1-8.0 s (12 more
  # runs). 3x the worst.
  @conception_ms 24_000

  # A real 1x1 PNG, so the data URI in the page is a valid image.
  @png Base.decode64!(
         "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mP8z8BQDwAEhQGAhKmMIQAAAABJRU5ErkJggg=="
       )

  setup do
    root = Path.join(System.tmp_dir!(), "conception-live-#{System.unique_integer([:positive])}")
    on_exit(fn -> File.rm_rf(root) end)
    %{root: root}
  end

  defp awaiting_project!(root, opts \\ []) do
    project =
      %Project{}
      |> Project.changeset(%{
        name: "conceived-#{System.unique_integer([:positive])}",
        path: root,
        conception_state: Keyword.get(opts, :state, "awaiting_approval")
      })
      |> Repo.insert!()

    dir = Conception.directory(project)
    File.mkdir_p!(Path.join(dir, "style-tiles"))
    File.write!(Path.join(dir, "SUMMARY.md"), "## Problem\nhabits slip away\n")

    for n <- 1..Keyword.get(opts, :tiles, 3) do
      File.write!(Path.join(dir, "style-tiles/tile-#{n}.html"), "<html>#{n}</html>")
      # Tile 2 has no preview: the page must cope with the PNG being absent.
      if n != 2, do: File.write!(Path.join(dir, "style-tiles/tile-#{n}.png"), @png)
    end

    project
  end

  describe "a project awaiting approval" do
    test "shows the summary, the thumbnails and one Approve button per tile", %{
      conn: conn,
      root: root
    } do
      project = awaiting_project!(root)
      {:ok, view, html} = live(conn, ~p"/board?project_id=#{project.id}")

      assert html =~ "habits slip away"
      assert has_element?(view, "#conception-#{project.id}-tiles img[alt='Style tile 1']")
      assert has_element?(view, "#conception-#{project.id}-tiles img[alt='Style tile 3']")
      refute has_element?(view, "#conception-#{project.id}-tiles img[alt='Style tile 2']")
      assert html =~ "Preview not captured"
      assert html =~ "data:image/png;base64,"

      for n <- 1..3, do: assert(has_element?(view, "#conception-#{project.id}-approve-#{n}"))
    end

    test "Approve on a tile releases the plan and records the choice", %{conn: conn, root: root} do
      project = awaiting_project!(root)
      {:ok, view, _html} = live(conn, ~p"/board?project_id=#{project.id}")

      view |> element("#conception-#{project.id}-approve-3") |> render_click()

      assert %Project{conception_state: "approved", conception_tile: 3} =
               Repo.get!(Project, project.id)

      assert Conception.ensure_plannable(project.id) == :ok
      assert File.read!(Path.join(Conception.directory(project), "APPROVAL.md")) =~ "tile 3"
      refute has_element?(view, "#conception-#{project.id}")
      assert render(view) =~ "Conception approved"
    end

    test "a project already approved or never conceived shows no gate", %{conn: conn, root: root} do
      approved = awaiting_project!(root, state: "approved")
      {:ok, view, _html} = live(conn, ~p"/board?project_id=#{approved.id}")
      refute has_element?(view, "#conception-#{approved.id}")
    end
  end

  describe "starting a conception from the new-project form" do
    defmodule ForwardingProvider do
      @moduledoc false
      @behaviour Factory.Provider

      @impl Factory.Provider
      def chat(request, opts) do
        needle = Application.fetch_env!(:factory, :conception_live_needle)
        Fake.chat(request, Keyword.put(opts, :needle, needle))
      end
    end

    defp text(body), do: Fake.response(blocks: [%{type: :text, text: body}])

    defp research(front) do
      body =
        Jason.encode!(%{"summary" => "s", "findings" => ["f"], "sources" => [], "gaps" => []})

      text("```json\n#{body}\n```\n(#{front})")
    end

    defp roadmap_json do
      phase = fn id ->
        %{
          "id" => id,
          "title" => "phase #{id}",
          "objective" => "o",
          "deliverables" => ["d"],
          "milestone" => %{"criterion" => "c", "command" => "mix test test/x_test.exs"},
          "planned_tasks" => Enum.map(1..8, &"t#{&1}"),
          "depends_on" => []
        }
      end

      Jason.encode!(%{"phases" => [phase.("P1")]})
    end

    test "runs Conception.run in the background and lands on the project awaiting approval", %{
      conn: conn
    } do
      provider_before = Application.get_env(:factory, :provider)
      browser_before = Application.get_env(:factory, :conception_browser)
      Application.put_env(:factory, :provider, ForwardingProvider)
      Application.put_env(:factory, :conception_browser, "/nonexistent/browser")

      on_exit(fn ->
        restore(:provider, provider_before)
        restore(:conception_browser, browser_before)
        Application.delete_env(:factory, :conception_live_needle)
      end)

      critic =
        text(
          "## Critique\n- x\n\n## Revised conception\nrevised\n\n```json\n#{roadmap_json()}\n```"
        )

      summary =
        text("## Problem\nhabits\n\n```html\n<html>1</html>\n```\n```html\n<html>2</html>\n```\n")

      {:ok, needle} =
        Fake.start(
          script:
            [
              text("## Objective\nx"),
              research("market"),
              research("platform"),
              research("visual"),
              text("## MVP\nsmall\n\n```json\n#{roadmap_json()}\n```"),
              critic,
              summary
              # step G (FAB-407.19): one call per style tile, any order
            ] ++
              List.duplicate(
                text("```html
<html>tile</html>
```"),
                3
              )
        )

      Application.put_env(:factory, :conception_live_needle, needle)
      name = "conceived-#{System.unique_integer([:positive])}"
      on_exit(fn -> File.rm_rf(Path.join(File.cwd!(), "generated-projects/#{name}")) end)

      {:ok, view, _html} = live(conn, ~p"/projects/new")
      assert has_element?(view, "#new-project-conceive")

      view
      |> form("#new-project-form",
        new_project: %{"name" => name, "domain" => "software", "request" => "a habit tracker"}
      )
      |> render_submit(%{"mode" => "conceive"})

      {path, _flash} = assert_redirect(view, @conception_ms)
      project = Repo.get_by!(Project, name: name)

      assert path == ~p"/board?project_id=#{project.id}"
      assert project.conception_state == "awaiting_approval"
      assert [_, _, _] = Conception.tiles(project)
      assert Conception.summary(project) =~ "PREVIEW NOT CAPTURED"
    end

    defp restore(key, nil), do: Application.delete_env(:factory, key)
    defp restore(key, value), do: Application.put_env(:factory, key, value)
  end
end
