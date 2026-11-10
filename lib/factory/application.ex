defmodule Factory.Application do
  # See https://elixir.hexdocs.pm/Application.html
  # for more information on OTP Applications
  @moduledoc false

  use Application

  @impl true
  def start(_type, _args) do
    # Attach telemetry handlers before any child starts, so no boot-time event is lost.
    :ok = Factory.Telemetry.attach()

    children = [
      FactoryWeb.Telemetry,
      Factory.Repo,
      # Same Postgres as the tasks, so enqueuing and changing status share one transaction.
      {Oban, Application.fetch_env!(:factory, Oban)},
      # Quota wall as system state. Starts after Oban because hitting the wall pauses its
      # queues and rearming resumes them.
      Factory.Quota,
      # In-memory readers-writer lock per project: the verifier only runs on a quiet project.
      Factory.Queue.ProjectGate,
      {DNSCluster, query: Application.get_env(:factory, :dns_cluster_query) || :ignore},
      {Phoenix.PubSub, name: Factory.PubSub},
      # The Registry must start before the Supervisor: agents register during `init/1`.
      {Registry, keys: :unique, name: Factory.Agents.Supervisor.registry()},
      Factory.Agents.Supervisor,
      # Each project's autopilot lives under this supervisor, so closing the page that started it
      # does not take it down. Callers find it through `Factory.Autopilot.Server.name/1`.
      {DynamicSupervisor, strategy: :one_for_one, name: Factory.Autopilot.Supervisor},
      # Long jobs started from the panel (the conception): they outlive the page that asked for them.
      {Task.Supervisor, name: Factory.TaskSupervisor},
      # Start to serve requests, typically the last entry
      FactoryWeb.Endpoint
    ]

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
