defmodule RosterWeb.Endpoint do
  use Phoenix.Endpoint, otp_app: :roster

  @session_options [store: :cookie, key: "_roster_key", signing_salt: "roster-session", same_site: "Lax"]

  socket "/live", Phoenix.LiveView.Socket, websocket: [connect_info: [session: @session_options]]

  plug Plug.Session, @session_options
  plug RosterWeb.Router
end
