defmodule Factory.PhotosTest do
  use ExUnit.Case, async: true

  alias Factory.Photos

  doctest Factory.Photos

  @moduletag :tmp_dir

  defp stub(fun), do: fun

  test "without a key: Openverse, commercial licences, each photo saved with its credit", %{
    tmp_dir: dir
  } do
    plug =
      stub(fn conn ->
        case conn.host do
          "api.openverse.org" ->
            conn = Plug.Conn.fetch_query_params(conn)
            assert conn.query_params["q"] == "sourdough bread"
            assert conn.query_params["license_type"] == "commercial,modification"
            assert conn.query_params["category"] == "photograph"

            Req.Test.json(conn, %{
              "results" => [
                %{
                  "url" => "https://img.example/a/bread.JPG",
                  "width" => 1200,
                  "height" => 800,
                  "title" => "Loaf on a board",
                  "license" => "cc0",
                  "license_version" => "1.0"
                },
                %{
                  "url" => "https://img.example/same.jpg",
                  "width" => 1200,
                  "title" => "Loaf on a board"
                },
                %{"url" => "https://img.example/small.jpg", "width" => 300, "title" => "Tiny"},
                %{
                  "url" => "https://img.example/b.jpg",
                  "width" => 1200,
                  "height" => 800,
                  "title" => "Loaf on a table",
                  "creator" => "Ana",
                  "foreign_landing_url" => "https://example/page",
                  "license" => "by",
                  "license_version" => "2.0",
                  "license_url" => "https://creativecommons.org/licenses/by/2.0/"
                }
              ]
            })

          "img.example" ->
            Plug.Conn.send_resp(conn, 200, "JPEGBYTES")
        end
      end)

    # Narrow shots and a title already taken are left out.
    assert [first, photo] = Photos.fetch(dir, ["sourdough bread"], plug: plug, key: nil)
    assert first["license"] == "CC0 1.0"
    assert photo["file"] == "sourdough-bread-2.jpg"
    assert File.read!(Path.join(dir, "sourdough-bread-2.jpg")) == "JPEGBYTES"
    assert photo["license"] == "CC BY 2.0"
    assert photo["author"] == "Ana"
    assert Photos.list(dir) == [first, photo]

    # A rerun keeps what is on disk and asks nothing.
    asked_again = stub(fn _ -> flunk("asked again") end)
    assert Photos.fetch(dir, ["other"], plug: asked_again) == [first, photo]
  end

  test "a long query that finds nothing is asked again without its first word", %{tmp_dir: dir} do
    test = self()

    plug =
      stub(fn conn ->
        case conn.host do
          "api.openverse.org" ->
            q = Plug.Conn.fetch_query_params(conn).query_params["q"]
            send(test, {:asked, q})

            results =
              if q == "bakery storefront",
                do: [%{"url" => "https://i.x/s.jpg", "width" => 1200, "title" => "Shop"}],
                else: []

            Req.Test.json(conn, %{"results" => results})

          "i.x" ->
            Plug.Conn.send_resp(conn, 200, "JPEG")
        end
      end)

    assert [%{"file" => "small-neighbourhood-bakery-storefront-1.jpg"}] =
             Photos.fetch(dir, ["small neighbourhood bakery storefront", "nothing"], plug: plug)

    assert_received {:asked, "small neighbourhood bakery storefront"}
    assert_received {:asked, "neighbourhood bakery storefront"}
    assert_received {:asked, "bakery storefront"}
    assert_received {:asked, "nothing"}
    refute_received {:asked, "storefront"}
  end

  test "with a key: Pexels, the key in the header", %{tmp_dir: dir} do
    plug =
      stub(fn conn ->
        case conn.host do
          "api.pexels.com" ->
            assert Plug.Conn.get_req_header(conn, "authorization") == ["k123"]

            Req.Test.json(conn, %{
              "photos" => [
                %{
                  "width" => 1880,
                  "height" => 1253,
                  "alt" => "Bread on a table",
                  "photographer" => "Bo",
                  "url" => "https://www.pexels.com/photo/1",
                  "src" => %{"large" => "https://images.pexels.com/photos/1/p.jpeg?h=650"}
                }
              ]
            })

          "images.pexels.com" ->
            Plug.Conn.send_resp(conn, 200, "IMG")
        end
      end)

    assert [photo] = Photos.fetch(dir, ["bread"], plug: plug, key: "k123")
    assert photo["file"] == "bread-1.jpeg"
    assert photo["source"] == "Pexels"
    assert Photos.block([photo], "../photos") =~ "`../photos/bread-1.jpeg` (1880x1253): bread"
  end

  test "a subject that fails is skipped and the others stay", %{tmp_dir: dir} do
    plug =
      stub(fn conn ->
        conn = Plug.Conn.fetch_query_params(conn)

        case {conn.host, conn.query_params["q"]} do
          {"api.openverse.org", "broken"} ->
            Plug.Conn.send_resp(conn, 503, "")

          {"api.openverse.org", _} ->
            Req.Test.json(conn, %{"results" => [%{"url" => "https://i.x/1.png", "width" => 1600}]})

          {"i.x", _} ->
            Plug.Conn.send_resp(conn, 200, "PNG")
        end
      end)

    assert [%{"file" => "fine-1.png"}] =
             Photos.fetch(dir, ["broken", "fine"], plug: plug, key: nil)

    assert Photos.block([], "../photos") == nil
  end
end
