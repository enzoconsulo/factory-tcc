defmodule Factory.DesignLibraryTest do
  @moduledoc """
  The design library in `priv/design-library/`: the files carry what the module reads, the
  choice of presets is deterministic and varied, unknown ids are an error, the library stays
  light and its third-party origin is written down (FAB-707.27).
  """

  use ExUnit.Case, async: true

  alias Factory.DesignLibrary

  doctest Factory.DesignLibrary

  @dir Application.app_dir(:factory, "priv/design-library")
  @store "A small online store for 3D-printed pieces: a catalog of products, a cart and checkout."

  describe "format" do
    test "each CSV has the columns the module reads" do
      for {file, columns} <- DesignLibrary.csv_columns() do
        path = Path.join(@dir, file)
        assert {:ok, content} = :file.read_file(path, [:raw]), "#{file}: cannot be read"
        assert {:ok, [header | rows]} = DesignLibrary.parse_csv(content), "#{file}: malformed CSV"
        missing = columns -- header
        assert missing == [], "#{file}: missing columns #{inspect(missing)}"
        assert rows != [], "#{file}: no rows"
      end
    end

    test "each DESIGN.md has a YAML header with colors and typography" do
      languages = Path.join(@dir, "languages")
      {:ok, ids} = Factory.RawFile.ls(languages)
      assert ids != []

      for id <- ids do
        file = Path.join(["languages", id, "DESIGN.md"])
        {:ok, content} = :file.read_file(Path.join(@dir, file), [:raw])
        assert {:ok, header} = DesignLibrary.parse_header(content), "#{file}: no YAML header"
        assert Map.has_key?(header, "colors"), "#{file}: header without colors"
        assert Map.has_key?(header, "typography"), "#{file}: header without typography"
      end
    end

    test "the whole library loads, and a broken file is an error that names it" do
      assert {:ok, _library} = DesignLibrary.load(@dir)

      broken =
        Path.join(System.tmp_dir!(), "design-library-#{System.unique_integer([:positive])}")

      File.cp_r!(@dir, broken)
      on_exit(fn -> File.rm_rf!(broken) end)

      [header | rows] = broken |> Path.join("styles.csv") |> File.read!() |> String.split("\n")
      header = header |> String.split(",") |> Enum.reject(&(&1 == "Keywords")) |> Enum.join(",")
      File.write!(Path.join(broken, "styles.csv"), Enum.join([header | rows], "\n"))
      assert {:error, message} = DesignLibrary.load(broken)
      assert message =~ "styles.csv"

      File.write!(Path.join([broken, "languages", "apple", "DESIGN.md"]), "# no header\n")
      File.cp!(Path.join(@dir, "styles.csv"), Path.join(broken, "styles.csv"))
      assert {:error, message} = DesignLibrary.load(broken)
      assert message =~ "apple"
      assert message =~ "DESIGN.md"
    end
  end

  describe "lists" do
    test "styles, pairings, palettes and languages are non-empty and ordered by id" do
      for list <- [
            DesignLibrary.styles(),
            DesignLibrary.pairings(),
            DesignLibrary.palettes(),
            DesignLibrary.languages()
          ] do
        ids = Enum.map(list, & &1.id)
        assert ids != []
        assert ids == Enum.sort(ids)
        assert ids == Enum.uniq(ids)
      end
    end

    test "catalog/0 lists every style and language as {id, name, kind}" do
      catalog = DesignLibrary.catalog()
      kinds = catalog |> Enum.map(&elem(&1, 2)) |> Enum.uniq() |> Enum.sort()
      assert kinds == [:language, :style]
      assert length(catalog) == length(DesignLibrary.styles()) + length(DesignLibrary.languages())
      assert Enum.all?(catalog, fn {id, name, _kind} -> is_binary(id) and name != "" end)
    end
  end

  describe "preset/1" do
    test "a style is its row as a list, without the internal columns" do
      [style | _] = DesignLibrary.styles()

      assert {:ok, %{id: id, kind: :style, name: name, text: text}} =
               DesignLibrary.preset(style.id)

      assert id == style.id
      assert text =~ "- **Style Category:** #{name}"
      assert text =~ "- **Keywords:** "
      refute text =~ "**Style ID:**"
      refute text =~ "**No:**"
      refute text =~ "**Status:**"
    end

    test "a language is its whole DESIGN.md" do
      {:ok, content} =
        :file.read_file(Path.join([@dir, "languages", "apple", "DESIGN.md"]), [:raw])

      assert {:ok, %{id: "apple", kind: :language, text: ^content}} =
               DesignLibrary.preset("apple")
    end

    test "an unknown id is {:error, :unknown_preset}" do
      assert DesignLibrary.preset("no-such-preset") == {:error, :unknown_preset}
    end
  end

  describe "presets_for/2" do
    test "determinism: the same text gives the same list, and ties go by id" do
      assert DesignLibrary.presets_for(@store, 3) == DesignLibrary.presets_for(@store, 3)

      # A text that shares no word with any preset ties them all at zero: the first
      # language and the first style by id, in id order.
      [language | _] = DesignLibrary.languages()

      [style | _] =
        Enum.reject(DesignLibrary.styles(), &(&1.status == "deprecated"))

      expected = Enum.sort([language.id, style.id])
      assert Enum.map(DesignLibrary.presets_for("qqqq zzzz", 2), & &1.id) == expected
    end

    test "variety: for the store, three presets of different categories, a language and a style" do
      presets = DesignLibrary.presets_for(@store, 3)
      assert length(presets) == 3
      categories = Enum.map(presets, & &1.category)
      assert categories == Enum.uniq(categories)
      assert Enum.any?(presets, &(&1.kind == :language))
      assert Enum.any?(presets, &(&1.kind == :style))
    end

    test "the words of the request pull the matching preset" do
      brutalism = Enum.find(DesignLibrary.styles(), &(&1.id == "brutalism"))
      assert [%{id: "brutalism"}] = DesignLibrary.presets_for(brutalism.keywords, 1)

      shopify = Enum.find(DesignLibrary.languages(), &(&1.id == "shopify"))
      assert %{id: "shopify"} = hd(DesignLibrary.presets_for(shopify.description, 1))
    end

    test "n of zero or less is an empty list" do
      assert DesignLibrary.presets_for(@store, 0) == []
    end
  end

  test "weight: priv/design-library/ is below 1.5 MB" do
    bytes =
      @dir
      |> Path.join("**")
      |> Path.wildcard(match_dot: true)
      |> Enum.filter(&File.regular?/1)
      |> Enum.map(&File.stat!(&1).size)
      |> Enum.sum()

    assert bytes < 1_500_000, "priv/design-library/ has #{bytes} bytes"
  end

  test "THIRD_PARTY.md names both repositories, their commits and MIT" do
    {:ok, text} = :file.read_file(Path.join(@dir, "THIRD_PARTY.md"), [:raw])

    for needle <- [
          "nextlevelbuilder/ui-ux-pro-max-skill",
          "e59ff37",
          "VoltAgent/awesome-design-md",
          "fcc7028",
          "MIT"
        ] do
      assert text =~ needle, "THIRD_PARTY.md does not cite #{needle}"
    end
  end
end
