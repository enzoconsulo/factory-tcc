defmodule Factory.Stack do
  @moduledoc """
  Decides a project's technology stack, with no model call: deterministic and testable
  without a database. Letting the model choose the stack biases it toward the familiar
  (Python in 58% of the cases where it was not the best fit, arXiv 2503.17181); the table
  below is a closed decision and lives ONLY here, in code (single source).

  Rule: a technology NAMED in the request binds (only the name counts: "like Trello" is not
  a stack); an unspoken request uses the default path of its `type`; a deviation from the
  default needs a criterion from a closed list plus a reason. Phoenix/Elixir is not the
  default of any type: it only enters when the request names Elixir/Phoenix/LiveView.

  A named technology REPLACES the layer it competes with (front end, back end, tests) in the
  default path, it does not merely add to it: naming "Elixir" must expel the whole Node back
  end, not just the `node` label.
  """

  @default_paths %{
    "cli" => ~w(node node-test),
    "web" => ~w(react typescript vite node fastify),
    "api" => ~w(node fastify zod sqlite),
    "data" => ~w(python uv pandas pytest),
    "deck" => ~w(python-pptx),
    "document" => ~w(python-docx markdown)
  }

  @deviation_criteria ~w(platform ecosystem integration deploy)a

  # Closed vocabulary technology name -> label. A list (not a map) so matching follows this
  # order deterministically.
  @vocabulary [
    {"react", "react"},
    {"typescript", "typescript"},
    {"vite", "vite"},
    {"fastify", "fastify"},
    {"elixir", "elixir"},
    {"phoenix", "phoenix"},
    {"liveview", "liveview"},
    {"node", "node"},
    {"python", "python"},
    {"pandas", "pandas"},
    {"sqlite", "sqlite"},
    {"postgres", "postgres"}
  ]

  # Which LAYER each label belongs to. A nameable label that competes with no layer (e.g.
  # `postgres`) is absent and never displaces anything from the default.
  @layers %{
    "react" => :frontend,
    "typescript" => :frontend,
    "vite" => :frontend,
    "liveview" => :frontend,
    "node" => :backend,
    "fastify" => :backend,
    "zod" => :backend,
    "sqlite" => :backend,
    "python" => :backend,
    "uv" => :backend,
    "pandas" => :backend,
    "elixir" => :backend,
    "phoenix" => :backend,
    "node-test" => :test,
    "pytest" => :test
  }

  @typedoc "What the planner returns, before it goes through the resolver."
  @type proposal :: %{
          type: String.t(),
          stack: [String.t()],
          deviation: nil | %{criterion: atom(), reason: String.t()}
        }

  @typedoc "The resolver's verdict."
  @type result :: %{
          type: String.t(),
          labels: [String.t()],
          fixed_by_user: boolean(),
          deviation: nil | %{criterion: atom(), reason: String.t()}
        }

  @doc "The closed table `type -> labels of the default path`."
  @spec default_paths() :: %{String.t() => [String.t()]}
  def default_paths, do: @default_paths

  @doc "The known types: the keys of `default_paths/0`."
  @spec types() :: [String.t()]
  def types, do: Map.keys(@default_paths)

  @doc "The closed list of deviation criteria, as atoms."
  @spec deviation_criteria() :: [atom()]
  def deviation_criteria, do: @deviation_criteria

  @doc """
  Resolves the stack of a request. `request` is the user's text; `proposal` is what the
  planner returned. A technology named in the `request` beats the `proposal` and the rest is
  completed from the type's table, minus the layers the named ones cover. With no name, uses
  the table; if the `proposal` differs from it without a valid `deviation`, the deviation is
  dropped and the default comes back. A type outside the table with no name in the request
  is an error: there is no default path to complete.
  """
  @spec resolve(String.t(), proposal()) :: {:ok, result()} | {:error, :unknown_type}
  def resolve(request, proposal) do
    named = named_in(request)
    default = Map.get(@default_paths, proposal.type)

    cond do
      named != [] -> {:ok, resolve_named(proposal, default, named)}
      default != nil -> {:ok, resolve_by_type(proposal, default)}
      true -> {:error, :unknown_type}
    end
  end

  defp resolve_named(proposal, default, named) do
    covered = named |> Enum.map(&layer/1) |> Enum.reject(&is_nil/1) |> MapSet.new()
    kept = Enum.reject(default || [], &(layer(&1) in covered))

    %{type: proposal.type, labels: Enum.uniq(named ++ kept), fixed_by_user: true, deviation: nil}
  end

  defp layer(label), do: Map.get(@layers, label)

  defp resolve_by_type(proposal, default) do
    proposed = Enum.uniq(proposal.stack)

    if Enum.sort(proposed) != Enum.sort(default) and valid_deviation?(proposal.deviation) do
      %{
        type: proposal.type,
        labels: proposed,
        fixed_by_user: false,
        deviation: proposal.deviation
      }
    else
      %{type: proposal.type, labels: default, fixed_by_user: false, deviation: nil}
    end
  end

  defp valid_deviation?(%{criterion: criterion, reason: reason}) when is_binary(reason) do
    criterion in @deviation_criteria and String.trim(reason) != ""
  end

  defp valid_deviation?(_deviation), do: false

  defp named_in(request) do
    text = String.downcase(request)

    for {name, label} <- @vocabulary, Regex.match?(~r/\b#{name}\b/, text), do: label
  end
end
