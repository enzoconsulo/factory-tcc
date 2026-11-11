defmodule Factory.SimulatedUsers.ProfileTest do
  @moduledoc """
  The profile sampler of the simulated users (FAB-705.4, layer a): deterministic by the seed,
  with fixed quotas for the tails, each tail in distinct profiles.
  """

  use ExUnit.Case, async: true

  alias Factory.SimulatedUsers.Profile

  @seeds 1..50
  @sizes [5, 6, 8, 9, 40]

  @domains %{
    age_band: [:"18-29", :"30-49", :"50-64", :"65+"],
    digital_familiarity: [:low, :medium, :high],
    hurry: [:low, :medium, :high],
    skepticism: [:low, :medium, :high],
    accessibility: [:none, :keyboard, :screen_reader],
    device: [:desktop, :mobile],
    audience: [:target, :outside]
  }

  # Written from the card, not from the module: the five tails and what marks each one.
  defp tails do
    [
      elderly: &(&1.age_band == :"65+"),
      low_familiarity: &(&1.digital_familiarity == :low),
      high_skepticism: &(&1.skepticism == :high),
      accessibility: &(&1.accessibility != :none),
      outside: &(&1.audience == :outside)
    ]
  end

  defp quota(n) when n <= 8, do: 1
  defp quota(n), do: trunc(Float.ceil(n * 0.125))

  test "the same seed gives the same list, with n profiles of closed values" do
    for seed <- @seeds, n <- @sizes do
      assert {:ok, profiles} = Profile.sample(n, seed)
      assert {:ok, ^profiles} = Profile.sample(n, seed)
      assert length(profiles) == n
      assert profiles |> Enum.map(& &1.id) |> Enum.uniq() |> length() == n

      for profile <- profiles, {attribute, values} <- @domains do
        assert Map.fetch!(profile, attribute) in values
      end
    end
  end

  test "each tail reaches its quota, and the tails sit in distinct profiles" do
    for seed <- @seeds, n <- @sizes do
      {:ok, profiles} = Profile.sample(n, seed)

      for {tail, marks?} <- tails() do
        count = Enum.count(profiles, marks?)
        assert count >= quota(n), "seed #{seed}, n #{n}: #{tail} has #{count}"
      end

      carriers = Enum.count(profiles, fn p -> Enum.any?(tails(), fn {_, m} -> m.(p) end) end)
      assert carriers >= min(n, 5 * quota(n)), "seed #{seed}, n #{n}: #{carriers} carriers"
    end
  end

  test "with n <= 8 the five tails fit in five different profiles" do
    for seed <- @seeds, n <- [5, 6, 8] do
      {:ok, profiles} = Profile.sample(n, seed)
      assert distinct_representatives?(Keyword.values(tails()), profiles), "seed #{seed}, n #{n}"
    end
  end

  test "different seeds give different lists" do
    for n <- @sizes do
      lists = for seed <- @seeds, do: elem(Profile.sample(n, seed), 1)
      assert lists |> Enum.uniq() |> length() > 1
    end
  end

  test "fewer than five profiles cannot hold the quotas" do
    assert Profile.sample(4, 1) == {:error, :too_few_for_quotas}
  end

  test "describe/1 gives one readable line with every attribute" do
    {:ok, [profile | _]} = Profile.sample(5, 7)
    line = Profile.describe(profile)

    refute line =~ "\n"
    assert line =~ "faixa etária"
    assert line =~ "familiaridade digital"
    assert line =~ "acessibilidade"
  end

  # A tail-to-profile assignment where no profile serves two tails (backtracking, 5 tails).
  defp distinct_representatives?([], _profiles), do: true

  defp distinct_representatives?([marks? | rest], profiles) do
    profiles
    |> Enum.with_index()
    |> Enum.filter(fn {profile, _} -> marks?.(profile) end)
    |> Enum.any?(fn {_, i} -> distinct_representatives?(rest, List.delete_at(profiles, i)) end)
  end
end
