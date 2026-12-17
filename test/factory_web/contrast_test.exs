defmodule FactoryWeb.ContrastTest do
  @moduledoc """
  AA proof (WCAG 2.1, 1.4.3/1.4.11) over the colour TOKENS of the daisyUI theme declared in
  `assets/css/app.css` (the single dark theme of the panel DESIGN.md) - not over rendered pixels, which
  would fail on every visual tweak unrelated to colour. Rule from
  `priv/specialists/interface.md`: "AA contrast: 4.5:1 for normal text, 3:1 for large text
  and control outlines."

  The pairs below are the ones the board actually uses, read from the CSS itself so they
  never drift from it:

    * normal text (>= 4.5:1) - content on the base (body text, three card depths) and each
      `<role>-content` pair on `<role>` (button/badge/alert text, see `core_components.ex`);
    * control outline (>= 3:1) - the button colour (`--btn-color`) on `base-100`, for the
      three only roles used as a button variant in this board (`btn-primary`, `btn-error`,
      `btn-warning`, see `grep -rohE "btn-[a-z]+" lib/factory_web`): that colour, not
      `<role>-content`, is what daisyUI uses as the `outline-color` of the focus ring
      (`deps/daisyui/packages/bundle/daisyui.js`, `.btn` rule).

    * the tokens of `:root` (>= 4.5:1), which the panel's own CSS uses: every text colour on the
      page and on both ends of a panel's gradient, and the dark text on every coloured surface.

  The maths (hex -> relative luminance) lives in the private functions below; it only
  needs luminance, because the WCAG contrast formula works on relative luminance.
  """

  use ExUnit.Case, async: true

  @css_path Path.expand("../../assets/css/app.css", __DIR__)

  @normal_text_pairs [
    {"base-content", "base-100"},
    {"base-content", "base-200"},
    {"base-content", "base-300"},
    {"primary-content", "primary"},
    {"secondary-content", "secondary"},
    {"accent-content", "accent"},
    {"neutral-content", "neutral"},
    {"info-content", "info"},
    {"success-content", "success"},
    {"warning-content", "warning"},
    {"error-content", "error"}
  ]

  @outline_pairs [
    {"primary", "base-100"},
    {"error", "base-100"},
    {"warning", "base-100"}
  ]

  # The text colours of the panel's own CSS on its surfaces, and the dark text on the coloured ones.
  @token_pairs for(
                 text <- ~w(ink soft dim build test review bad),
                 surface <- ~w(ground raise deep),
                 do: {text, surface}
               ) ++ for(surface <- ~w(build test review bad done ink), do: {"night", surface})

  setup_all do
    {:ok, themes: read_themes!()}
  end

  test "every text token meets AA 4.5:1 on every surface it is written on" do
    [[_whole, block]] = Regex.scan(~r/^:root \{([^}]*)\}/m, File.read!(@css_path))
    tokens = block_tokens(block, ~r/--([\w-]+):\s*#([0-9a-fA-F]{6})/)

    for {text, surface} <- @token_pairs do
      ratio = contrast_ratio(fetch!(tokens, text), fetch!(tokens, surface))
      assert ratio >= 4.5, "#{text} on #{surface} gave #{Float.round(ratio, 2)}:1, below 4.5:1"
    end
  end

  test "app.css declara exatamente um theme, o escuro do DESIGN.md" do
    themes = read_themes!()

    assert Map.keys(themes) == ["dark"]
  end

  test "normal-text pairs meet AA 4.5:1 in the theme", %{themes: themes} do
    for {theme_name, tokens} <- themes, {text, background} <- @normal_text_pairs do
      ratio = contrast_ratio(fetch!(tokens, text), fetch!(tokens, background))

      assert ratio >= 4.5,
             "theme #{theme_name}: #{text} on #{background} gave #{Float.round(ratio, 2)}:1, below 4.5:1"
    end
  end

  test "the focus ring (outline: 2px solid <button colour>) meets AA 3:1 in the theme",
       %{themes: themes} do
    for {theme_name, tokens} <- themes, {color, background} <- @outline_pairs do
      ratio = contrast_ratio(fetch!(tokens, color), fetch!(tokens, background))

      assert ratio >= 3.0,
             "theme #{theme_name}: outline of #{color} on #{background} gave #{Float.round(ratio, 2)}:1, below 3:1"
    end
  end

  defp fetch!(tokens, token) do
    Map.fetch!(tokens, token)
  end

  # ----- reading the CSS -----

  defp read_themes! do
    content = File.read!(@css_path)

    ~r/@plugin "daisyui\/packages\/bundle\/daisyui-theme" \{([^}]*)\}/
    |> Regex.scan(content)
    |> Map.new(fn [_whole, block] -> {block_name(block), block_tokens(block)} end)
  end

  defp block_name(block) do
    [[_whole, name]] = Regex.scan(~r/name:\s*"(\w+)"/, block)
    name
  end

  # Map token => RELATIVE LUMINANCE (not the full colour): it is all the WCAG contrast
  # ratio uses, and it avoids carrying whole RGB values through the module.
  defp block_tokens(block, token \\ ~r/--color-([\w-]+):\s*#([0-9a-fA-F]{6})/) do
    token
    |> Regex.scan(block)
    |> Map.new(fn [_whole, token, hex] -> {token, relative_luminance(hex)} end)
  end

  # WCAG 2.1 relative luminance of an sRGB hex colour.
  defp relative_luminance(hex) do
    [r, g, b] =
      for <<channel::binary-size(2) <- hex>> do
        c = String.to_integer(channel, 16) / 255
        if c <= 0.03928, do: c / 12.92, else: :math.pow((c + 0.055) / 1.055, 2.4)
      end

    0.2126 * r + 0.7152 * g + 0.0722 * b
  end

  defp contrast_ratio(luminance_a, luminance_b) do
    {light, dark} =
      if luminance_a >= luminance_b,
        do: {luminance_a, luminance_b},
        else: {luminance_b, luminance_a}

    (light + 0.05) / (dark + 0.05)
  end
end
