defmodule Factory.Design.References do
  @moduledoc """
  Real products to measure a screen against (FAB-705.16): `priv/design-references/manifest.json`,
  one entry per screen of a consolidated product (company, surface, kind, category, why it is
  professional). The images are NOT versioned (third-party rights): they live in the folder of
  `config :factory, :design_references, dir:` (`DESIGN_REFERENCES_DIR`), as `<id>.<ext>`; without
  the folder or the file, `path` is `nil` and the reference goes in text only.
  """

  alias Factory.DesignLibrary

  @type ref :: %{
          id: String.t(),
          company: String.t(),
          kind: String.t(),
          why: String.t(),
          path: Path.t() | nil
        }

  @doc """
  The `n` references closest to `text` on `surface` (`:web | :mobile | :desktop | :terminal`):
  surface first, then the words the text shares with `category` and `style`, one per company.
  On the web an application (`product`) and a site (`site`) are not mixed when there are `n` of
  the kind of the best match. The same input always gives the same list.
  """
  @spec pick(atom(), String.t(), pos_integer()) :: [ref()]
  def pick(surface, text, n \\ 3) do
    request = DesignLibrary.words(text)

    ranked =
      all()
      |> Enum.filter(&(&1["surface"] == to_string(surface)))
      |> Enum.sort_by(fn r ->
        shared = DesignLibrary.words(r["category"] <> " " <> r["style"])
        {-MapSet.size(MapSet.intersection(request, shared)), r["id"]}
      end)

    ranked
    |> same_kind(n)
    |> Enum.uniq_by(& &1["company"])
    |> Enum.take(n)
    |> Enum.map(&reference/1)
  end

  defp same_kind([%{"kind" => kind} | _] = ranked, n) do
    of_kind = Enum.filter(ranked, &(&1["kind"] == kind))
    if Enum.uniq_by(of_kind, & &1["company"]) |> length() >= n, do: of_kind, else: ranked
  end

  defp same_kind([], _n), do: []

  defp reference(r) do
    %{
      id: r["id"],
      company: r["company"],
      kind: r["kind"],
      why: Enum.join(r["why"], " "),
      path: image(r["id"])
    }
  end

  defp image(id) do
    with dir when is_binary(dir) <- Application.get_env(:factory, :design_references, [])[:dir],
         [path | _] <- Path.wildcard(Path.join(Path.expand(dir), glob_safe(id) <> ".*")) do
      path
    else
      _none -> nil
    end
  end

  defp glob_safe(id), do: String.replace(id, ~r/[^a-z0-9-]/, "")

  defp all do
    :factory
    |> Application.app_dir("priv/design-references/manifest.json")
    |> File.read!()
    |> Jason.decode!()
  end
end
