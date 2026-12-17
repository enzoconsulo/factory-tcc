defmodule PantryWeb.Endpoint do
  use Phoenix.Endpoint, otp_app: :pantry

  @session_options [store: :cookie, key: "_pantry_key", signing_salt: "pantry-session", same_site: "Lax"]

  socket "/live", Phoenix.LiveView.Socket, websocket: [connect_info: [session: @session_options]]

  plug Plug.Session, @session_options
  plug PantryWeb.Router
end
