defmodule FactoryWeb.ContrastTest do
  @moduledoc """
  AA proof (WCAG 2.1, 1.4.3/1.4.11) over the colour TOKENS of the daisyUI theme declared in
  `assets/css/app.css`, in both themes (light and dark) - not over rendered pixels, which
  would fail on every visual tweak unrelated to colour. Rule from
  `priv/specialists/interface.md`: "AA contrast: 4.5:1 for normal text, 3:1 for large text
  and control outlines."

  The pairs below are the ones the board actually uses, read from the CSS itself so they
  never drift from it:

    * normal text (>= 4.5:1) - content on the base (body text, three card depths) and each
      `<role>-content` pair on `<role>` (button/badge/alert text, see `core_components.ex`),
      plus `primary-ink` on `base-100` (the active navigation link, see `app.css`);
    * control outline (>= 3:1) - the button colour (`--btn-color`) on `base-100`, for the
      three only roles used as a button variant in this board (`btn-primary`, `btn-error`,
      `btn-warning`, see `grep -rohE "btn-[a-z]+" lib/factory_web`): that colour, not
      `<role>-content`, is what daisyUI uses as the `outline-color` of the focus ring
      (`deps/daisyui/packages/bundle/daisyui.js`, `.btn` rule).

  The maths (OKLCH -> relative luminance) lives in the private functions below; it only
  needs luminance, not the full colour, because the WCAG contrast formula already works on
  relative luminance.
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
    {"error-content", "error"},
    {"primary-ink", "base-100"}
  ]

  @outline_pairs [
    {"primary", "base-100"},
    {"error", "base-100"},
    {"warning", "base-100"}
  ]

  setup_all do
    {:ok, themes: read_themes!()}
  end

  test "app.css declara exatamente os dois themes (claro e escuro)" do
    themes = read_themes!()

    assert Map.keys(themes) |> Enum.sort() == ["dark", "light"]
  end

  test "normal-text pairs meet AA 4.5:1 in both themes", %{themes: themes} do
    for {theme_name, tokens} <- themes, {text, background} <- @normal_text_pairs do
      ratio = contrast_ratio(fetch!(tokens, text), fetch!(tokens, background))

      assert ratio >= 4.5,
             "theme #{theme_name}: #{text} on #{background} gave #{Float.round(ratio, 2)}:1, below 4.5:1"
    end
  end

  test "the focus ring (outline: 2px solid <button colour>) meets AA 3:1 in both themes",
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
  defp block_tokens(block) do
    ~r/--color-([\w-]+):\s*oklch\(([\d.]+)%\s+([\d.]+)\s+([\d.]+)\)/
    |> Regex.scan(block)
    |> Map.new(fn [_whole, token, l, c, h] ->
      {value_l, _} = Float.parse(l)
      {value_c, _} = Float.parse(c)
      {value_h, _} = Float.parse(h)
      {token, relative_luminance(value_l, value_c, value_h)}
    end)
  end

  # ----- OKLCH -> relative luminance (WCAG) -----
  #
  # OKLCH -> OKLab -> RGB linear follows Björn Ottosson's constants
  # (https://bottosson.github.io/posts/oklab/, public domain). WCAG relative luminance is
  # already defined over LINEAR RGB (without the gamma curve back to sRGB), so the `r`/`g`/`b`
  # below do not need the gamma step - only the gamut clamping a browser also applies when
  # rendering a colour outside sRGB.
  defp relative_luminance(l_percent, chroma, hue_degrees) do
    l = l_percent / 100
    rad = hue_degrees * :math.pi() / 180
    a = chroma * :math.cos(rad)
    b = chroma * :math.sin(rad)

    l_ = l + 0.3963377774 * a + 0.2158037573 * b
    m_ = l - 0.1055613458 * a - 0.0638541728 * b
    s_ = l - 0.0894841775 * a - 1.2914855480 * b

    l3 = l_ * l_ * l_
    m3 = m_ * m_ * m_
    s3 = s_ * s_ * s_

    r = 4.0767416621 * l3 - 3.3077115913 * m3 + 0.2309699292 * s3
    g = -1.2684380046 * l3 + 2.6097574011 * m3 - 0.3413193965 * s3
    blue = -0.0041960863 * l3 - 0.7034186147 * m3 + 1.7076147010 * s3

    0.2126 * clamp(r) + 0.7152 * clamp(g) + 0.0722 * clamp(blue)
  end

  defp clamp(value), do: value |> max(0.0) |> min(1.0)

  defp contrast_ratio(luminance_a, luminance_b) do
    {light, dark} =
      if luminance_a >= luminance_b,
        do: {luminance_a, luminance_b},
        else: {luminance_b, luminance_a}

    (light + 0.05) / (dark + 0.05)
  end
end
