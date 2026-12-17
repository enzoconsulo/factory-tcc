defmodule RosterWeb.Router do
  use Phoenix.Router

  import Phoenix.LiveView.Router

  pipeline :browser do
    plug :fetch_session
    plug :put_root_layout, html: {RosterWeb.Layouts, :root}
  end

  scope "/", RosterWeb do
    pipe_through :browser

    live "/board", BoardLive
  end
end
