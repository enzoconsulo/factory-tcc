defmodule Factory.SimulatedUsers.Browser do
  @moduledoc """
  The browser a simulated user drives (FAB-705.4, layer a). The persona sees the screen as
  the TEXT of the accessibility tree, never as an image, and acts on elements by role and
  accessible name.

  Adapters: `Factory.SimulatedUsers.Browser.Fake` (scripted screens, for the tests); the
  real one (Playwright) comes with R-E4b.

  `success` is whatever the adapter can MEASURE (the fake: a screen name): the session asks
  the browser, never takes the persona's word.
  """

  @type handle :: term()

  @typedoc ~s(`%{"kind" => "click" | "fill" | "press" | "type", "role" => _, "name" => _, "value" => _}`)
  @type action :: %{optional(String.t()) => String.t() | nil}

  @callback open(opts :: keyword()) :: {:ok, handle()} | {:error, term()}
  @callback goto(handle(), path :: String.t()) :: :ok | {:error, term()}
  @callback snapshot(handle()) :: {:ok, String.t()} | {:error, term()}
  @callback act(handle(), action()) :: :ok | {:error, term()}
  @callback satisfied?(handle(), success :: term()) :: boolean()
  @callback close(handle()) :: :ok
end
