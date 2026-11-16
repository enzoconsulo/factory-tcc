defmodule FactoryWeb.CodeReloaderSwitch do
  @moduledoc """
  `Phoenix.CodeReloader` behind a switch read on every request (R-F8b / FAB-704.7).

  The endpoint mounts this plug in the place of `Phoenix.CodeReloader`. `code_reloader` is
  compile env of the endpoint, so it stays `true` in dev: flipping it between the compile and
  the boot stops the boot. What `FACTORY_NO_RELOAD=1` turns off is read at runtime instead:
  `config/runtime.exs` sets `config :factory, :reload_requests, false`, and then no request
  reaches `Phoenix.CodeReloader.call/2` (with it on, a real run took 30-55 s per request once a
  `mix run` shared the `_build`). Without the key the request goes through the reloader, as in
  a plain Phoenix dev endpoint.
  """

  @behaviour Plug

  @impl Plug
  def init(opts), do: Phoenix.CodeReloader.init(opts)

  @impl Plug
  def call(conn, opts) do
    if Application.get_env(:factory, :reload_requests, true),
      do: Phoenix.CodeReloader.call(conn, opts),
      else: conn
  end
end
