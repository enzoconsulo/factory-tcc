defmodule Factory.Design.ReferencesTest do
  use ExUnit.Case, async: false

  alias Factory.Design.References

  setup do
    previous = Application.get_env(:factory, :design_references)
    on_exit(fn -> Application.put_env(:factory, :design_references, previous) end)
  end

  test "the same request always gives the same references, one per company, on the surface" do
    picked = References.pick(:mobile, "a personal finance app to track spending")
    assert picked == References.pick(:mobile, "a personal finance app to track spending")
    assert length(picked) == 3
    assert picked |> Enum.map(& &1.company) |> Enum.uniq() |> length() == 3
    assert Enum.all?(picked, &String.starts_with?(&1.id, "m-"))
    assert Enum.any?(picked, &(&1.id =~ ~r/wise|revolut|monzo|commbank|bbva/))
  end

  test "on the web a product and a site are not mixed" do
    kinds = fn text -> :web |> References.pick(text) |> Enum.map(& &1.kind) |> Enum.uniq() end
    assert kinds.("web analytics dashboard with metrics") == ["product"]
    assert kinds.("online shop for shoes and fashion") == ["site"]
  end

  test "every surface has references and the images are optional" do
    for surface <- ~w(web mobile desktop terminal)a do
      assert [%{path: nil, why: why} | _] = References.pick(surface, "anything")
      assert why != ""
    end
  end

  test "the image is found in the configured folder by id" do
    dir = Path.join(System.tmp_dir!(), "refs-#{System.unique_integer([:positive])}")
    File.mkdir_p!(dir)
    on_exit(fn -> File.rm_rf(dir) end)
    [%{id: id}] = References.pick(:terminal, "system monitor", 1)
    File.write!(Path.join(dir, id <> ".png"), "x")
    Application.put_env(:factory, :design_references, dir: dir)
    assert [%{path: path}] = References.pick(:terminal, "system monitor", 1)
    assert Path.basename(path) == id <> ".png"
  end

  test "the manifest has 53 rows, each with three reasons and a known surface" do
    manifest = File.read!(Application.app_dir(:factory, "priv/design-references/manifest.json"))
    rows = Jason.decode!(manifest)
    assert length(rows) == 53

    assert Enum.all?(
             rows,
             &(length(&1["why"]) == 3 and &1["surface"] in ~w(web mobile desktop terminal))
           )
  end
end
