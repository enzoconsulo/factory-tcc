defmodule Factory.Planner.Unbuildable do
  @moduledoc """
  What a plan asks of a builder that no builder can produce (FAB-305.9, R-U13). A builder writes
  text and runs only the approved commands: an `areas` path that is a binary file (the PNGs of
  the Expo template in R-U7c) and a dependency command no ecosystem approves
  (`pip install -r requirements-dev.txt` in R-U7b, `Factory.Ecosystems.unapproved_mutators/0`)
  never pass, and the reviewer refuses them by conformity. A binary area is no finding when the
  task generates it (a script of its own run by a criterion) or names the official scaffold that
  produces it (`Factory.Ecosystems.scaffolds/0`, R-U15). Only the paths and the text of the plan
  are read, never a file.
  """

  alias Factory.Ecosystems

  @binary ~w(.png .jpg .jpeg .gif .webp .bmp .ico .icns .ttf .otf .woff .woff2 .mp3 .wav .mp4 .pdf .zip)

  @type finding ::
          %{task: term(), path: String.t()}
          | %{task: term(), phrase: String.t(), ecosystem: atom()}

  @doc """
  The findings of `tasks` (plan maps, string keys): each binary area, then each unapproved
  installer phrase named, as whole words, in the title, the context or a criterion command.
  """
  @spec findings([map()]) :: [finding()]
  def findings(tasks) do
    phrases =
      Enum.map(Ecosystems.unapproved_mutators(), fn {id, phrase} ->
        {id, pattern(phrase), phrase}
      end)

    for task <- tasks, finding <- binary_areas(task) ++ installers(task, phrases), do: finding
  end

  # A task whose criterion command runs a text file of its own areas (`node
  # scripts/screenshots.js` writing `screenshots/home.png`) generates its binaries: no finding.
  # shortcut: only `<program> <file>` counts (not `uv run python <file>`), widen it when a real
  # plan with a generator run another way comes back with this finding.
  defp binary_areas(task) do
    {binary, text} =
      task["areas"]
      |> List.wrap()
      |> Enum.filter(&is_binary/1)
      |> Enum.map(&String.trim/1)
      |> Enum.split_with(&(Path.extname(String.downcase(&1)) in @binary))

    run =
      task["criteria"]
      |> List.wrap()
      |> Enum.map(&command/1)
      |> Enum.filter(&is_binary/1)
      |> Enum.flat_map(&script/1)

    if Enum.any?(text, &(&1 in run)) or scaffolded?(task),
      do: [],
      else: Enum.map(binary, &%{task: task["id"], path: &1})
  end

  # A task that names an official scaffold (`npx create-expo-app`, as whole words) gets its
  # binaries from it: `Factory.Queue.ManagedScaffold` copies them into the areas (R-U15).
  defp scaffolded?(task) do
    text = text(task)
    Enum.any?(Ecosystems.scaffolds(), &Regex.match?(pattern(&1), text))
  end

  defp installers(task, phrases) do
    text = text(task)

    for {id, regex, phrase} <- phrases,
        Regex.match?(regex, text),
        do: %{task: task["id"], phrase: phrase, ecosystem: id}
  end

  # The title, the context and the criterion commands: where a plan names a command.
  defp text(task) do
    [task["title"], task["context"] | Enum.map(List.wrap(task["criteria"]), &command/1)]
    |> Enum.filter(&is_binary/1)
    |> Enum.join("\n")
  end

  # The file a command runs as its first argument: `node ./scripts/a.js` runs `scripts/a.js`;
  # `mix test test/a.exs` and `node --test t.js` run no file of their own.
  defp script(command) do
    case String.split(command) do
      [_program, file | _] -> [String.trim_leading(file, "./")]
      _other -> []
    end
  end

  defp command(%{"command" => command}), do: command
  defp command(_criterion), do: nil

  # Whole words: `yarn.lock` or `npm-install` is no `yarn`/`npm install`. A one-token phrase
  # (`yarn`) is the bare program, alone or with flags, as `Factory.Ecosystems` matches it.
  defp pattern(phrase) do
    words = phrase |> String.split() |> Enum.map_join("\\s+", &Regex.escape/1)
    bare = if String.contains?(phrase, " "), do: "", else: "(?!\\s+[^\\s-])"
    Regex.compile!("(?<![\\w./-])" <> words <> "(?![\\w/-]|\\.\\w)" <> bare)
  end
end
