defmodule Factory.Conception.ScreensTest do
  @moduledoc """
  FAB-407.32: every screen of the product is sketched with the choice of the direction, with the
  fake provider (no spend) and a stub capture. A failure never blocks the approval.
  """

  use Factory.DataCase, async: true

  alias Factory.Conception
  alias Factory.Conception.Screens
  alias Factory.Conception.Step
  alias Factory.Conception.Surface
  alias Factory.Projects.Project
  alias Factory.Provider.Fake
  alias Factory.Tools.Command

  @final "<html><style>body{background:#fafaf7;color:#1a2b3c}</style>final screen</html>"

  setup do
    root = Path.join(System.tmp_dir!(), "screens-#{System.unique_integer([:positive])}")
    on_exit(fn -> File.rm_rf(root) end)

    project =
      %Project{}
      |> Project.changeset(%{
        name: "screens-#{System.unique_integer([:positive])}",
        path: root,
        conception_state: "awaiting_approval"
      })
      |> Repo.insert!()

    %Step{}
    |> Step.changeset(%{project_id: project.id, key: "G", name: "direction", status: "done"})
    |> Repo.insert!()

    tiles = Path.join(Conception.directory(project), "style-tiles")
    File.mkdir_p!(tiles)
    for n <- 1..2, do: File.write!(Path.join(tiles, "tile-#{n}.html"), "<html>tile #{n}</html>")
    write(project, "request.md", "an expense tracker")
    write(project, "CONCEPCAO.md", "## MVP\nsmall")
    write(project, "SUMMARY.md", "## Problem\nmoney slips\n")
    roadmap!(project, "mobile", [{"P1", false}, {"P2", true}, {"P3", true}])

    for args <- [
          ~w(init -q),
          ~w(config user.name Test),
          ~w(config user.email test@example.com),
          ~w(add -A),
          ~w(commit -qm start)
        ],
        do: {:ok, %{code: 0}} = Command.run(root, "git", args)

    %{project: project, root: root}
  end

  defp write(project, file, text),
    do: project |> Conception.directory() |> Path.join(file) |> File.write!(text)

  defp roadmap!(project, surface, phases) do
    phases = for {id, interface} <- phases, do: %{"id" => id, "interface" => interface}
    write(project, "roadmap.json", Jason.encode!(%{"surface" => surface, "phases" => phases}))
  end

  defp screen(id, phase, extra \\ %{}) do
    Map.merge(
      %{
        "id" => id,
        "title" => "Title of #{id}",
        "phase" => phase,
        "final" => false,
        "purpose" => "know #{id} | now",
        "action" => "add",
        "content" => "the signature of #{id}",
        "states" => "empty says so",
        "motion" => "the ring grows",
        "leads_to" => []
      },
      extra
    )
  end

  defp screens do
    [
      screen("month", "P2", %{"final" => true, "leads_to" => ["edit"]}),
      screen("edit", "P2", %{"leads_to" => ["month"]}),
      screen("goals", "P3")
    ]
  end

  defp map_text(list \\ nil),
    do: "```json\n#{Jason.encode!(%{"screens" => list || screens()})}\n```"

  defp refine_text(surface) do
    sections =
      Enum.map_join(
        ~w(Overview Colors Typography Layout Components Motion) ++ ["Do's and Don'ts"],
        "\n\n",
        &"## #{&1}\n\nAbout #{&1}."
      )

    header =
      ~s(---\nname: Ledger\nsurface: #{surface}\ncolors:\n  paper: "#fafaf7"\n  ink: "#1a2b3c"\n) <>
        "typography:\n  display:\n    fontFamily: Fraunces\nrounded:\n  md: 6px\n" <>
        "spacing:\n  base: 8px\n---\n\n"

    "```html\n#{@final}\n```\n\n```design\n#{header}#{sections}\n```\n"
  end

  defp content(request), do: hd(request.messages).content

  defp kind(request) do
    case Regex.run(~r/SCREEN SKETCH: `([^`]+)`/, content(request)) do
      [_, id] -> id
      nil -> if content(request) =~ "Step S - SCREENS", do: :map, else: :refine
    end
  end

  defp sketch_text(id), do: "```html\n<html>sketch of #{id}</html>\n```"

  # Answers by what is asked: `answers` overrides `:map` or a screen id with a list of texts
  # (or errors), one per time it is asked; the last one repeats.
  defp provider(answers \\ %{}, surface \\ "mobile") do
    {:ok, asked} = Agent.start_link(fn -> %{} end)

    {:ok, needle} =
      Fake.start(
        responder: fn request ->
          kind = kind(request)
          turn = Agent.get_and_update(asked, &{Map.get(&1, kind, 0), bump(&1, kind)})
          default = [default(kind, surface)]
          list = Map.get(answers, kind, default)

          case Enum.at(list, turn, List.last(list)) do
            {:error, _reason} = error -> error
            text -> {:ok, Fake.response(blocks: [%{type: :text, text: text}])}
          end
        end
      )

    needle
  end

  defp bump(map, key), do: Map.update(map, key, 1, &(&1 + 1))

  defp default(:map, _surface), do: map_text()
  defp default(:refine, surface), do: refine_text(surface)
  defp default(id, _surface), do: sketch_text(id)

  defp asked(needle), do: needle |> Fake.seen() |> Enum.map(&kind/1)

  defp opts(needle, extra \\ []) do
    capture = fn _html, png, opts ->
      File.write!(png, inspect(opts[:viewport]))
      {:ok, png}
    end

    gate = fn _html, _opts -> {:ok, %{findings: [], unavailable: [], ran: []}} end
    Keyword.merge([needle: needle, capture: capture, gate: gate, screens: true], extra)
  end

  defp choose(project, needle, extra \\ []),
    do: Conception.choose_direction(project, opts(needle, [tile: 1] ++ extra))

  defp sketch_file(root, file), do: Path.join([root, "_management/conception/screens", file])

  defp table(root), do: File.read!(Path.join(root, "_management/SCREENS.md"))

  test "choosing maps the screens, sketches each one and commits all of it with the choice", %{
    project: project,
    root: root
  } do
    test = self()
    needle = provider()
    tell = &send(test, {:progress, &1})

    assert {:ok, %{refined: true, screens_error: nil}} =
             choose(project, needle, on_progress: tell)

    # The final screen is copied, never asked.
    assert [:refine, :map | sketches] = asked(needle)
    assert Enum.sort(sketches) == ["edit", "goals"]

    assert [_refine, map | [one, two]] = Fake.seen(needle)
    assert [_, map_options, sketch_options, _] = Fake.seen_options(needle)
    assert {map.model, map_options[:effort]} == {"opus-5", "medium"}
    assert {one.model, sketch_options[:effort]} == {"sonnet-5", "medium"}
    map_prefix = Enum.map_join(map.prefix, & &1.text)
    for tag <- ~w(<request> <conception> <roadmap> <design>), do: assert(map_prefix =~ tag)

    assert one.prefix == two.prefix
    assert List.last(one.prefix).cache_breakpoint
    prefix = Enum.map_join(one.prefix, & &1.text)
    for tag <- ~w(<request> <screens> <design> <final_screen>), do: assert(prefix =~ tag)
    assert prefix =~ @final

    edit = Enum.find([one, two], &(kind(&1) == "edit"))
    assert content(edit) =~ "the signature of edit"
    assert content(edit) =~ "390x844"
    assert content(edit) =~ Surface.fit(:mobile)
    refute content(edit) =~ "{{"
    refute content(edit) =~ "FIRST REAL SCREEN"

    assert String.trim(File.read!(sketch_file(root, "month.html"))) == @final
    assert File.read!(sketch_file(root, "edit.html")) =~ "sketch of edit"
    for id <- ~w(month edit goals), do: assert(File.exists?(sketch_file(root, id <> ".png")))
    assert File.read!(sketch_file(root, "goals.png")) == "{390, 844}"

    text = table(root)
    assert text =~ "| `month` Title of month | P2 | know month \\| now | add | empty says so |"
    assert text =~ "`_management/conception/screens/edit.html`"
    refute text =~ "no sketch"

    assert_received {:progress, "listing the screens"}
    assert_received {:progress, "drawing 2 of 3 screens"}
    assert_received {:progress, "drawing 3 of 3 screens"}

    # Four calls paid on G, and nothing left for a builder commit to trip on.
    step = Repo.get_by!(Step, project_id: project.id, key: "G")
    assert step.output_tokens == 4 * 210

    assert {:ok, %{code: 0, stdout: ""}} =
             Command.run(root, "git", ["status", "--porcelain", "--", "_management"])
  end

  test "a refused map is asked once more with the reason", %{project: project} do
    bad = map_text([screen("month", "P2", %{"final" => true})])
    needle = provider(%{map: [bad, map_text()]})

    assert {:ok, %{screens_error: nil}} = choose(project, needle)
    assert [:refine, :map, :map | _] = asked(needle)

    again = needle |> Fake.seen() |> Enum.at(2) |> content()
    assert again =~ "REFUSED" and again =~ "the interface phase P3 has no screen"
  end

  test "a map refused twice draws nothing, says why and never blocks the approval", %{
    project: project,
    root: root
  } do
    needle = provider(%{map: ["no json at all"]})

    assert {:ok, %{refined: true, screens_error: why}} = choose(project, needle)
    assert why =~ "the screens were not drawn"
    assert asked(needle) == [:refine, :map, :map]
    refute File.exists?(Path.join(root, "_management/SCREENS.md"))

    assert {:ok, %Project{conception_state: "approved"}} =
             Conception.approve(project)
  end

  test "a sketch that did not come is named, and drawing again asks only for it", %{
    project: project,
    root: root
  } do
    needle = provider(%{"edit" => ["no html"]})

    assert {:ok, %{refined: true, screens_error: why}} = choose(project, needle)
    assert why =~ "`edit`" and why =~ "no fenced html block"
    assert Enum.count(asked(needle), &(&1 == "edit")) == 2
    assert table(root) =~ "no sketch"

    again = provider()
    assert :ok = Screens.sketch(project, opts(again))
    assert asked(again) == ["edit"]
    refute table(root) =~ "no sketch"
    assert %{screens_error: nil} = Conception.chosen(project)

    assert {:ok, %{code: 0, stdout: ""}} =
             Command.run(root, "git", ["status", "--porcelain", "--", "_management"])
  end

  test "the provider down on the map keeps the choice", %{project: project} do
    needle = provider(%{map: [{:error, :timeout}]})
    assert {:ok, %{refined: true, screens_error: why}} = choose(project, needle)
    assert why =~ "the provider failed"
    assert asked(needle) == [:refine, :map]
  end

  test "choosing another direction takes the screens of the previous one away", %{
    project: project,
    root: root
  } do
    assert {:ok, %{screens_error: nil}} = choose(project, provider())
    assert length(Screens.list(project)) == 3

    failing = provider(%{refine: ["no blocks"]})
    assert {:ok, %{refined: false}} = choose(project, failing, tile: 2)
    assert Screens.list(project) == []
    refute File.exists?(sketch_file(root, "edit.html"))
    refute File.exists?(Path.join(root, "_management/SCREENS.md"))
    assert asked(failing) == [:refine, :refine]
  end

  test "switched off, or with no interface phase, nothing is asked", %{
    project: project,
    root: root
  } do
    needle = provider()
    assert {:ok, %{refined: true, screens_error: nil}} = choose(project, needle, screens: false)
    roadmap!(project, "mobile", [{"P1", false}])
    assert {:ok, %{refined: true, screens_error: nil}} = choose(project, needle)
    assert asked(needle) == [:refine, :refine]
    refute File.exists?(Path.join(root, "_management/SCREENS.md"))
  end

  test "a project with no direction chosen draws nothing", %{project: project} do
    needle = provider()
    assert :ok = Screens.sketch(project, opts(needle))
    assert asked(needle) == []
  end

  test "the phase's screens by path, for the milestone reviewer", %{project: project} do
    {:ok, _choice} = choose(project, provider(%{"goals" => ["no html"]}))

    assert Enum.map(Screens.of_phase(project, "P2"), & &1.id) == ["month", "edit"]
    reference = Screens.reference(project, "P2")
    assert reference =~ "screens/edit.html" and reference =~ "screens/month.png"
    assert Screens.reference(project, "P1") == nil
    assert Screens.reference(project, "P3") == nil
  end

  describe "read_map/2" do
    defp refusal(list), do: elem({:error, _} = Screens.read_map(map_text(list), ["P2", "P3"]), 1)

    test "accepts a list that covers the interface phases" do
      assert {:ok, [_, _, _]} = Screens.read_map(map_text(), ["P2", "P3"])
    end

    test "refuses, naming it, each thing the doctrine asks for" do
      [month, edit, goals] = screens()

      for {list, why} <- [
            {[month, edit], "the interface phase P3 has no screen"},
            {[month, edit, %{goals | "phase" => "P1"}], "which is not an interface phase"},
            {[month, edit, %{goals | "phase" => "P9"}], "which is not an interface phase"},
            {[month, %{edit | "final" => true}, goals], "2 screens have"},
            {[%{month | "final" => false}, edit, goals], "0 screens have"},
            {[month, edit, %{goals | "leads_to" => ["nowhere"]}], "leads to \"nowhere\""},
            {[month, edit, %{goals | "id" => "edit"}], "\"edit\" is there twice"},
            {[month, edit, goals, screen("../up", "P2")], "lowercase letters"},
            {[month, edit, goals, "a text"], "not an object"},
            {[], "1 to 12"},
            {[month, goals | for(n <- 1..11, do: screen("s#{n}", "P2"))], "1 to 12"}
          ] do
        assert refusal(list) =~ why
      end

      assert {:error, "it carries no JSON" <> _} = Screens.read_map("prose", ["P2"])
    end
  end
end
