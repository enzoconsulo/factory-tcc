defmodule FactoryWeb.PageControllerTest do
  use FactoryWeb.ConnCase

  test "GET / redirects to /board", %{conn: conn} do
    conn = get(conn, ~p"/")
    assert redirected_to(conn) == ~p"/board"
  end
end
