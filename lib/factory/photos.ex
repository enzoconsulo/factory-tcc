defmodule Factory.Photos do
  @moduledoc """
  Free-licence photographs of the real things a product shows (FAB-407.34), so that a bakery
  shows bread and not a bread drawn out of shapes.

  The brief names the subjects (`## Photo subjects`, one English query per line, or `none`).
  `fetch/3` asks Pexels when `PEXELS_API_KEY` is set and Openverse (no key) otherwise, downloads
  up to 3 photos per subject into a folder and writes `photos.json` beside them: file,
  subject, size, description, author, source page and licence of each, the credit every use
  needs. A subject that fails (no network, no result) is skipped: the product is drawn instead.
  """

  require Logger

  @per_subject 3
  @max_subjects 6
  @candidates 12
  @min_width 1000
  @max_bytes 6_000_000
  @manifest "photos.json"
  @pexels "https://api.pexels.com/v1/search"
  @openverse "https://api.openverse.org/v1/images/"

  @type photo :: %{
          required(String.t()) => String.t() | integer() | nil
        }

  @doc """
  The queries of the `## Photo subjects` section of a brief; `[]` when the section is absent or
  says `none`.

      iex> Factory.Photos.subjects("## Photo subjects\\n- sourdough bread\\n- bakery counter\\n\\n## Keywords\\nx")
      ["sourdough bread", "bakery counter"]

      iex> Factory.Photos.subjects("## Photo subjects\\nnone\\n")
      []
  """
  @spec subjects(String.t()) :: [String.t()]
  def subjects(brief) do
    case Regex.run(~r/^## Photo subjects[ \t]*\R(.*?)(?=^## |\z)/msu, brief,
           capture: :all_but_first
         ) do
      [section] ->
        section
        |> String.split(~r/\R/u)
        |> Enum.map(&(&1 |> String.trim() |> String.trim_leading("-") |> String.trim()))
        |> Enum.reject(&(&1 == "" or String.downcase(&1) == "none"))
        |> Enum.uniq()
        |> Enum.take(@max_subjects)

      nil ->
        []
    end
  end

  @doc "The photos already in `dir` (its `photos.json`); `[]` when there is none."
  @spec list(Path.t()) :: [photo()]
  def list(dir) do
    with {:ok, text} <- File.read(Path.join(dir, @manifest)),
         {:ok, photos} when is_list(photos) <- Jason.decode(text) do
      photos
    else
      _ -> []
    end
  end

  @doc """
  Downloads the photos of `subjects` into `dir` and writes `photos.json`; returns them. A `dir`
  that already has `photos.json` is kept as it is (a rerun asks nothing). Options: `:plug` (a
  `Req.Test` stub) and `:key` (the Pexels key; default the `:pexels_key` config, from `PEXELS_API_KEY`).
  """
  @spec fetch(Path.t(), [String.t()], keyword()) :: [photo()]
  def fetch(dir, subjects, opts \\ [])
  def fetch(_dir, [], _opts), do: []

  def fetch(dir, subjects, opts) do
    if File.exists?(Path.join(dir, @manifest)) do
      list(dir)
    else
      File.mkdir_p!(dir)
      key = Keyword.get_lazy(opts, :key, fn -> Application.get_env(:factory, :pexels_key) end)
      photos = Enum.flat_map(subjects, &subject_photos(dir, &1, key, opts))
      File.write!(Path.join(dir, @manifest), Jason.encode_to_iodata!(photos, pretty: true))
      photos
    end
  end

  @doc """
  The `<photos>` block of a prompt, the files seen from `relative` (the folder of the HTML that
  uses them); `nil` without photos.
  """
  @spec block([photo()], String.t()) :: String.t() | nil
  def block([], _relative), do: nil

  def block(photos, relative) do
    lines =
      Enum.map(photos, fn p ->
        "- `#{relative}/#{p["file"]}` (#{p["width"]}x#{p["height"]}): #{p["subject"]}" <>
          if(p["description"] in [nil, ""], do: "", else: " (#{p["description"]})")
      end)

    Enum.join(
      [
        "<photos>",
        "Real photographs of this product's things, free to use (author and licence of each in " <>
          "`photos.json`). Show the real things with them, `<img>` with `object-fit: cover` and " <>
          "a written `alt`, instead of drawing them:"
        | lines
      ] ++ ["</photos>"],
      "\n"
    )
  end

  defp subject_photos(dir, subject, key, opts) do
    case find(subject, key, opts) do
      {:ok, found} ->
        found
        |> Enum.take(@per_subject)
        |> Enum.with_index(1)
        |> Enum.flat_map(fn {photo, n} -> download(dir, subject, n, photo, opts) end)

      {:error, reason} ->
        Logger.warning("photos: #{subject}: #{inspect(reason)}")
        []
    end
  end

  # Openverse wants every word, so a long query finds nothing: drop the first word until something
  # comes back or one word is left ("small bakery storefront" -> "bakery storefront").
  defp find(query, key, opts) do
    case {search(query, key, opts), String.split(query, ~r/\s+/, parts: 2, trim: true)} do
      {{:ok, []}, [_first, rest]} -> find(rest, key, opts)
      {result, _words} -> result
    end
  end

  defp search(subject, key, opts) when is_binary(key) and key != "" do
    request(opts,
      url: @pexels,
      params: [query: subject, per_page: @per_subject, orientation: "landscape"],
      headers: [{"authorization", key}]
    )
    |> case do
      {:ok, %{"photos" => photos}} -> {:ok, Enum.map(photos, &pexels/1)}
      other -> {:error, other}
    end
  end

  defp search(subject, _no_key, opts) do
    request(opts,
      url: @openverse,
      params: [
        q: subject,
        license_type: "commercial,modification",
        category: "photograph",
        page_size: @candidates
      ]
    )
    |> case do
      {:ok, %{"results" => results}} -> {:ok, results |> Enum.map(&openverse/1) |> usable()}
      other -> {:error, other}
    end
  end

  defp request(opts, fields) do
    case Req.get(req(opts, fields)) do
      {:ok, %{status: 200, body: body}} when is_map(body) -> {:ok, body}
      {:ok, %{status: status}} -> {:error, {:status, status}}
      {:error, reason} -> {:error, reason}
    end
  end

  defp req(opts, fields),
    do: Req.new([retry: false, receive_timeout: 20_000] ++ fields ++ Keyword.take(opts, [:plug]))

  defp pexels(p) do
    %{
      "url" => get_in(p, ["src", "large"]),
      "width" => p["width"],
      "height" => p["height"],
      "description" => p["alt"],
      "author" => p["photographer"],
      "page" => p["url"],
      "source" => "Pexels",
      "license" => "Pexels License",
      "license_url" => "https://www.pexels.com/license/"
    }
  end

  defp openverse(r) do
    %{
      "url" => r["url"],
      "width" => r["width"],
      "height" => r["height"],
      "description" => r["title"],
      "author" => r["creator"],
      "page" => r["foreign_landing_url"],
      "source" => "Openverse",
      "license" => openverse_license(r["license"], r["license_version"]),
      "license_url" => r["license_url"]
    }
  end

  # "cc0" is its own name; the others are "CC BY", "CC BY-SA"...
  defp openverse_license(code, version) do
    name = String.upcase(code || "")
    name = if String.starts_with?(name, "CC"), do: name, else: "CC " <> name
    String.trim("#{name} #{version}")
  end

  # Openverse mixes snapshots with work: the wide ones, one per title (an archive posts the
  # same picture twice).
  defp usable(photos) do
    photos
    |> Enum.filter(&(is_integer(&1["width"]) and &1["width"] >= @min_width))
    |> Enum.uniq_by(&(&1["description"] || &1["url"]))
  end

  defp download(_dir, _subject, _n, %{"url" => url}, _opts) when url in [nil, ""], do: []

  defp download(dir, subject, n, photo, opts) do
    file = "#{slug(subject)}-#{n}#{extension(photo["url"])}"

    case Req.get(req(opts, url: photo["url"], decode_body: false)) do
      {:ok, %{status: 200, body: body}}
      when is_binary(body) and byte_size(body) > 0 and byte_size(body) <= @max_bytes ->
        File.write!(Path.join(dir, file), body)
        [photo |> Map.delete("url") |> Map.merge(%{"file" => file, "subject" => subject})]

      other ->
        Logger.warning("photos: #{photo["url"]}: #{inspect(other, limit: 3)}")
        []
    end
  end

  defp extension(url) do
    ext =
      url
      |> URI.parse()
      |> Map.get(:path, "")
      |> to_string()
      |> Path.extname()
      |> String.downcase()

    if ext in ~w(.jpg .jpeg .png .webp), do: ext, else: ".jpg"
  end

  defp slug(text) do
    text
    |> String.downcase()
    |> String.replace(~r/[^a-z0-9]+/u, "-")
    |> String.trim("-")
    |> String.slice(0, 40)
  end
end
