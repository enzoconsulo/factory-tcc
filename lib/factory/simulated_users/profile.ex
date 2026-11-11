defmodule Factory.SimulatedUsers.Profile do
  @moduledoc """
  The profiles of the simulated users (FAB-705.4, layer a), sampled IN CODE from a recorded
  seed, never invented by the model: the model only writes the narrative over them
  (`Factory.SimulatedUsers.Persona`).

  Every attribute takes a closed value. The tails a panel tends to miss (elderly, low digital
  familiarity, high skepticism, accessibility, outside the target audience) have fixed
  quotas, each forced in a different profile while the panel is large enough: one of each up
  to `:small_panel` (8) profiles, at least `ceil(n * :tail_share)` (5 of 40) above it. The
  attributes not forced come from uniform stratification: a balanced list per attribute,
  shuffled with the seed.

  Determinism uses explicit `:rand` state (`:rand.seed_s/2`, `:rand.uniform_s/1`), never the
  process dictionary, so the same seed gives the same panel in any process.
  """

  @age_bands [:"18-29", :"30-49", :"50-64", :"65+"]
  @levels [:low, :medium, :high]

  @attributes [
    age_band: @age_bands,
    digital_familiarity: @levels,
    hurry: @levels,
    skepticism: @levels,
    accessibility: [:none, :keyboard, :screen_reader],
    device: [:desktop, :mobile],
    audience: [:target, :outside]
  ]

  # tail => {attribute, the values that force it}; a list draws one with the seed.
  @tails [
    elderly: {:age_band, [:"65+"]},
    low_familiarity: {:digital_familiarity, [:low]},
    high_skepticism: {:skepticism, [:high]},
    accessibility: {:accessibility, [:keyboard, :screen_reader]},
    outside: {:audience, [:outside]}
  ]

  @algorithm :exsss
  @small_panel 8
  @tail_share 0.125

  @type level :: :low | :medium | :high

  @type t :: %__MODULE__{
          id: String.t(),
          age_band: :"18-29" | :"30-49" | :"50-64" | :"65+",
          digital_familiarity: level(),
          hurry: level(),
          skepticism: level(),
          accessibility: :none | :keyboard | :screen_reader,
          device: :desktop | :mobile,
          audience: :target | :outside
        }

  defstruct [
    :id,
    :age_band,
    :digital_familiarity,
    :hurry,
    :skepticism,
    :accessibility,
    :device,
    :audience
  ]

  @doc """
  `n` profiles from `seed` (an integer or a `:rand` seed tuple). `opts`: `:small_panel` and
  `:tail_share` override the quota rule. Fewer than five profiles cannot hold one of each
  tail: `{:error, :too_few_for_quotas}`.
  """
  @spec sample(pos_integer(), integer() | tuple(), keyword()) ::
          {:ok, [t()]} | {:error, :too_few_for_quotas}
  def sample(n, seed, opts \\ [])

  def sample(n, _seed, _opts) when is_integer(n) and n < length(@tails),
    do: {:error, :too_few_for_quotas}

  def sample(n, seed, opts) when is_integer(n) do
    state = :rand.seed_s(@algorithm, seed)
    {rows, state} = stratified(n, state)
    {order, state} = shuffle(Enum.to_list(0..(n - 1)), state)
    {profiles, _state} = force_tails(rows, List.to_tuple(order), quota(n, opts), state)

    {:ok,
     profiles
     |> Enum.with_index(1)
     |> Enum.map(fn {row, i} -> struct!(__MODULE__, [{:id, id(i)} | row]) end)}
  end

  @doc "The tails `profile` belongs to, in the order of the quotas."
  @spec tails(t()) :: [atom()]
  def tails(%__MODULE__{} = profile) do
    for {tail, {attribute, values}} <- @tails, Map.fetch!(profile, attribute) in values, do: tail
  end

  @doc "One readable line with every attribute, in Portuguese (it goes into the prompt)."
  @spec describe(t()) :: String.t()
  def describe(%__MODULE__{} = p) do
    [
      "faixa etária #{p.age_band} anos",
      "familiaridade digital #{level(p.digital_familiarity)}",
      "pressa #{level(p.hurry)}",
      "ceticismo #{level(p.skepticism)}",
      "acessibilidade: #{accessibility(p.accessibility)}",
      "aparelho: #{device(p.device)}",
      audience(p.audience)
    ]
    |> Enum.join("; ")
  end

  defp level(:low), do: "baixa"
  defp level(:medium), do: "média"
  defp level(:high), do: "alta"

  defp accessibility(:none), do: "nenhuma necessidade"
  defp accessibility(:keyboard), do: "usa só o teclado"
  defp accessibility(:screen_reader), do: "usa leitor de tela"

  defp device(:desktop), do: "computador"
  defp device(:mobile), do: "celular"

  defp audience(:target), do: "dentro do público-alvo"
  defp audience(:outside), do: "fora do público-alvo"

  defp id(i), do: "u" <> String.pad_leading(Integer.to_string(i), 2, "0")

  defp quota(n, opts) do
    if n <= Keyword.get(opts, :small_panel, @small_panel),
      do: 1,
      else: ceil(n * Keyword.get(opts, :tail_share, @tail_share))
  end

  # One keyword row per profile, each attribute from its own balanced, shuffled column.
  defp stratified(n, state) do
    {columns, state} =
      Enum.map_reduce(@attributes, state, fn {attribute, values}, st ->
        {column, st} = values |> Stream.cycle() |> Enum.take(n) |> shuffle(st)
        {Enum.map(column, &{attribute, &1}), st}
      end)

    {Enum.zip_with(columns, & &1), state}
  end

  # Slot k (round by round, one slot per tail) lands on profile `order[k mod n]`: distinct
  # profiles while `5 * quota <= n`; only n = 9 wraps (10 slots), onto a different tail.
  defp force_tails(rows, order, quota, state) do
    slots = for _round <- 1..quota, tail <- Keyword.values(@tails), do: tail
    n = tuple_size(order)

    {forced, state} =
      slots
      |> Enum.with_index()
      |> Enum.reduce({Map.new(Enum.with_index(rows), fn {r, i} -> {i, r} end), state}, fn
        {{attribute, values}, k}, {by_index, st} ->
          {value, st} = pick(values, st)
          at = elem(order, rem(k, n))
          {Map.update!(by_index, at, &Keyword.put(&1, attribute, value)), st}
      end)

    {Enum.map(0..(n - 1), &Map.fetch!(forced, &1)), state}
  end

  defp pick([value], state), do: {value, state}

  defp pick(values, state) do
    {i, state} = :rand.uniform_s(length(values), state)
    {Enum.at(values, i - 1), state}
  end

  defp shuffle(list, state) do
    {keyed, state} =
      Enum.map_reduce(list, state, fn item, st ->
        {u, st} = :rand.uniform_s(st)
        {{u, item}, st}
      end)

    {keyed |> Enum.sort_by(&elem(&1, 0)) |> Enum.map(&elem(&1, 1)), state}
  end
end
