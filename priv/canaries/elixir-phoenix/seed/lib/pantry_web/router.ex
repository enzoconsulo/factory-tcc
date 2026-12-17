defmodule PantryWeb.Router do
  use Phoenix.Router

  import Phoenix.LiveView.Router

  pipeline :browser do
    plug :fetch_session
    plug :put_root_layout, html: {PantryWeb.Layouts, :root}
  end

  scope "/", PantryWeb do
    pipe_through :browser

    live "/stock", StockLive
  end
end
