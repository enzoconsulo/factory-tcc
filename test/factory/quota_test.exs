defmodule Factory.QuotaTest do
  @moduledoc """
  A quota hit pauses the queues without cancelling queued work, reopening times are parsed in
  several formats, an unreadable time falls back to a capped backoff, and `state/1` reports
  whether the quota is hit and until when.
  """

  # async: false: the first describe pauses/resumes the real Oban.
  use Factory.DataCase, async: false

  alias Factory.Events
  alias Factory.Projects.Project
  alias Factory.Queue.Worker
  alias Factory.Quota
  alias Factory.Tasks.Task
  alias Factory.Tasks.Transition

  defp project! do
    %Project{}
    |> Project.changeset(%{
      name: "project-#{System.unique_integer([:positive])}",
      path: "C:/tmp/p"
    })
    |> Repo.insert!()
  end

  defp ready_task!(project) do
    task =
      %Task{}
      |> Task.changeset(%{
        project_id: project.id,
        code: "T-#{100 + System.unique_integer([:positive])}",
        title: "a task"
      })
      |> Repo.insert!()

    {:ok, task} = Transition.apply(task, :ready)
    task
  end

  defp unique_name, do: :"quota_test_#{System.unique_integer([:positive])}"

  describe "hit/2 pauses the queues without cancelling queued work" do
    test "an already queued job stays available after the hit" do
      project = project!()
      task = ready_task!(project)
      {:ok, job} = Oban.insert(Worker.new_job(task.id, :builder))

      name = unique_name()
      start_supervised!({Quota, name: name})

      :ok = Quota.hit(name, {:error, {:quota, DateTime.add(DateTime.utc_now(), 3600, :second)}})

      assert Quota.hit?(name)
      assert Repo.get!(Oban.Job, job.id).state == "available"
    end

    test "emits [:factory, :quota, :hit] only on the transition to hit" do
      :ok = Events.subscribe()
      name = unique_name()
      start_supervised!({Quota, name: name})

      reopens_at = DateTime.add(DateTime.utc_now(), 3600, :second)
      :ok = Quota.hit(name, {:quota, reopens_at})
      :ok = Quota.hit(name, {:quota, reopens_at})

      assert_received {:factory, [:factory, :quota, :hit], %{}, %{reopens_at: ^reopens_at}}
      refute_received {:factory, [:factory, :quota, :hit], _, _}
    end

    test "pause is called once; resume on rearm" do
      test_pid = self()
      name = unique_name()

      start_supervised!(
        {Quota,
         name: name,
         pause: fn -> send(test_pid, :paused) end,
         resume: fn -> send(test_pid, :resumed) end}
      )

      :ok = Quota.hit(name, {:quota, DateTime.add(DateTime.utc_now(), 3600, :second)})
      :ok = Quota.hit(name, {:quota, DateTime.add(DateTime.utc_now(), 3600, :second)})
      assert_received :paused
      refute_received :paused

      :ok = Quota.rearm(name)
      assert_received :resumed
      refute Quota.hit?(name)
    end
  end

  describe "reopen_time/1 parses several formats" do
    test "a DateTime passes through" do
      at = DateTime.utc_now()
      assert Quota.reopen_time(at) == at
    end

    test "nil stays nil" do
      assert Quota.reopen_time(nil) == nil
    end

    test "Unix epoch (integer)" do
      assert Quota.reopen_time(1_788_236_400) == DateTime.from_unix!(1_788_236_400)
    end

    test "ISO 8601" do
      assert Quota.reopen_time("2026-09-08T17:30:00Z") == ~U[2026-09-08 17:30:00Z]
    end

    test "human format with meridiem and zone: 5:30pm (America/Sao_Paulo) is 20:30 UTC" do
      at = Quota.reopen_time("5:30pm (America/Sao_Paulo)")

      assert %DateTime{} = at
      assert at.hour == 20
      assert at.minute == 30
    end

    test "human format with a space before the meridiem: 5:30 PM (UTC)" do
      at = Quota.reopen_time("5:30 PM (UTC)")

      assert %DateTime{} = at
      assert at.hour == 17
      assert at.minute == 30
    end

    test "human format without meridiem: 17:30 (UTC)" do
      at = Quota.reopen_time("17:30 (UTC)")

      assert %DateTime{} = at
      assert at.hour == 17
      assert at.minute == 30
    end

    test "an unknown zone falls back to UTC" do
      at = Quota.reopen_time("10:00 (Mars/Base_One)")

      assert %DateTime{} = at
      assert at.hour == 10
    end

    test "returns nil when the text has no readable time" do
      assert Quota.reopen_time("quota exhausted, try again later") == nil
    end
  end

  describe "reopen_time/1 with a whole hour" do
    test "resets 9am (America/Sao_Paulo)" do
      at = Quota.reopen_time("resets 9am (America/Sao_Paulo)")

      assert %DateTime{} = at
      assert at.hour == 12
      assert at.minute == 0
    end

    test "resets 12pm (America/Sao_Paulo) is noon" do
      at = Quota.reopen_time("resets 12pm (America/Sao_Paulo)")

      assert %DateTime{} = at
      assert at.hour == 15
      assert at.minute == 0
    end

    test "resets 2:20am (America/Sao_Paulo) still parses with minutes" do
      at = Quota.reopen_time("resets 2:20am (America/Sao_Paulo)")

      assert %DateTime{} = at
      assert at.hour == 5
      assert at.minute == 20
    end

    test "resets 9:00am (America/Sao_Paulo) still parses with minutes" do
      at = Quota.reopen_time("resets 9:00am (America/Sao_Paulo)")

      assert %DateTime{} = at
      assert at.hour == 12
      assert at.minute == 0
    end

    test "a time WITHOUT a zone parses (the old regex dropped the trailing group)" do
      at = Quota.reopen_time("resets 5:30pm")

      assert %DateTime{hour: 17, minute: 30} = at
      assert DateTime.compare(at, DateTime.utc_now()) == :gt
    end

    test "a dated reset (\"Oct 2, 3am (UTC)\") is that day, never 02:00 of today" do
      at = Quota.reopen_time("resets Oct 2, 3am (UTC)")

      assert %DateTime{month: 10, day: 2, hour: 3, minute: 0} = at
      assert DateTime.compare(at, DateTime.utc_now()) == :gt
    end

    test "a date alone (\"resets Nov 1\") is midnight of that day" do
      assert %DateTime{month: 11, day: 1, hour: 0} = Quota.reopen_time("resets Nov 1")
    end

    test "a bare number is not a time" do
      assert Quota.reopen_time("try again in 2 tries") == nil
    end

    test "3:30am America/Sao_Paulo is 06:30 UTC" do
      assert %DateTime{hour: 6, minute: 30} =
               Quota.reopen_time("resets 3:30am (America/Sao_Paulo)")
    end
  end

  describe "exponential backoff" do
    test "exponential_backoff/3 doubles per attempt up to the cap" do
      assert Quota.exponential_backoff(0, 1_000, 60_000) == 1_000
      assert Quota.exponential_backoff(1, 1_000, 60_000) == 2_000
      assert Quota.exponential_backoff(2, 1_000, 60_000) == 4_000
      assert Quota.exponential_backoff(10, 1_000, 60_000) == 60_000
    end

    test "an unreadable time schedules a backoff; the same wall hit again does not double it" do
      name = unique_name()

      start_supervised!(
        {Quota, name: name, pause: fn -> :ok end, initial_backoff: 1_000, max_backoff: 60_000}
      )

      :ok = Quota.hit(name, {:quota, "this is not a time"})
      assert %{next_attempt_at: 1_000} = Quota.state(name)

      :ok = Quota.hit(name, {:quota, "still not a time"})
      assert %{next_attempt_at: 1_000} = Quota.state(name)
    end

    test "three simultaneous hits without a time are one wall: one step of backoff, not three" do
      name = unique_name()

      start_supervised!(
        {Quota, name: name, pause: fn -> :ok end, initial_backoff: 1_000, max_backoff: 60_000}
      )

      for _ <- 1..3, do: :ok = Quota.hit(name, {:quota, nil})

      assert %{hit?: true, next_attempt_at: 1_000} = Quota.state(name)
      assert :sys.get_state(Process.whereis(name)).attempt == 1
    end
  end

  describe "state/1" do
    test "without a hit, hit? is false and reopens_at is nil" do
      name = unique_name()
      start_supervised!({Quota, name: name})

      assert Quota.state(name) == %{
               hit?: false,
               reopens_at: nil,
               next_attempt_at: nil,
               utilization: nil
             }
    end

    test "with a hit, reports until when" do
      name = unique_name()
      start_supervised!({Quota, name: name, pause: fn -> :ok end})

      reopens_at = DateTime.add(DateTime.utc_now(), 3600, :second)
      :ok = Quota.hit(name, {:quota, reopens_at})

      assert %{hit?: true, reopens_at: ^reopens_at} = Quota.state(name)
    end

    test "rearms on its own when the timer fires" do
      test_pid = self()
      name = unique_name()

      start_supervised!(
        {Quota,
         name: name,
         pause: fn -> :ok end,
         resume: fn -> send(test_pid, :rearmed_on_its_own) end,
         margin: 0}
      )

      :ok = Quota.hit(name, {:quota, DateTime.add(DateTime.utc_now(), 0, :millisecond)})

      assert_receive :rearmed_on_its_own, 500
      refute Quota.hit?(name)
    end
  end

  describe "the window utilisation reaches the Quota (FAB-503.4)" do
    defp quiet_quota! do
      name = unique_name()
      start_supervised!({Quota, name: name, pause: fn -> :ok end, resume: fn -> :ok end})
      name
    end

    defp future(seconds), do: DateTime.utc_now() |> DateTime.add(seconds) |> DateTime.to_unix()

    test "state/1 starts without utilisation, then returns the last windows with their time" do
      name = quiet_quota!()
      assert Quota.state(name).utilization == nil

      windows = %{"five_hour" => %{"utilization" => 0.5, "resetsAt" => future(3600)}}
      :ok = Quota.record_windows(name, windows)

      assert %{windows: ^windows, at: %DateTime{}} = Quota.state(name).utilization
    end

    test "a session without windows (nil) keeps the last known reading" do
      name = quiet_quota!()
      windows = %{"seven_day" => %{"utilization" => 0.8, "resetsAt" => future(3600)}}
      :ok = Quota.record_windows(name, windows)
      :ok = Quota.record_windows(name, nil)

      assert Quota.state(name).utilization.windows == windows
    end

    test "peak_utilization/2: the highest window that has not reset yet" do
      now = DateTime.utc_now()

      utilization = %{
        at: now,
        windows: %{
          "five_hour" => %{"utilization" => 0.4, "resetsAt" => future(3600)},
          "seven_day" => %{"utilization" => 0.95, "resetsAt" => future(7200)},
          "opus" => %{"utilization" => 1, "resetsAt" => future(-60)}
        }
      }

      assert Quota.peak_utilization(utilization, now) == 0.95
    end

    test "peak_utilization/2: nothing known, or every window already reset, is nil" do
      now = DateTime.utc_now()
      assert Quota.peak_utilization(nil, now) == nil

      reset = %{at: now, windows: %{"five_hour" => %{"utilization" => 1, "resetsAt" => 1}}}
      assert Quota.peak_utilization(reset, now) == nil
    end

    test "a window without resetsAt counts only while the reading is fresh" do
      windows = %{"five_hour" => %{"utilization" => 0.97}}
      now = DateTime.utc_now()
      assert Quota.peak_utilization(%{at: now, windows: windows}, now) == 0.97

      old = DateTime.add(now, -6 * 3600)
      assert Quota.peak_utilization(%{at: old, windows: windows}, now) == nil
    end
  end
end
