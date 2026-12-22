defmodule Ket.Messaging.Templates.Filters do
  @moduledoc """
  Ket's Liquid filters on top of `solid`'s standard ones (05 §11.5.2): `date: "<strftime>", tz: ?` (the recipient's
  `tz` by default), `money: "<ISO 4217>"` (minor units, or micros with `unit: "micros"`, locale-formatted),
  `number` (locale grouping), `json` (JSON-encode), `utm: "<campaign>"` (UTM parameters unless the URL has some),
  `track_link: "<lnk slug>"` (the tracked short link `/l/<slug>`, §14.2), `notrack` (exempts a URL from click
  rewriting), `raw` (no escaping; `Ket.Messaging.Templates.Liquid` drops it when it is last), and the internal
  escape filter the parser appends.
  """
  alias Ket.Messaging.Links

  @zero_decimals ~w(BIF CLP DJF GNF ISK JPY KMF KRW PYG RWF UGX VND VUV XAF XOF XPF)
  @three_decimals ~w(BHD IQD JOD KWD LYD OMR TND)
  @symbols %{"USD" => "$", "EUR" => "€", "GBP" => "£", "JPY" => "¥", "INR" => "₹", "KRW" => "₩"}
  @dot_comma ~w(de es it pt nl da id tr el ro hr sl sr)
  @space_comma ~w(fr ru pl cs sk sv nb no fi uk hu bg lt lv et)
  @slack_entities %{"&" => "&amp;", "<" => "&lt;", ">" => "&gt;"}

  @doc "The `custom_filters` function for one render: `mode` picks the escaping, `opts` the locale, tz, now, channel."
  @spec fun(atom(), keyword()) :: (String.t(), list() -> {:ok, term()} | :error)
  def fun(mode, opts) do
    o = %{
      mode: mode,
      locale: opts[:locale] || "en",
      tz: opts[:tz] || "Etc/UTC",
      now: opts[:now] || DateTime.utc_now(),
      channel: opts[:channel] || "email"
    }

    fn name, args -> filter(name, args, o) end
  end

  defp filter("ket_escape", [v, name], %{mode: :markdown}) when v in [nil, ""],
    do: {:ok, "\u{E002}" <> name <> "\u{E003}"}

  defp filter("ket_escape", [v | _], o), do: {:ok, escape(o.mode, v)}
  defp filter("raw", [v | _], _o), do: {:ok, v}
  defp filter("json", [v | _], _o), do: {:ok, Jason.encode!(v)}
  defp filter("notrack", [v | _], _o), do: {:ok, Links.notrack(str(v))}
  defp filter("date", [v], o), do: date(v, "%Y-%m-%d", o.tz, o)
  defp filter("date", [v, fmt], o), do: date(v, fmt, o.tz, o)
  defp filter("date", [v, fmt, %{} = named], o), do: date(v, fmt, named["tz"] || o.tz, o)
  defp filter("number", [v | _], o), do: number(v, o.locale)
  defp filter("money", [v, cur], o), do: money(v, cur, :minor, o.locale)

  defp filter("money", [v, cur, %{} = named], o),
    do: money(v, cur, if(named["unit"] == "micros", do: :micros, else: :minor), o.locale)

  defp filter("utm", [url, campaign | _], o), do: {:ok, utm(str(url), str(campaign), o.channel)}
  defp filter("track_link", [_v, slug | _], _o), do: {:ok, Links.short_link(str(slug))}
  defp filter(_name, _args, _o), do: :error

  @doc "Escapes one output value for `mode`."
  @spec escape(atom(), term()) :: String.t()
  def escape(:html, v), do: v |> str() |> Plug.HTML.html_escape()

  def escape(:json, v) do
    json = v |> str() |> Jason.encode!()
    binary_part(json, 1, byte_size(json) - 2)
  end

  # Slack control sequences (<!channel>, <url|label>, <@U1>) need `<`; `&` keeps entities literal
  def escape(:slack, v), do: v |> str() |> String.replace(~w(& < >), &@slack_entities[&1])

  # a zero-width space after `@` stops @everyone, @here and <@id> / <@&role> mentions
  def escape(:discord, v), do: v |> str() |> String.replace("@", "@​")

  # private-use U+E000..U+E003 mark signature fields and empty variables; no value may hold them
  def escape(:markdown, v) do
    v
    |> str()
    |> String.replace(~r/\r\n?/, "\n")
    |> String.replace(~r/[\x00-\x09\x0B-\x1F\x7F\x{E000}-\x{E003}]/u, " ")
    |> String.replace(~r/[\\`*_{}\[\]<>|~#]/, "\\\\\\0")
    # a value at the start of a line must not read as a list marker: "- x", "(a) x", "1. x"
    |> String.replace(~r/\A(\s*)(?=[-+](\s|\z)|\()/, "\\1\\")
    |> String.replace(~r/\A(\s*\d+)(?=[.)](\s|\z))/, "\\1\\")
    |> String.replace("\n", "<br>")
  end

  def escape(_mode, v), do: str(v)

  @doc "The names of the empty variables a `:markdown` render printed, in order."
  @spec missing(String.t()) :: [String.t()]
  def missing(out),
    do:
      ~r/\x{E002}([^\x{E003}]*)\x{E003}/u
      |> Regex.scan(out, capture: :all_but_first)
      |> List.flatten()
      |> Enum.uniq()

  defp str(nil), do: ""
  defp str(v) when is_binary(v), do: v
  defp str(v) when is_map(v) or is_list(v), do: Jason.encode!(v)
  defp str(v), do: to_string(v)

  # --- date ----------------------------------------------------------------------------------------------------------

  defp date(v, fmt, tz, o) do
    case to_datetime(v, o.now) do
      nil -> {:ok, v}
      dt -> {:ok, Calendar.strftime(shift(dt, tz), str(fmt))}
    end
  rescue
    _ -> {:ok, v}
  end

  defp to_datetime(v, now) when v in ["now", "today"], do: now
  defp to_datetime(%DateTime{} = dt, _now), do: dt

  defp to_datetime(v, _now) when is_integer(v),
    do: DateTime.from_unix!(v, if(abs(v) > 100_000_000_000, do: :millisecond, else: :second))

  defp to_datetime(v, _now) when is_binary(v) do
    case DateTime.from_iso8601(v) do
      {:ok, dt, _} ->
        dt

      _ ->
        case Date.from_iso8601(v) do
          {:ok, d} -> DateTime.new!(d, ~T[00:00:00])
          _ -> nil
        end
    end
  end

  defp to_datetime(_v, _now), do: nil

  defp shift(dt, tz) do
    case DateTime.shift_zone(dt, str(tz)) do
      {:ok, shifted} -> shifted
      _ -> dt
    end
  end

  # --- numbers -------------------------------------------------------------------------------------------------------

  defp number(v, locale) do
    case decimal(v) do
      nil -> {:ok, v}
      d -> {:ok, group(Decimal.to_string(Decimal.normalize(d), :normal), locale)}
    end
  end

  defp money(v, cur, unit, locale) do
    cur = cur |> str() |> String.upcase()
    digits = digits(cur)

    case decimal(v) do
      nil ->
        {:ok, v}

      d ->
        div = if unit == :micros, do: 1_000_000, else: Integer.pow(10, digits)
        amount = d |> Decimal.div(div) |> Decimal.round(digits) |> Decimal.to_string(:normal)
        {:ok, place(group(amount, locale), cur, locale)}
    end
  end

  defp digits(cur) when cur in @zero_decimals, do: 0
  defp digits(cur) when cur in @three_decimals, do: 3
  defp digits(_cur), do: 2

  defp place(amount, cur, locale) do
    sym = Map.get(@symbols, cur)

    cond do
      lang(locale) in (@dot_comma ++ @space_comma) -> "#{amount} #{sym || cur}"
      sym -> sym <> amount
      true -> "#{cur} #{amount}"
    end
  end

  defp decimal(v) when is_integer(v), do: Decimal.new(v)
  defp decimal(v) when is_float(v), do: Decimal.from_float(v)

  defp decimal(v) when is_binary(v) do
    case Decimal.parse(v) do
      {d, ""} -> d
      _ -> nil
    end
  end

  defp decimal(_v), do: nil

  # "-1234567.5" → "-1,234,567.5" (en), "-1.234.567,5" (de), "-1 234 567,5" (fr)
  defp group(s, locale) do
    {sign, s} =
      if String.starts_with?(s, "-"), do: {"-", String.slice(s, 1..-1//1)}, else: {"", s}

    [int | frac] = String.split(s, ".", parts: 2)
    {thousands, point} = separators(lang(locale))

    int =
      int
      |> String.reverse()
      |> String.graphemes()
      |> Enum.chunk_every(3)
      |> Enum.map_join(thousands, &Enum.join/1)
      |> String.reverse()

    sign <> int <> Enum.map_join(frac, &(point <> &1))
  end

  defp separators(l) when l in @dot_comma, do: {".", ","}
  defp separators(l) when l in @space_comma, do: {" ", ","}
  defp separators(_l), do: {",", "."}

  defp lang(locale), do: locale |> str() |> String.split(["-", "_"]) |> hd() |> String.downcase()

  # --- urls ----------------------------------------------------------------------------------------------------------

  defp utm(url, campaign, channel) do
    uri = URI.parse(url)
    query = URI.decode_query(uri.query || "")

    if Enum.any?(Map.keys(query), &String.starts_with?(&1, "utm_")) do
      url
    else
      extra =
        URI.encode_query(%{
          "utm_source" => "ket",
          "utm_medium" => channel,
          "utm_campaign" => campaign
        })

      URI.to_string(%{
        uri
        | query: if(uri.query in [nil, ""], do: extra, else: uri.query <> "&" <> extra)
      })
    end
  end
end
