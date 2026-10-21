defmodule FactoryWeb.PageController do
  use FactoryWeb, :controller

  def home(conn, _params) do
    redirect(conn, to: ~p"/board")
  end
end
