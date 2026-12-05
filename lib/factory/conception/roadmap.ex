defmodule Factory.Conception.Roadmap do
  @moduledoc """
  The roadmap of a whole project (FAB-407.4, step E), validated by CODE before anything is
  written. A roadmap is a list of phases, each with an objective, deliverables, an EXECUTABLE
  milestone, 8 to 12 planned tasks and the phases it depends on.

  Refused, with the reason, and nothing is written by the caller:

    * text that is not JSON, or has no `phases` list (`:invalid_json`, `:phases_missing`);
    * a phase missing a field, or with a repeated id (`:invalid_phase`, `:duplicate_phase`);
    * a milestone whose command the criteria allowlist refuses (`:milestone_not_executable`) -
      the SAME sensor (`Factory.Criteria.Allowlist`) the verifier uses at verification time;
    * a phase with fewer than 8 or more than 12 planned tasks (`:planned_tasks_out_of_range`);
    * a dependency on an unknown phase, or a cycle between phases (`:unknown_dependency`,
      `:phase_dependency_cycle`), checked by the planner's own graph walk;
    * a phase with `"interface": true` (it has a screen) in a roadmap without the top-level
      `quality` limits, or limits without a numeric `performance.limit` (in the `url` mode) or
      without one `flow` (`{:invalid_quality, field}`, FAB-705.3);
    * a top-level `surface` absent or outside `surfaces/0` (`{:invalid_surface, value}`), or a
      phase with `"interface": true` in a product whose surface is `none`
      (`{:interface_without_screen, phase_id, surface}`), FAB-407.23;
    * a `quality.screens` the surface does not allow, or a `stage` screen name outside
      `[a-z0-9-]+` (`{:invalid_quality, "screens" | "pages"}`, FAB-705.7).

  `quality` (`contrast`, `axe`, `performance`, `widths`, `pages`, `flows`; `widths` defaults to
  the surface's (`default_widths/1`) and `pages` to `["/"]`), `surface` and the phase's
  `interface` come out normalised: the milestone of an interface phase runs the gates generated
  from them (`Factory.Milestone.Gates`).

  ## How the milestone gets the screens (FAB-705.7)

  `quality.screens` is `"url"` (the milestone captures the running app of the `serve` stage) or
  `"stage"` (the project writes them in its `gate:screens` stage: a native window, a terminal).
  `web` allows `url` only, `mobile` and `desktop` `url` (the default) or `stage`, `terminal`
  `stage` only. In `stage`, `performance` comes out `nil` and `widths` `[]`, `pages` are screen
  NAMES (`[a-z0-9-]+`, default `["main"]`, each a file name) and the block carries
  `"screens": "stage"`; in `url` the block is the one it always was, without the key.

  ## The surface (FAB-407.23)

  Where the product is used: `web`, `mobile`, `desktop`, `terminal` or `none`, ONE value (a
  product with two fronts declares the one of its first interface phase). The validation above
  is for a NEW roadmap (step E); a roadmap written before the field is read by `surface/1`,
  never refused for it. Everything that depends on the surface reads it through `surface/1`.
  """

  alias Factory.Criteria.Allowlist
  alias Factory.Planner

  @min_tasks 8
  @max_tasks 12

  @doc "Accepted number of planned tasks per phase."
  @spec task_range() :: Range.t()
  def task_range, do: @min_tasks..@max_tasks

  @doc """
  Extracts the LAST JSON object that carries `phases` from an agent's answer: a fenced block
  first, else any balanced object in the text.

  Returns `{:ok, map, prose}` where `prose` is the text without that block, or
  `{:error, :response_without_json}` / `{:error, {:invalid_json, reason}}`.
  """
  @spec extract(String.t()) :: {:ok, map(), String.t()} | {:error, term()}
  def extract(text) when is_binary(text) do
    blocks = Regex.scan(~r/```[a-zA-Z]*[ \t]*\r?\n(.*?)\s*```/s, text)

    with_phases =
      blocks
      |> Enum.reverse()
      |> Enum.find(fn [_, body] -> match?({:ok, %{"phases" => _}}, Jason.decode(body)) end)

    # `JsonAnswer` first: its balanced-brace scan survives a ``` inside a string, which cuts the
    # fence regex short. The fence regex stays as the fallback (and for the invalid-block error).
    chosen = loose(text) || with_phases || List.last(blocks)

    case chosen do
      nil ->
        {:error, :response_without_json}

      {map, source} ->
        prose = text |> String.replace(source, "", global: false) |> drop_empty_fences()
        {:ok, map, String.trim(prose)}

      [whole, body] ->
        case Jason.decode(body) do
          {:ok, map} when is_map(map) ->
            {:ok, map, text |> String.replace(whole, "", global: false) |> String.trim()}

          {:ok, _other} ->
            {:error, {:invalid_json, :not_an_object}}

          {:error, reason} ->
            {:error, {:invalid_json, reason}}
        end
    end
  end

  # Taking the JSON out of its fence leaves the fence behind.
  defp drop_empty_fences(text), do: Regex.replace(~r/```[a-zA-Z]*\s*```/, text, "")

  # No fenced block carries `phases`: the roadmap may be unfenced or buried in prose
  # (`Factory.JsonAnswer`, FAB-407.4).
  defp loose(text) do
    case Factory.JsonAnswer.locate(text, "phases") do
      {:ok, map, source} -> {map, source}
      {:error, :not_json} -> nil
    end
  end

  @doc "Validates a decoded roadmap and returns it normalised (trimmed, with defaults)."
  @spec validate(term()) :: {:ok, map()} | {:error, term()}
  def validate(%{"phases" => [_ | _] = phases} = roadmap) do
    with {:ok, phases} <- validate_phases(phases),
         :ok <- validate_dependencies(phases),
         {:ok, surface} <- validate_surface(roadmap["surface"], phases),
         {:ok, quality} <- validate_quality(roadmap["quality"], phases, surface) do
      {:ok, put_quality(%{"surface" => surface, "phases" => phases}, quality)}
    end
  end

  def validate(_other), do: {:error, :phases_missing}

  @surfaces ~w(web mobile desktop terminal none)
  @screen_surfaces ~w(web mobile desktop terminal)
  # The screens modes each surface allows; the first is the default (FAB-705.7).
  @screen_modes %{
    "web" => ["url"],
    "mobile" => ["url", "stage"],
    "desktop" => ["url", "stage"],
    "terminal" => ["stage"],
    "none" => ["url"]
  }
  @surface_atoms Map.new(@surfaces, &{&1, String.to_atom(&1)})

  @doc "The surfaces a roadmap may declare, in the order the doctrine lists them."
  @spec surfaces() :: [String.t()]
  def surfaces, do: @surfaces

  @doc """
  The surface of a roadmap, as an atom. A roadmap written before the field (FAB-407.23) reads
  `:web` when a phase has `"interface": true` and `:none` otherwise.
  """
  @spec surface(map()) :: :web | :mobile | :desktop | :terminal | :none
  def surface(%{} = roadmap) do
    case Map.fetch(@surface_atoms, normalise_surface(roadmap["surface"])) do
      {:ok, atom} -> atom
      :error -> if any_interface?(roadmap["phases"]), do: :web, else: :none
    end
  end

  @doc "The widths a quality block without `widths` takes for `surface`."
  @spec default_widths(atom()) :: [pos_integer()]
  def default_widths(:mobile), do: [390]
  def default_widths(:desktop), do: [1024, 1280]
  def default_widths(_web), do: [375, 768, 1280]

  defp any_interface?(phases) when is_list(phases),
    do: Enum.any?(phases, &match?(%{"interface" => true}, &1))

  defp any_interface?(_other), do: false

  defp normalise_surface(value) when is_binary(value),
    do: value |> String.trim() |> String.downcase()

  defp normalise_surface(_other), do: nil

  # Mandatory on a new roadmap; an interface phase needs a surface with a screen.
  defp validate_surface(value, phases) do
    surface = normalise_surface(value)

    cond do
      surface not in @surfaces ->
        {:error, {:invalid_surface, value}}

      surface in @screen_surfaces ->
        {:ok, surface}

      phase = Enum.find(phases, & &1["interface"]) ->
        {:error, {:interface_without_screen, phase["id"], surface}}

      true ->
        {:ok, surface}
    end
  end

  @default_pages ["/"]
  @default_axe "no serious or critical"
  @metrics ~w(lcp_ms score)
  @contrast_levels ~w(AA AAA)

  @doc "The values the quality block accepts, for the refusal that tells them to the critic."
  @spec quality_values() :: %{contrast: [String.t()], metrics: [String.t()], screens: map()}
  def quality_values, do: %{contrast: @contrast_levels, metrics: @metrics, screens: @screen_modes}

  # The quality limits of the concept (FAB-705.3). Absent is fine while no phase has a screen;
  # once one has, the limits are mandatory - the milestone of that phase is generated from them.
  defp validate_quality(nil, phases, _surface) do
    if Enum.any?(phases, & &1["interface"]),
      do: {:error, {:invalid_quality, "quality"}},
      else: {:ok, nil}
  end

  defp validate_quality(%{} = quality, _phases, surface) do
    with {:ok, mode} <- screens_mode(quality["screens"], surface),
         {:ok, contrast} <- contrast(quality["contrast"]),
         {:ok, axe} <- axe(quality["axe"]),
         {:ok, performance} <- performance(quality["performance"], mode),
         {:ok, widths} <- widths(quality["widths"], surface, mode),
         {:ok, pages} <- pages(quality["pages"], mode),
         {:ok, flows} <- flows(quality["flows"]) do
      quality = %{
        "contrast" => contrast,
        "axe" => axe,
        "performance" => performance,
        "widths" => widths,
        "pages" => pages,
        "flows" => flows
      }

      {:ok, if(mode == "stage", do: Map.put(quality, "screens", "stage"), else: quality)}
    end
  end

  defp validate_quality(_other, _phases, _surface), do: {:error, {:invalid_quality, "quality"}}

  defp screens_mode(value, surface) do
    modes = Map.fetch!(@screen_modes, surface)

    cond do
      value == nil -> {:ok, hd(modes)}
      (mode = value |> text() |> String.downcase()) in modes -> {:ok, mode}
      true -> {:error, {:invalid_quality, "screens"}}
    end
  end

  defp put_quality(roadmap, nil), do: roadmap
  defp put_quality(roadmap, quality), do: Map.put(roadmap, "quality", quality)

  defp contrast(nil), do: {:ok, "AA"}

  defp contrast(level) do
    level = level |> text() |> String.upcase()
    if level in @contrast_levels, do: {:ok, level}, else: {:error, {:invalid_quality, "contrast"}}
  end

  defp axe(nil), do: {:ok, @default_axe}

  defp axe(value) do
    case text(value) do
      "" -> {:error, {:invalid_quality, "axe"}}
      axe -> {:ok, axe}
    end
  end

  defp performance(_performance, "stage"), do: {:ok, nil}

  defp performance(%{"limit" => limit} = performance, _url) when is_number(limit) do
    metric = text(performance["metric"])

    if metric in @metrics,
      do: {:ok, %{"metric" => metric, "limit" => limit}},
      else: {:error, {:invalid_quality, "performance.metric"}}
  end

  defp performance(_other, _url), do: {:error, {:invalid_quality, "performance.limit"}}

  defp widths(_widths, _surface, "stage"), do: {:ok, []}
  defp widths(nil, surface, _url), do: {:ok, default_widths(@surface_atoms[surface])}

  defp widths([_ | _] = widths, _surface, _url) do
    if Enum.all?(widths, &(is_integer(&1) and &1 > 0)),
      do: {:ok, widths},
      else: {:error, {:invalid_quality, "widths"}}
  end

  defp widths(_other, _surface, _url), do: {:error, {:invalid_quality, "widths"}}

  defp pages(nil, "stage"), do: {:ok, ["main"]}
  defp pages(nil, _url), do: {:ok, @default_pages}

  # A stage screen name is a file name in the `gate:screens` folder: nothing that leaves it.
  defp pages(list, "stage") when is_list(list) do
    names = Enum.map(list, &text/1)

    if names != [] and Enum.all?(names, &(&1 =~ ~r/\A[a-z0-9-]+\z/)),
      do: {:ok, names},
      else: {:error, {:invalid_quality, "pages"}}
  end

  defp pages(list, _url) when is_list(list) do
    case list |> Enum.map(&text/1) |> Enum.reject(&(&1 == "")) do
      [] -> {:error, {:invalid_quality, "pages"}}
      pages -> {:ok, pages}
    end
  end

  defp pages(_other, _mode), do: {:error, {:invalid_quality, "pages"}}

  defp flows(list) when is_list(list) do
    case list |> Enum.map(&text/1) |> Enum.reject(&(&1 == "")) do
      [] -> {:error, {:invalid_quality, "flows"}}
      flows -> {:ok, flows}
    end
  end

  defp flows(_other), do: {:error, {:invalid_quality, "flows"}}

  defp validate_phases(phases) do
    phases
    |> Enum.with_index(1)
    |> Enum.reduce_while({:ok, []}, fn {phase, index}, {:ok, acc} ->
      case validate_phase(phase, index, acc) do
        {:ok, normalized} -> {:cont, {:ok, [normalized | acc]}}
        {:error, _reason} = error -> {:halt, error}
      end
    end)
    |> case do
      {:ok, acc} -> {:ok, Enum.reverse(acc)}
      error -> error
    end
  end

  defp validate_phase(%{} = phase, index, previous) do
    id = text(phase["id"])

    with :ok <- required(index, id, "id"),
         :ok <- unique(id, previous),
         :ok <- required(id, text(phase["title"]), "title"),
         :ok <- required(id, text(phase["objective"]), "objective"),
         {:ok, deliverables} <- non_empty_list(id, phase["deliverables"], "deliverables"),
         {:ok, milestone} <- validate_milestone(id, phase["milestone"]),
         {:ok, tasks} <- validate_tasks(id, phase["planned_tasks"]),
         {:ok, deps} <- depends_on(id, phase["depends_on"]),
         {:ok, interface} <- interface(id, phase["interface"]) do
      normalized = %{
        "id" => id,
        "title" => text(phase["title"]),
        "objective" => text(phase["objective"]),
        "deliverables" => deliverables,
        "milestone" => milestone,
        "planned_tasks" => tasks,
        "depends_on" => deps
      }

      {:ok, if(interface, do: Map.put(normalized, "interface", true), else: normalized)}
    end
  end

  defp validate_phase(_other, index, _previous), do: {:error, {:invalid_phase, index, "object"}}

  # `"interface": true` marks a phase with a screen (FAB-705.3). Only `true` is written back: an
  # absent key IS `false`, so a roadmap written before the key existed reads the same and the
  # critic's frozen-phase check (`Factory.Conception.Phases`) still compares like with like.
  defp interface(_id, value) when value in [nil, false], do: {:ok, false}
  defp interface(_id, true), do: {:ok, true}
  defp interface(id, _other), do: {:error, {:invalid_phase, id, "interface"}}

  defp required(where, "", field), do: {:error, {:invalid_phase, where, field}}
  defp required(_where, _value, _field), do: :ok

  defp unique(id, previous) do
    if Enum.any?(previous, &(&1["id"] == id)), do: {:error, {:duplicate_phase, id}}, else: :ok
  end

  defp non_empty_list(id, list, field) when is_list(list) do
    items = list |> Enum.map(&text/1) |> Enum.reject(&(&1 == ""))
    if items == [], do: {:error, {:invalid_phase, id, field}}, else: {:ok, items}
  end

  defp non_empty_list(id, _other, field), do: {:error, {:invalid_phase, id, field}}

  defp validate_milestone(id, %{} = milestone) do
    criterion = text(milestone["criterion"])
    command = text(milestone["command"])

    cond do
      criterion == "" ->
        {:error, {:invalid_phase, id, "milestone.criterion"}}

      command == "" ->
        {:error, {:milestone_not_executable, id, :no_command}}

      true ->
        case Allowlist.check_here(command) do
          {:ok, _argv} -> {:ok, %{"criterion" => criterion, "command" => command}}
          {:refused, reason} -> {:error, {:milestone_not_executable, id, reason}}
        end
    end
  end

  defp validate_milestone(id, _other), do: {:error, {:milestone_not_executable, id, :no_command}}

  defp validate_tasks(id, tasks) when is_list(tasks) do
    items = tasks |> Enum.map(&text/1) |> Enum.reject(&(&1 == ""))

    if length(items) in @min_tasks..@max_tasks do
      {:ok, items}
    else
      {:error, {:planned_tasks_out_of_range, id, length(items)}}
    end
  end

  defp validate_tasks(id, _other), do: {:error, {:planned_tasks_out_of_range, id, 0}}

  defp depends_on(_id, nil), do: {:ok, []}
  defp depends_on(_id, list) when is_list(list), do: {:ok, Enum.map(list, &text/1)}
  defp depends_on(id, _other), do: {:error, {:invalid_phase, id, "depends_on"}}

  defp validate_dependencies(phases) do
    ids = MapSet.new(phases, & &1["id"])
    graph = Map.new(phases, &{&1["id"], &1["depends_on"]})

    cond do
      Enum.any?(graph, fn {_id, deps} -> Enum.any?(deps, &(&1 not in ids)) end) ->
        {:error, :unknown_dependency}

      Planner.cyclic?(graph) ->
        {:error, :phase_dependency_cycle}

      true ->
        :ok
    end
  end

  defp text(value) when is_binary(value), do: String.trim(value)
  defp text(value) when is_integer(value), do: Integer.to_string(value)
  defp text(_other), do: ""
end
