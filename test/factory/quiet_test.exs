defmodule Factory.QuietTest do
  @moduledoc """
  `Factory.Quiet` (FAB-505.2): a command-line task brings the application up with no boot
  recovery and no queue. Jobs inserted in that process stay `available` in the database for a
  running factory; nobody executes them here, and the command says how many it left.
  """

  use Factory.DataCase, async: false

  alias Factory.Quiet

  @config Path.expand("../../config/config.exs", __DIR__)

  # The `:factory` env of development as `config/config.exs` (with `dev.exs`) builds it.
  defp dev_env,
    do: @config |> Config.Reader.read!(env: :dev, target: :host) |> Keyword.fetch!(:factory)

  defp restore_env(keys) do
    previous = Map.new(keys, &{&1, Application.fetch_env(:factory, &1)})

    on_exit(fn ->
      Enum.each(previous, fn
        {key, {:ok, value}} -> Application.put_env(:factory, key, value)
        {key, :error} -> Application.delete_env(:factory, key)
      end)
    end)
  end

  describe "config/2 — what the quiet mode changes in the :factory env" do
    test "quiet: no boot recovery, and Oban with no queue and no plugin; the rest of Oban stays" do
      env = dev_env()
      quiet = Quiet.config(env, true)

      assert quiet[:quiet] == true
      assert quiet[:boot_recovery] == false
      assert quiet[Oban][:queues] == false
      assert quiet[Oban][:plugins] == false

      assert Keyword.drop(quiet[Oban], [:queues, :plugins]) ==
               Keyword.drop(env[Oban], [:queues, :plugins])
    end

    test "not quiet: today's configuration, byte for byte" do
      env = dev_env()
      assert Quiet.config(env, false) == env
      assert env[:boot_recovery] == true
      assert [_ | _] = env[Oban][:queues]
    end
  end

  describe "enter/0 — the mode in the application env" do
    test "turns off the boot recovery and empties Oban's queues and plugins" do
      restore_env([:quiet, :boot_recovery, Oban])
      Application.put_env(:factory, :boot_recovery, true)
      refute Quiet.enabled?()

      Quiet.enter()

      assert Quiet.enabled?()
      assert Application.get_env(:factory, :boot_recovery) == false
      oban = Application.get_env(:factory, Oban)
      assert oban[:queues] == false
      assert oban[:plugins] == false
      assert oban[:repo] == Factory.Repo
      assert Factory.Boot.run() == :disabled
    end
  end

  describe "an Oban with the quiet configuration" do
    test "inserts jobs that stay available, runs no queue, and pauses and resumes without failing" do
      name = :"quiet_oban_#{System.unique_integer([:positive])}"

      # Peer and stager off only here: they would query the database from processes outside the
      # test's sandbox. The queues and plugins are the quiet ones.
      opts =
        dev_env()
        |> Quiet.config(true)
        |> Keyword.fetch!(Oban)
        |> Keyword.merge(name: name, peer: false, stager: false)

      start_supervised!({Oban, opts})

      assert {:ok, job} =
               Oban.insert(name, Oban.Job.new(%{}, worker: "Factory.Nobody", queue: :builder))

      assert job.state == "available"
      assert Oban.check_all_queues(name) == []
      assert :ok = Oban.pause_all_queues(name)
      assert :ok = Oban.resume_all_queues(name)
      assert Repo.get!(Oban.Job, job.id).state == "available"
    end
  end

  describe "the notice of jobs left in the database" do
    test "nothing is printed without a new job; one line with the count otherwise" do
      assert Quiet.notice(0) == nil
      assert Quiet.notice(1) == "1 job(s) enqueued; a running factory picks them up"
      assert Quiet.notice(3) == "3 job(s) enqueued; a running factory picks them up"
    end

    test "new_jobs/1 counts the jobs inserted after the baseline" do
      baseline = Quiet.baseline()
      assert Quiet.new_jobs(baseline) == 0

      {:ok, _} = Oban.insert(Oban.Job.new(%{}, worker: "Factory.Nobody", queue: :builder))
      {:ok, _} = Oban.insert(Oban.Job.new(%{}, worker: "Factory.Nobody", queue: :reviewer))

      assert Quiet.new_jobs(baseline) == 2
    end
  end
end
