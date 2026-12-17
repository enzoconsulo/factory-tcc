defmodule Factory.Application do
  # See https://elixir.hexdocs.pm/Application.html
  # for more information on OTP Applications
  @moduledoc false

  use Application

  @impl true
  def start(_type, _args) do
    # Attach telemetry handlers before any child starts, so no boot-time event is lost.
    :ok = Factory.Telemetry.attach()

    boot_time = DateTime.utc_now()

    children = [
      FactoryWeb.Telemetry,
      Factory.Repo,
      # PubSub, the Registry and the agents come BEFORE the queue: the moment Oban starts it
      # fetches jobs left `available`, and a job that emits an event needs the PubSub already up
      # (an event that finds it missing makes :telemetry detach the handler for good).
      {DNSCluster, query: Application.get_env(:factory, :dns_cluster_query) || :ignore},
      {Phoenix.PubSub, name: Factory.PubSub},
      # The Registry must start before the Supervisor: agents register during `init/1`.
      {Registry, keys: :unique, name: Factory.Agents.Supervisor.registry()},
      Factory.Agents.Supervisor,
      # In-memory readers-writer lock per project: the verifier only runs on a quiet project.
      Factory.Queue.ProjectGate,
      # Long jobs started from the panel (the conception) and background deletions of worktrees:
      # they outlive the page or the job that asked for them.
      {Task.Supervisor, name: Factory.TaskSupervisor},
      # Each project's autopilot lives under this supervisor, so closing the page that started it
      # does not take it down. Callers find it through `Factory.Autopilot.Server.name/1`.
      {DynamicSupervisor, strategy: :one_for_one, name: Factory.Autopilot.Supervisor},
      # Same Postgres as the tasks, so enqueuing and changing status share one transaction.
      {Oban, Application.fetch_env!(:factory, Oban)},
      # Once, right after Oban and before anything enqueues: derives builders and reviewers from
      # the machine (or from `FACTORY_MAX_BUILDERS`) and scales those two queues. No process stays.
      Factory.Capacity,
      # Quota wall as system state. Starts after Oban because hitting the wall pauses its
      # queues and rearming resumes them.
      Factory.Quota,
      # Once, with everything above up: orphaned jobs return to the queue, tasks without a job get
      # one, enabled autopilots restart (see `Factory.Boot`).
      {Factory.Boot, before: boot_time},
      # Start to serve requests, typically the last entry
      FactoryWeb.Endpoint
    ]

    # FAB-505.2: a quiet process (a command line, `Factory.Quiet`) counts, right after the Repo,
    # the jobs it will leave in the database, and says so when it exits. A server has no such child.
    children =
      if Factory.Quiet.enabled?(), do: List.insert_at(children, 2, Factory.Quiet), else: children

    # See https://elixir.hexdocs.pm/Supervisor.html
    # for other strategies and supported options
    opts = [strategy: :one_for_one, name: Factory.Supervisor]
    Supervisor.start_link(children, opts)
  end

  # Tell Phoenix to update the endpoint configuration
  # whenever the application is updated.
  @impl true
  def config_change(changed, _new, removed) do
    FactoryWeb.Endpoint.config_change(changed, removed)
    :ok
  end
end
