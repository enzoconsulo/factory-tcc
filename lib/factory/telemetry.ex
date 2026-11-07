defmodule Factory.Telemetry do
  @moduledoc """
  Glue between `:telemetry` and Phoenix.PubSub: attaches ONE handler to every
  `Factory.Events` event and forwards each one, unchanged, to the bus subscribers.

  Emitting and subscribing are side-effect-free calls made anywhere; attaching the handler
  is an initialization step done once at boot (`Factory.Application`).
  """

  alias Factory.Events

  @id "factory-telemetry-pubsub"

  @events [
    [:factory, :dispatch, :start],
    [:factory, :dispatch, :turn],
    [:factory, :dispatch, :stop],
    [:factory, :task, :transition],
    [:factory, :task, :replan],
    [:factory, :quota, :hit],
    [:factory, :quota, :rearm]
  ]

  @doc "The events this module forwards to Phoenix.PubSub."
  @spec events() :: [Events.name()]
  def events, do: @events

  @doc """
  Attaches the handler that forwards every event in `events/0` to the `Factory.Events` topic.
  Idempotent: an already attached handler is not an error.
  """
  @spec attach() :: :ok
  def attach do
    case :telemetry.attach_many(@id, @events, &__MODULE__.forward/4, nil) do
      :ok -> :ok
      {:error, :already_exists} -> :ok
    end
  end

  @doc false
  @spec forward(Events.name(), map(), map(), term()) :: :ok
  def forward(name, measurements, metadata, _config) do
    Phoenix.PubSub.broadcast(
      Factory.PubSub,
      Events.topic(),
      {:factory, name, measurements, metadata}
    )
  end
end
