defmodule Roster.Board do
  @moduledoc "Holds the volunteer shifts and closes the past ones on a timer."

  use GenServer

  require Logger

  def start_link(opts \ []) do
    GenServer.start_link(__MODULE__, opts, name: Keyword.get(opts, :name, __MODULE__))
  end

  def add(server \ __MODULE__, shift), do: GenServer.call(server, {:add, shift})

  def list(server \ __MODULE__), do: GenServer.call(server, :list)

  @doc "Removes the past shifts now and returns how many went."
  @spec sweep(GenServer.server()) :: :ok
  def sweep(server \ __MODULE__), do: GenServer.call(server, :sweep)

  def add_from_directory(server \ __MODULE__, volunteer_id) do
    case Roster.Directory.lookup(volunteer_id) do
      {:ok, shift} ->
        added = add(server, shift)
        Roster.Directory.confirm(shift)
        added

      {:error, reason} ->
        Logger.error("directory #{volunteer_id} failed: #{inspect(reason)}")
        {:error, reason}
    end
  end

  @impl true
  def init(opts) do
    every = Keyword.get(opts, :sweep_every, Application.get_env(:roster, :sweep_every, 60_000))
    Process.send_after(self(), :sweep, every)
    {:ok, %{shifts: [], every: every}}
  end

  @impl true
  def handle_call({:add, shift}, _from, state) do
    {:reply, :ok, %{state | shifts: [shift | state.shifts]}}
  end

  def handle_call(:list, _from, state), do: {:reply, Enum.reverse(state.shifts), state}

  def handle_call(:sweep, _from, state) do
    {kept, gone} = split_past(state.shifts)
    {:reply, length(gone), %{state | shifts: kept}}
  end

  @impl true
  def handle_info(:sweep, state) do
    {kept, gone} = split_past(state.shifts)
    IO.inspect(length(gone), label: "closed")
    Process.send_after(self(), :sweep, state.every)
    {:noreply, %{state | shifts: kept}}
  end

  defp split_past(shifts) do
    today = Date.utc_today()
    Enum.split_with(shifts, fn shift -> Date.compare(shift.date, today) != :lt end)
  end
end
