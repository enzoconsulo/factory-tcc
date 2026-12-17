defmodule Factory.Quota do
  @moduledoc """
  The quota hit: recognise it, sleep, and rearm on its own without losing queued work.

  Under a subscription the factory consumes quota rather than paying per token, so hitting
  the limit must be a system state, not the failure of one dispatch:

  1. **Recognise.** The providers already turn a vendor quota response into
     `{:error, {:quota, reopens_at}}`. `hit/2` accepts that, and `reopen_time/1` also
     tolerates a human-readable time (`"5:30pm (America/Sao_Paulo)"`) taken from free text.
  2. **Sleep.** `hit/2` pauses the Oban queues (`Oban.pause_all_queues/0` by default) without
     touching `oban_jobs`: queued work stays where it is, nothing is cancelled.
  3. **Rearm.** A timer fires at the reopening time plus `margin/0` (clock skew). Without a
     readable time it falls back to a capped exponential backoff instead of hanging.

  `state/1` answers what the UI needs: is the quota hit now, and until when?

  It also keeps the last window UTILISATION the provider read at the end of a session
  (`record_windows/2`, FAB-503.4): the CLI reports it in every stream, and the autopilot launches
  one task at a time when `peak_utilization/2` passes `:quota_hold_utilization`. A window counts
  until its own `resetsAt`; one without it counts for 5 h after the reading.

  The pause/resume actions are injectable closures so tests can prove the backoff and the
  parsing without a running Oban. A small fixed map of time zones is enough here; unknown
  zones fall back to UTC (waking a little early beats never waking).
  """

  use GenServer

  alias Factory.Events

  @typedoc "What is known about the quota hit now: whether it is hit and until when."
  @type state :: %{
          hit?: boolean(),
          reopens_at: DateTime.t() | nil,
          next_attempt_at: non_neg_integer() | nil,
          utilization: utilization() | nil
        }

  @typedoc """
  The last windows the provider reported (`Factory.Provider.ClaudeCLI.quota_windows/1`: window
  name -> `%{"utilization" => 0..1, "resetsAt" => epoch}`) and when they were recorded.
  """
  @type utilization :: %{windows: %{String.t() => map()}, at: DateTime.t()}

  # A window without its own `resetsAt` stops counting this long after the reading.
  @fresh_without_reset_s 5 * 3600

  @default_margin :timer.minutes(2)
  @default_initial_backoff :timer.minutes(1)
  @default_max_backoff :timer.hours(1)

  @known_time_zones %{
    "UTC" => 0,
    "GMT" => 0,
    "America/Sao_Paulo" => -3 * 3600,
    "America/New_York" => -4 * 3600,
    "America/Los_Angeles" => -7 * 3600,
    "Europe/London" => 0,
    "Asia/Tokyo" => 9 * 3600
  }

  @months ~w(jan feb mar apr may jun jul aug sep oct nov dec)

  # Optional "Oct 2," date, then a time: `3:30am` / `3am` (ap_*) or `17:30` (24 h), then `(Zone)`.
  # A bare number is NOT a time: "Oct 2" must not read as 02:00.
  @human_time_regex ~r/(?:(?<month>jan|feb|mar|apr|may|jun|jul|aug|sep|oct|nov|dec)[a-z]*\.?\s+(?<day>\d{1,2})(?:st|nd|rd|th)?\b,?\s*)?(?:(?<ap_hour>\d{1,2})(?::(?<ap_min>\d{2}))?\s*(?<ap>[ap]m)\b|(?<h24>\d{1,2}):(?<m24>\d{2}))?\s*(?:\((?<zone>[^)]+)\))?/i

  defstruct [
    :timer,
    pause: &Oban.pause_all_queues/0,
    resume: &Oban.resume_all_queues/0,
    reopens_at: nil,
    next_attempt_at: nil,
    utilization: nil,
    hit?: false,
    attempt: 0,
    margin: @default_margin,
    initial_backoff: @default_initial_backoff,
    max_backoff: @default_max_backoff
  ]

  ## Public API

  @doc """
  Starts the process holding the quota state.

  Accepts `:name` (default `#{inspect(__MODULE__)}`) and the struct keys `:pause`, `:resume`,
  `:margin`, `:initial_backoff`, `:max_backoff`, so tests can avoid Oban.
  """
  @spec start_link(keyword()) :: GenServer.on_start()
  def start_link(opts \\ []) do
    {name, opts} = Keyword.pop(opts, :name, __MODULE__)
    GenServer.start_link(__MODULE__, opts, name: name)
  end

  @doc """
  Records a quota hit. Accepts `{:error, {:quota, reopens_at}}`, `{:quota, reopens_at}` or the
  raw `reopens_at` (`DateTime.t()`, epoch, ISO 8601, human text or `nil`).

  Only the first call (the transition to hit) pauses the queues and emits
  `[:factory, :quota, :hit]`; later calls just reschedule the rearm.
  """
  @spec hit(GenServer.server(), term()) :: :ok
  def hit(server \\ __MODULE__, signal)
  def hit(server, {:error, {:quota, reopens_at}}), do: hit(server, reopens_at)
  def hit(server, {:quota, reopens_at}), do: hit(server, reopens_at)
  def hit(server, reopens_at), do: GenServer.call(server, {:wall, reopens_at})

  @doc "Whether the quota is hit now, and until when."
  @spec state(GenServer.server()) :: state()
  def state(server \\ __MODULE__), do: GenServer.call(server, :state)

  @doc """
  Records the window utilisation read at the end of a session, with the time. `nil` (a stream
  without `rate_limit_event`) keeps the last reading. Never blocks the caller, and is a no-op
  when the server is not running.
  """
  @spec record_windows(GenServer.server(), map() | nil) :: :ok
  def record_windows(server \\ __MODULE__, windows)
  def record_windows(_server, nil), do: :ok

  def record_windows(server, windows) when is_map(windows),
    do: GenServer.cast(server, {:windows, windows, DateTime.utc_now()})

  def record_windows(_server, _other), do: :ok

  @doc """
  The highest utilisation (0..1) among the windows of `utilization` that have not reset by
  `now`, or `nil` when nothing is known. See the moduledoc for the window without `resetsAt`.
  """
  @spec peak_utilization(utilization() | nil, DateTime.t()) :: number() | nil
  def peak_utilization(utilization, now \\ DateTime.utc_now())
  def peak_utilization(nil, _now), do: nil

  def peak_utilization(%{windows: windows, at: at}, now) when is_map(windows) do
    windows
    |> Map.values()
    |> Enum.filter(&(is_map(&1) and is_number(&1["utilization"]) and live?(&1, at, now)))
    |> Enum.map(& &1["utilization"])
    |> Enum.max(fn -> nil end)
  end

  def peak_utilization(_other, _now), do: nil

  defp live?(%{"resetsAt" => resets}, _at, now) when is_integer(resets),
    do: resets > DateTime.to_unix(now)

  defp live?(_window, at, now), do: DateTime.diff(now, at, :second) < @fresh_without_reset_s

  @doc "Shortcut for `state/1`.hit?."
  @spec hit?(GenServer.server()) :: boolean()
  def hit?(server \\ __MODULE__), do: state(server).hit?

  @doc """
  Rearms now, without waiting for the timer: resumes the queues and emits
  `[:factory, :quota, :rearm]`. No effect when the quota is not hit.
  """
  @spec rearm(GenServer.server()) :: :ok
  def rearm(server \\ __MODULE__), do: GenServer.call(server, :rearm)

  @doc "Margin added to the reported time to tolerate clock skew."
  @spec margin() :: pos_integer()
  def margin, do: @default_margin

  @doc """
  Parses `value` as the reopening time, tolerantly. Returns `nil` when it cannot be
  understood; never raises.

  Accepts, in order: `DateTime.t()`, `nil`, Unix epoch (integer), ISO 8601 and a human format
  (`"5:30pm (America/Sao_Paulo)"`, `"17:30 (UTC)"`, `"9am (America/Sao_Paulo)"`). A human
  time has no date: it means the next occurrence of that time in the given zone, since a quota
  reset is always in the future.
  """
  @spec reopen_time(term()) :: DateTime.t() | nil
  def reopen_time(%DateTime{} = value), do: value
  def reopen_time(nil), do: nil

  def reopen_time(value) when is_integer(value) do
    case DateTime.from_unix(value) do
      {:ok, at} -> at
      _ -> nil
    end
  end

  def reopen_time(value) when is_binary(value) do
    case DateTime.from_iso8601(value) do
      {:ok, at, _} -> at
      _ -> human_time(value)
    end
  end

  def reopen_time(_value), do: nil

  @doc """
  Capped exponential backoff for attempt `n` (from 0): `2^n * initial`, never above `cap`.
  """
  @spec exponential_backoff(non_neg_integer(), pos_integer(), pos_integer()) :: pos_integer()
  def exponential_backoff(
        attempt,
        initial \\ @default_initial_backoff,
        cap \\ @default_max_backoff
      )
      when attempt >= 0 do
    (initial * :math.pow(2, attempt))
    |> round()
    |> min(cap)
  end

  ## Tolerant parsing of the human format

  # Before this, `Regex.run` dropped the trailing unmatched zone group, so a time WITHOUT
  # "(Zone)" ("resets 5:30pm") never parsed. Named captures keep every group ("" if absent).
  defp human_time(text) do
    names = Regex.names(@human_time_regex)

    # Everything in the pattern is optional, so it also matches the empty string at index 0
    # (before "resets"): scan, and take the first match that has a time or a date.
    caps =
      @human_time_regex
      |> Regex.scan(text, capture: :all_names)
      |> Enum.map(&Map.new(Enum.zip(names, &1)))
      |> Enum.find(%{"ap_hour" => "", "h24" => "", "month" => ""}, fn caps ->
        caps["ap_hour"] != "" or caps["h24"] != "" or caps["month"] != ""
      end)

    cond do
      caps["ap_hour"] != "" -> build_human_time(caps, caps["ap_hour"], caps["ap_min"], caps["ap"])
      caps["h24"] != "" -> build_human_time(caps, caps["h24"], caps["m24"], nil)
      caps["month"] != "" -> build_human_time(caps, "0", "0", nil)
      true -> nil
    end
  end

  defp empty_to_nil(""), do: nil
  defp empty_to_nil(value), do: value

  defp build_human_time(caps, hour_text, minute_text, meridiem) do
    zone = empty_to_nil(caps["zone"])
    minute_text = if minute_text == "", do: "0", else: minute_text

    with {hour, ""} <- Integer.parse(hour_text),
         {minute, ""} <- Integer.parse(minute_text),
         hour24 when not is_nil(hour24) <- hour_24(hour, meridiem),
         {:ok, time_of_day} <- Time.new(hour24, minute, 0) do
      offset = Map.get(@known_time_zones, zone && String.trim(zone), 0)
      at(time_of_day, offset, date_of(caps))
    else
      _ -> nil
    end
  end

  # `{month, day}` of "Oct 2, 3am (UTC)" / "resets Nov 1", or nil when the text names no date.
  defp date_of(%{"month" => ""}), do: nil

  defp date_of(%{"month" => month, "day" => day}) do
    index = Enum.find_index(@months, &(&1 == String.downcase(month)))
    {day, ""} = Integer.parse(day)
    {index + 1, day}
  end

  defp hour_24(12, meridiem) when is_binary(meridiem) do
    case String.downcase(meridiem) do
      "am" -> 0
      "pm" -> 12
      _ -> nil
    end
  end

  defp hour_24(hour, meridiem) when is_binary(meridiem) and hour in 1..11 do
    case String.downcase(meridiem) do
      "am" -> hour
      "pm" -> hour + 12
      _ -> nil
    end
  end

  defp hour_24(hour, nil) when hour in 0..23, do: hour
  defp hour_24(_hour, _meridiem), do: nil

  # Without a date: the next occurrence of the time in the zone (a reset is always ahead).
  # With one: that day in the zone, next year when it already passed.
  defp at(time_of_day, offset_seconds, date) do
    now = DateTime.utc_now()
    local_today = now |> DateTime.add(offset_seconds, :second) |> DateTime.to_date()

    {local_date, step} =
      case date do
        nil -> {local_today, :day}
        {month, day} -> {dated(local_today.year, month, day), :year}
      end

    target = to_utc(local_date, time_of_day, offset_seconds)

    cond do
      DateTime.compare(target, now) != :lt -> target
      step == :day -> DateTime.add(target, 86_400, :second)
      true -> to_utc(%{local_date | year: local_date.year + 1}, time_of_day, offset_seconds)
    end
  end

  defp dated(year, month, day) do
    case Date.new(year, month, day) do
      {:ok, date} -> date
      {:error, _} -> Date.new!(year, month, 1)
    end
  end

  defp to_utc(date, time_of_day, offset_seconds) do
    {:ok, naive} = NaiveDateTime.new(date, time_of_day)
    naive |> DateTime.from_naive!("Etc/UTC") |> DateTime.add(-offset_seconds, :second)
  end

  ## GenServer

  @impl GenServer
  def init(opts), do: {:ok, struct!(__MODULE__, opts)}

  # One wall, one step of backoff: sessions that hit the same wall together (N in flight) must
  # not walk the delay up to its cap. With the queues already paused and a retry timer armed, a
  # hit without a readable time changes nothing.
  @impl GenServer
  def handle_call({:wall, signal}, _from, state) do
    case {reopen_time(signal), state} do
      {nil, %{hit?: true, timer: timer}} when not is_nil(timer) ->
        {:reply, :ok, state}

      {at, _state} ->
        {:reply, :ok, register_wall(state, at)}
    end
  end

  @impl GenServer
  def handle_call(:state, _from, state) do
    reply = %{
      hit?: state.hit?,
      reopens_at: state.reopens_at,
      next_attempt_at: state.next_attempt_at,
      utilization: state.utilization
    }

    {:reply, reply, state}
  end

  @impl GenServer
  def handle_call(:rearm, _from, state), do: {:reply, :ok, rearm_state(state)}

  @impl GenServer
  def handle_cast({:windows, windows, at}, state),
    do: {:noreply, %{state | utilization: %{windows: windows, at: at}}}

  @impl GenServer
  def handle_info(:rearm, state), do: {:noreply, rearm_state(state)}

  @impl GenServer
  def terminate(_reason, state) do
    cancel_timer(state.timer)
    :ok
  end

  defp register_wall(state, at) do
    cancel_timer(state.timer)

    if not state.hit? do
      state.pause.()
      Events.quota_hit(%{reopens_at: at})
    end

    new_state =
      case at do
        nil -> schedule_backoff(state)
        date -> schedule_at(state, date)
      end

    %{new_state | hit?: true, reopens_at: at}
  end

  defp rearm_state(%__MODULE__{hit?: false} = state), do: state

  defp rearm_state(state) do
    cancel_timer(state.timer)
    state.resume.()
    Events.quota_rearm()

    %{
      state
      | hit?: false,
        reopens_at: nil,
        attempt: 0,
        timer: nil,
        next_attempt_at: nil
    }
  end

  defp schedule_backoff(state) do
    delay = exponential_backoff(state.attempt, state.initial_backoff, state.max_backoff)
    ref = Process.send_after(self(), :rearm, delay)
    %{state | timer: ref, attempt: state.attempt + 1, next_attempt_at: delay}
  end

  defp schedule_at(state, at) do
    delay =
      at
      |> DateTime.diff(DateTime.utc_now(), :millisecond)
      |> Kernel.+(state.margin)
      |> max(0)

    ref = Process.send_after(self(), :rearm, delay)
    %{state | timer: ref, attempt: 0, next_attempt_at: delay}
  end

  defp cancel_timer(nil), do: :ok

  # Always :ok so callers need no `_ =` (avoids Dialyzer unmatched_return).
  defp cancel_timer(ref) do
    _ = Process.cancel_timer(ref)
    :ok
  end
end
