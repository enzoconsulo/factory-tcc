defmodule FactoryWeb.ConceptionLiveTest do
  @moduledoc """
  FAB-407.4 part 2, the panel side of the conception: a project `awaiting_approval` shows its
  SUMMARY, the tile thumbnails and one Approve button per tile, and approving releases the plan
  with the chosen tile; the new-project form can start a conception, in a supervised task.
  """

  use FactoryWeb.ConnCase

  import Phoenix.LiveViewTest

  alias Factory.Conception
  alias Factory.DesignLibrary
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

  defmodule ForwardingProvider do
    @moduledoc false
    @behaviour Factory.Provider

    @impl Factory.Provider
    def chat(request, opts) do
      needle = Application.fetch_env!(:factory, :conception_live_needle)
      Fake.chat(request, Keyword.put(opts, :needle, needle))
    end
  end

  # The provider of the whole app answers from `needle`, and the capture finds no browser.
  defp forward_to(needle) do
    provider_before = Application.get_env(:factory, :provider)
    browser_before = Application.get_env(:factory, :conception_browser)
    Application.put_env(:factory, :provider, ForwardingProvider)
    Application.put_env(:factory, :conception_browser, "/nonexistent/browser")
    Application.put_env(:factory, :conception_live_needle, needle)

    on_exit(fn ->
      restore(:provider, provider_before)
      restore(:conception_browser, browser_before)
      Application.delete_env(:factory, :conception_live_needle)
    end)
  end

  defp restore(key, nil), do: Application.delete_env(:factory, key)
  defp restore(key, value), do: Application.put_env(:factory, key, value)

  defp tile_answer,
    do: Fake.response(blocks: [%{type: :text, text: "```html\n<html>tile</html>\n```"}])

  # The presets of tiles 4 to 6 in the fixture.
  defp fixture_presets, do: DesignLibrary.presets_for("a habit tracker", 3)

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
    File.write!(Path.join(dir, "request.md"), "a habit tracker")
    File.write!(Path.join(dir, "CONCEPCAO.md"), "## MVP\nsmall\n")
    count = Keyword.get(opts, :tiles, 6)

    records =
      for n <- 1..count//1 do
        case Enum.at(fixture_presets(), n - 4) do
          preset when n >= 4 ->
            %{"number" => n, "kind" => "preset", "preset" => preset.id, "name" => preset.name}

          _authored ->
            %{"number" => n, "kind" => "authored", "preset" => nil, "name" => "Authored #{n}"}
        end
      end

    File.write!(Path.join(dir, "style-tiles/tiles.json"), Jason.encode!(records))

    for n <- 1..count//1 do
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

      for n <- 1..3, do: assert(has_element?(view, "#conception-#{project.id}-choose-#{n}"))
      refute has_element?(view, "#conception-#{project.id}-approve-1")
    end

    test "six previews, each with its badge: authored or inspired by the preset", %{
      conn: conn,
      root: root
    } do
      project = awaiting_project!(root)
      {:ok, view, _html} = live(conn, ~p"/board?project_id=#{project.id}")

      for n <- 1..6, do: assert(has_element?(view, "#conception-#{project.id}-tile-#{n}"))

      for n <- 1..3 do
        assert view
               |> element("#conception-#{project.id}-badge-#{n}")
               |> render() =~ "authored"
      end

      for {preset, n} <- Enum.zip(fixture_presets(), 4..6) do
        assert view
               |> element("#conception-#{project.id}-badge-#{n}")
               |> render() =~ "inspired by #{preset.name}"
      end
    end

    test "choosing a style in the selector and clicking adds its preview", %{
      conn: conn,
      root: root
    } do
      used = Enum.map(fixture_presets(), & &1.id)
      {id, name, _kind} = Enum.find(DesignLibrary.catalog(), &(elem(&1, 0) not in used))

      {:ok, needle} =
        Fake.start(script: [], responder: fn _request -> {:ok, tile_answer()} end)

      forward_to(needle)
      project = awaiting_project!(root)
      {:ok, view, _html} = live(conn, ~p"/board?project_id=#{project.id}")

      assert has_element?(view, "#conception-#{project.id}-preset option[value='#{id}']")

      waiting =
        view
        |> form("#conception-#{project.id}-add", %{"preset" => id})
        |> render_submit()

      assert waiting =~ "Drawing"
      render_async(view, 30_000)

      assert has_element?(view, "#conception-#{project.id}-tile-7")

      assert view
             |> element("#conception-#{project.id}-badge-7")
             |> render() =~ "inspired by #{name}"

      assert length(Conception.tiles(project)) == 7
    end

    test "a refused direction shows its sentence", %{conn: conn, root: root} do
      {:ok, needle} = Fake.start(script: [])
      forward_to(needle)
      project = awaiting_project!(root)
      {:ok, view, _html} = live(conn, ~p"/board?project_id=#{project.id}")

      view
      |> form("#conception-#{project.id}-add", %{"preset" => hd(fixture_presets()).id})
      |> render_submit()

      render_async(view, 30_000)
      assert view |> element("#conception-#{project.id}-add-error") |> render() =~ "already"
      refute has_element?(view, "#conception-#{project.id}-tile-7")
    end

    # FAB-407.21: the refined screen and its DESIGN.md, every colour of the header in the HTML.
    defp refine_answer do
      design =
        ~s(---\nname: Ledger\nsurface: web\ncolors:\n  paper: "#fafaf7"\n  ink: "#1a2b3c"\ntypography:\n) <>
          "  display:\n    fontFamily: Fraunces\nrounded:\n  md: 6px\nspacing:\n  base: 8px\n---\n\n" <>
          Enum.map_join(
            ~w(Overview Colors Typography Layout Components Motion) ++ ["Do's and Don'ts"],
            "\n\n",
            &"## #{&1}\n\nAbout #{&1}."
          )

      html = "<html><style>body{background:#fafaf7;color:#1a2b3c}</style>final screen</html>"

      Fake.response(
        blocks: [%{type: :text, text: "```html\n#{html}\n```\n\n```design\n#{design}\n```\n"}]
      )
    end

    test "Choose refines the tile, the final screen shows beside the original, Approve releases",
         %{conn: conn, root: root} do
      {:ok, needle} = Fake.start(script: [], responder: fn _request -> {:ok, refine_answer()} end)
      forward_to(needle)
      project = awaiting_project!(root)
      id = "#conception-#{project.id}"
      {:ok, view, _html} = live(conn, ~p"/board?project_id=#{project.id}")

      waiting = view |> element("#{id}-choose-3") |> render_click()
      assert waiting =~ "refining…"
      render_async(view, 30_000)

      assert has_element?(view, "#{id}-final")
      assert has_element?(view, "#{id}-final img[alt='Style tile 3']")
      assert has_element?(view, "#{id}-final-screen")
      assert has_element?(view, "#{id}-choose-another")
      refute has_element?(view, "#{id}-choose-1")
      assert Repo.get!(Project, project.id).conception_state == "awaiting_approval"
      assert File.exists?(Path.join(root, "_management/DESIGN.md"))

      view |> element("#{id}-approve-chosen") |> render_click()

      assert %Project{conception_state: "approved", conception_tile: 3} =
               Repo.get!(Project, project.id)

      assert Conception.ensure_plannable(project.id) == :ok

      assert File.read!(Path.join(Conception.directory(project), "APPROVAL.md")) =~
               "_management/DESIGN.md"

      refute has_element?(view, id)
      assert render(view) =~ "Conception approved"
    end

    # FAB-407.32: the sketches of the screens, in the same choice.
    test "the screens are drawn with the choice: the wait says so, then each one opens in motion",
         %{conn: conn, root: root} do
      before = Application.get_env(:factory, :conception)
      Application.put_env(:factory, :conception, Map.put(before, :screens, true))
      on_exit(fn -> Application.put_env(:factory, :conception, before) end)

      screen = fn id, title, final ->
        %{
          "id" => id,
          "title" => title,
          "phase" => "P1",
          "final" => final,
          "purpose" => "why #{id}"
        }
      end

      map =
        Jason.encode!(%{
          "screens" => [screen.("month", "Month", true), screen.("edit", "Edit", false)]
        })

      test = self()
      answer = &{:ok, Fake.response(blocks: [%{type: :text, text: &1}])}

      responder = fn request ->
        case hd(request.messages).content do
          "Refine" <> _ ->
            {:ok, refine_answer()}

          "Step S - SCREENS" <> _ ->
            answer.("```json\n#{map}\n```")

          "Step S - SCREEN SKETCH" <> _ ->
            send(test, {:drawing, self()})
            receive(do: (:go -> :ok), after: (20_000 -> :ok))
            answer.("```html\n<html>a sketch</html>\n```")
        end
      end

      {:ok, needle} = Fake.start(script: [], responder: responder)
      forward_to(needle)
      project = awaiting_project!(root)
      id = "#conception-#{project.id}"

      File.write!(
        Path.join(Conception.directory(project), "roadmap.json"),
        Jason.encode!(%{"surface" => "web", "phases" => [%{"id" => "P1", "interface" => true}]})
      )

      {:ok, view, _html} = live(conn, ~p"/board?project_id=#{project.id}")
      view |> element("#{id}-choose-3") |> render_click()

      assert_receive {:drawing, drawer}, 20_000
      assert view |> element("#{id}-stage") |> render() =~ "drawing 2 of 2 screens"
      refute has_element?(view, "#{id}-approve-chosen")
      send(drawer, :go)
      render_async(view, 30_000)

      assert has_element?(view, "#{id}-screens")
      assert has_element?(view, "#{id}-screen-month", "why month")
      frame = view |> element("dialog#{id}-sketch-edit[popover] iframe[sandbox]") |> render()
      assert frame =~ "a sketch"

      assert has_element?(
               view,
               "button[popovertarget='#{String.trim_leading(id, "#")}-sketch-edit']"
             )

      refute has_element?(view, "#{id}-screens-error")
    end

    test "a screen that did not come is drawn again from the button, keeping the ones on disk",
         %{conn: conn, root: root} do
      before = Application.get_env(:factory, :conception)
      Application.put_env(:factory, :conception, Map.put(before, :screens, true))
      on_exit(fn -> Application.put_env(:factory, :conception, before) end)

      screen = &%{"id" => &1, "title" => &1, "phase" => "P1", "final" => &2, "purpose" => "why"}
      map = Jason.encode!(%{"screens" => [screen.("month", true), screen.("edit", false)]})
      {:ok, calls} = Agent.start_link(fn -> [] end)
      answer = &{:ok, Fake.response(blocks: [%{type: :text, text: &1}])}

      responder = fn request ->
        case hd(request.messages).content do
          "Refine" <> _ ->
            {:ok, refine_answer()}

          "Step S - SCREENS" <> _ ->
            answer.("```json\n#{map}\n```")

          _sketch ->
            # The sketch of `edit` fails on the call and on its one retry, then comes.
            Agent.update(calls, &[:edit | &1])

            if Agent.get(calls, &length/1) <= 2,
              do: answer.("no html here"),
              else: answer.(~s(```html\n<html><img src="../photos/loaf.jpg"></html>\n```))
        end
      end

      {:ok, needle} = Fake.start(script: [], responder: responder)
      forward_to(needle)
      project = awaiting_project!(root)
      id = "#conception-#{project.id}"

      File.write!(
        Path.join(Conception.directory(project), "roadmap.json"),
        Jason.encode!(%{"surface" => "web", "phases" => [%{"id" => "P1", "interface" => true}]})
      )

      {:ok, view, _html} = live(conn, ~p"/board?project_id=#{project.id}")
      view |> element("#{id}-choose-3") |> render_click()
      render_async(view, 30_000)

      assert has_element?(view, "#{id}-screens-error")
      photos = Conception.photos_dir(project)
      File.mkdir_p!(photos)
      File.write!(Path.join(photos, "loaf.jpg"), "JPEG")
      view |> element("#{id}-sketch-screens") |> render_click()
      render_async(view, 30_000)

      refute has_element?(view, "#{id}-screens-error")
      refute has_element?(view, "#{id}-sketch-screens")
      assert Agent.get(calls, &length/1) == 3

      # The popover's `srcdoc` has no folder: the photo goes in as a data URI.
      frame = view |> element("dialog#{id}-sketch-edit[popover] iframe[sandbox]") |> render()
      assert frame =~ "data:image/jpeg;base64,#{Base.encode64("JPEG")}"
    end

    test "a refine that fails says so in a sentence and still approves the original", %{
      conn: conn,
      root: root
    } do
      {:ok, needle} = Fake.start(script: [], responder: fn _request -> {:ok, tile_answer()} end)
      forward_to(needle)
      project = awaiting_project!(root)
      id = "#conception-#{project.id}"
      {:ok, view, _html} = live(conn, ~p"/board?project_id=#{project.id}")

      view |> element("#{id}-choose-2") |> render_click()
      render_async(view, 30_000)

      error = view |> element("#{id}-refine-error") |> render()
      assert error =~ "refine"
      refute error =~ "{"
      refute has_element?(view, "#{id}-final-screen")

      view |> element("#{id}-choose-another") |> render_click()
      assert has_element?(view, "#{id}-choose-1")
      refute has_element?(view, "#{id}-final")

      # The choice still stands on disk: reopening the page shows it again.
      {:ok, view, _html} = live(conn, ~p"/board?project_id=#{project.id}")
      view |> element("#{id}-approve-chosen") |> render_click()

      assert %Project{conception_state: "approved", conception_tile: 2} =
               Repo.get!(Project, project.id)

      assert File.read!(Path.join(Conception.directory(project), "APPROVAL.md")) =~
               "no DESIGN.md: refine failed"
    end

    test "a conception with no tiles approves with the single button, as before", %{
      conn: conn,
      root: root
    } do
      project = awaiting_project!(root, tiles: 0)
      {:ok, view, _html} = live(conn, ~p"/board?project_id=#{project.id}")

      view |> element("#conception-#{project.id}-approve-default") |> render_click()

      assert %Project{conception_state: "approved", conception_tile: 1} =
               Repo.get!(Project, project.id)

      assert File.read!(Path.join(Conception.directory(project), "APPROVAL.md")) =~ "tile 1"
    end

    test "a project already approved or never conceived shows no gate", %{conn: conn, root: root} do
      approved = awaiting_project!(root, state: "approved")
      {:ok, view, _html} = live(conn, ~p"/board?project_id=#{approved.id}")
      refute has_element?(view, "#conception-#{approved.id}")
    end
  end

  describe "starting a conception from the new-project form" do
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

      Jason.encode!(%{"surface" => "web", "phases" => [phase.("P1")]})
    end

    test "runs Conception.run in the background and lands on the project awaiting approval", %{
      conn: conn
    } do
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
              List.duplicate(tile_answer(), 6)
        )

      forward_to(needle)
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
      assert length(Conception.tiles(project)) == 6
      assert Conception.summary(project) =~ "PREVIEW NOT CAPTURED"
    end
  end
end
