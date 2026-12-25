defmodule Ket.DataRequests.Theme do
  @moduledoc """
  The colors of a data request form's page and widget (14 §16) from three inputs, `accent`, `background` and `contrast`:
  the OKLCH derivation of `@ket/ui` `look.ts` `derive`, so a form looks like Ket's other embedded widgets without a
  script on the page. Text keeps 4.5:1 and controls 3:1 (WCAG 2) whatever the inputs. Both implementations are checked
  against `packages/ui/test/look-vectors.json`.
  """

  @accent "#1d4ed8"
  @css_bad ~r/[;{}<>\\@]|\/\*|\*\/|url\(/i

  @doc "What is wrong with a theme (the Op schema checks types and ranges), as messages."
  @spec problems(map()) :: [String.t()]
  def problems(theme) do
    [
      for(
        k <- ~w(accent background),
        v = theme[k],
        not (v =~ ~r/\A#[0-9a-fA-F]{6}\z/),
        do: "theme.#{k}: must be a color like #1d4ed8"
      ),
      if(is_binary(theme["font"]) and theme["font"] =~ @css_bad,
        do: "theme.font: must be a list of font names, without ; { } < > \\ @ or url()"
      ),
      if(is_binary(theme["logo"]) and not (theme["logo"] =~ ~r{\A/api/v1/icons/[\w.-]+\z}),
        do: "theme.logo: must be an uploaded icon (/api/v1/icons/…)"
      )
    ]
    |> List.flatten()
    |> Enum.reject(&is_nil/1)
  end

  @doc "The `--ket-dsr-*` variables of `theme` on `sel` (`:root`, `:host`); `scheme` wins over the theme's own."
  @spec css(map(), String.t(), String.t() | nil) :: String.t()
  def css(theme, sel, scheme \\ nil) do
    size =
      for {k, v} <- [
            {"radius", theme["radius"] && "#{theme["radius"]}px"},
            {"font", theme["font"]}
          ],
          v not in [nil, ""],
          do: "--ket-dsr-#{k}:#{v}"

    case scheme || theme["scheme"] || "auto" do
      "auto" ->
        "#{sel}{color-scheme:light dark;#{vars(theme, false, size)}}" <>
          "@media (prefers-color-scheme:dark){#{sel}{#{vars(theme, true, [])}}}"

      s ->
        "#{sel}{color-scheme:#{s};#{vars(theme, s == "dark", size)}}"
    end
  end

  defp vars(theme, dark?, more),
    do:
      Enum.join(
        for({k, v} <- derive(theme, dark?), do: "--ket-dsr-#{k}:#{v}") ++ more,
        ";"
      )

  @doc "The colors of one scheme, as `look.ts` `derive`."
  @spec derive(map(), boolean()) :: [{String.t(), String.t()}]
  def derive(theme, dark?) do
    {l, c, h} = from_hex(theme["background"] || "#ffffff")
    # a light input is the light surface and mirrors into the dark one, and the other way round
    m = if l < 0.5, do: l, else: 1.17 - l
    bl = if dark?, do: clamp(m, 0.12, 0.3), else: clamp(1.17 - m, 0.9, 1.0)
    bg = {bl, min(c, 0.04), h}
    k = theme["contrast"] || 30
    spread = if k <= 30, do: 0.6 + 0.4 * k / 30, else: 1 + (k - 30) / 70
    dir = if dark?, do: 1, else: -1
    tone = fn d, min -> away({bl + dir * d * spread, min(c, 0.02), h}, bg, min, dir) end

    {acc, on} = accent(away(from_hex(theme["accent"] || @accent), bg, 3, dir))

    [
      {"bg", to_hex(bg)},
      {"fg", to_hex(tone.(0.78, 7))},
      {"muted", to_hex(tone.(0.42, 4.5))},
      {"border", to_hex(tone.(0.3, 3))},
      {"line", to_hex(tone.(0.09, 1))},
      {"accent", to_hex(acc)},
      {"accent-fg", to_hex(on)},
      {"link", to_hex(away(acc, bg, 4.5, dir))},
      {"error", to_hex(away({if(dark?, do: 0.78, else: 0.5), 0.19, 25.0}, bg, 4.5, dir))}
    ]
  end

  # the accent under its own text, white or ink
  defp accent(acc) do
    {white, ink} = {{1.0, 0.0, 0.0}, {0.15, 0.0, 0.0}}

    if ratio(acc, white) >= ratio(acc, ink),
      do: {away(acc, white, 4.5, -1), white},
      else: {away(acc, ink, 4.5, 1), ink}
  end

  # moves L away from `bg` until `min` contrast (plus a margin for the hex rounding) or the end
  defp away({l, c, h} = x, bg, min, dir) do
    if ratio(x, bg) < min + 0.1 and l > 0 and l < 1,
      do: away({clamp(l + dir * 0.01, 0.0, 1.0), c, h}, bg, min, dir),
      else: x
  end

  defp ratio(a, b) do
    {x, y} = Enum.min_max([lum(a), lum(b)])
    (y + 0.05) / (x + 0.05)
  end

  defp lum(x) do
    [r, g, b] = for v <- linear(gamut(x)), do: clamp(v, 0, 1)
    0.2126 * r + 0.7152 * g + 0.0722 * b
  end

  # into sRGB by lowering chroma only (CSS Color 4 keeps L and H)
  defp gamut({l, c, h}), do: shrink({clamp(l, 0, 1), c, h})

  defp shrink({l, c, h} = x) do
    if c > 0.001 and Enum.any?(linear(x), &(&1 < -1.0e-4 or &1 > 1 + 1.0e-4)),
      do: shrink({l, c * 0.94, h}),
      else: x
  end

  defp linear({l, c, h}) do
    r = h * :math.pi() / 180
    {a, b} = {c * :math.cos(r), c * :math.sin(r)}
    x = cube(l + 0.3963377774 * a + 0.2158037573 * b)
    y = cube(l - 0.1055613458 * a - 0.0638541728 * b)
    z = cube(l - 0.0894841775 * a - 1.291485548 * b)

    [
      4.0767416621 * x - 3.3077115913 * y + 0.2309699292 * z,
      -1.2684380046 * x + 2.6097574011 * y - 0.3413193965 * z,
      -0.0041960863 * x - 0.7034186147 * y + 1.707614701 * z
    ]
  end

  defp cube(v), do: v * v * v

  defp from_hex("#" <> hex) do
    [r, g, b] =
      for <<two::binary-2 <- hex>> do
        v = String.to_integer(two, 16) / 255
        if v <= 0.04045, do: v / 12.92, else: :math.pow((v + 0.055) / 1.055, 2.4)
      end

    l = cbrt(0.4122214708 * r + 0.5363325363 * g + 0.0514459929 * b)
    m = cbrt(0.2119034982 * r + 0.6806995451 * g + 0.1073969566 * b)
    s = cbrt(0.0883024619 * r + 0.2817188376 * g + 0.6299787005 * b)
    a = 1.9779984951 * l - 2.428592205 * m + 0.4505937099 * s
    bb = 0.0259040371 * l + 0.7827717662 * m - 0.808675766 * s
    c = :math.sqrt(a * a + bb * bb)
    light = 0.2104542553 * l + 0.793617785 * m - 0.0040720468 * s

    if c < 1.0e-4,
      do: {light, 0.0, 0.0},
      else: {light, c, :math.fmod(:math.atan2(bb, a) * 180 / :math.pi() + 360, 360)}
  end

  defp cbrt(v), do: :math.pow(v, 1 / 3)

  defp to_hex(x) do
    "#" <>
      for v <- linear(gamut(x)), into: "" do
        c = clamp(v, 0, 1)
        s = if c <= 0.0031308, do: 12.92 * c, else: 1.055 * :math.pow(c, 1 / 2.4) - 0.055

        (s * 255)
        |> round()
        |> Integer.to_string(16)
        |> String.downcase()
        |> String.pad_leading(2, "0")
      end
  end

  defp clamp(v, lo, hi), do: v |> max(lo) |> min(hi)
end
