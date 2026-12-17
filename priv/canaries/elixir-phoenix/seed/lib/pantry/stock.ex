defmodule Pantry.Stock do
  @moduledoc "Holds the shelf items and sweeps the expired ones on a timer."

  use GenServer

  require Logger

  def start_link(opts \\ []) do
    GenServer.start_link(__MODULE__, opts, name: Keyword.get(opts, :name, __MODULE__))
  end

  def add(server \\ __MODULE__, item), do: GenServer.call(server, {:add, item})

  def list(server \\ __MODULE__), do: GenServer.call(server, :list)

  @doc "Removes the expired items now and returns how many went."
  def sweep(server \\ __MODULE__), do: GenServer.call(server, :sweep)

  def add_from_supplier(server \\ __MODULE__, supplier_id) do
    case Pantry.Supplier.fetch(supplier_id) do
      {:ok, item} ->
        added = add(server, item)
        _ = Pantry.Supplier.notify(item)
        added

      {:error, reason} ->
        Logger.error("supplier #{supplier_id} failed: #{inspect(reason)}")
        {:error, reason}
    end
  end

  @impl true
  def init(opts) do
    every = Keyword.get(opts, :sweep_every, Application.get_env(:pantry, :sweep_every, 60_000))
    Process.send_after(self(), :sweep, every)
    {:ok, %{items: [], every: every}}
  end

  @impl true
  def handle_call({:add, item}, _from, state) do
    {:reply, :ok, %{state | items: [item | state.items]}}
  end

  def handle_call(:list, _from, state), do: {:reply, Enum.reverse(state.items), state}

  def handle_call(:sweep, _from, state) do
    {kept, gone} = split_expired(state.items)
    {:reply, length(gone), %{state | items: kept}}
  end

  @impl true
  def handle_info(:sweep, state) do
    {kept, gone} = split_expired(state.items)
    IO.inspect(length(gone), label: "swept")
    Process.send_after(self(), :sweep, state.every)
    {:noreply, %{state | items: kept}}
  end

  defp split_expired(items) do
    today = Date.utc_today()
    Enum.split_with(items, fn item -> Date.compare(item.expires_on, today) != :lt end)
  end
end
