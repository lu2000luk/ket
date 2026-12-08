defmodule Ket.Messaging.Links do
  @moduledoc """
  Links in rendered messages (05 §11.3 step 10, §11.5.2, §14.2):

    * `sanitize/1`: an `href`/`src` that is not `http(s):`, `mailto:` or `tel:` (or relative) becomes `#`, so a
      variable can never produce a `javascript:` link;
    * `rewrite/2`: every `<a href>` with an `http(s)` URL becomes a signed click URL `/l/v1/c/<token>` (HMAC over
      the delivery id, the link's index and the URL, so the redirect needs no lookup), except URLs marked by the
      `notrack` filter and Ket's own unsubscribe and preference links;
    * `strip/1`: removes the `notrack` markers (previews, text parts);
    * `user_token/5` and `verify_user_token/2`: the `{env, usr, exp[, topic][, dlv]}` tokens of
      `ket.unsubscribe_url` and `ket.preferences_url` (90 days, §11.8); a token minted for a message carries its
      delivery id, so an opt-out through it is attributed to that delivery and its broadcast run (22 §6.1, #420).

  The key is `HMAC-SHA256(secret_key_base, "ket:messaging:links:v1")`, derived on every node. Absolute URLs use
  `KET_PUBLIC_URL`; without it they are root-relative.
  """
  @marker "⁣ket-notrack⁣"
  @user_ttl_s 90 * 24 * 3600
  @unsub_ttl_s 2 * 365 * 24 * 3600
  @attr ~r/(\s(?:href|src)\s*=\s*)(["'])(.*?)\2/is
  @bare_attr ~r/(\s(?:href|src)\s*=\s*)([^\s"'>]+)/is
  @anchor ~r/(<a\b[^>]*?\shref\s*=\s*)(["'])(.*?)\2/is
  @allowed ~w(http https mailto tel)

  @doc "`url` marked so `rewrite/2` leaves it alone."
  @spec notrack(String.t()) :: String.t()
  def notrack(url), do: @marker <> url

  @doc "The public base URL (`KET_PUBLIC_URL`, no trailing slash), or `\"\"`."
  @spec base() :: String.t()
  def base do
    case Keyword.get(Application.get_env(:ket, :boot, []), :public_url) do
      url when is_binary(url) and url != "" -> String.trim_trailing(url, "/")
      _ -> ""
    end
  end

  @doc "The tracked short link of `slug` (§14.2)."
  @spec short_link(String.t()) :: String.t()
  def short_link(slug), do: base() <> "/l/" <> URI.encode_www_form(slug)

  @doc "Replaces unsafe `href`/`src` values (quoted or not) by `#`."
  @spec sanitize(String.t()) :: String.t()
  def sanitize(html) do
    Regex.replace(@attr, html, fn whole, pre, q, value ->
      if safe?(value), do: whole, else: pre <> q <> "#" <> q
    end)
    |> then(
      &Regex.replace(@bare_attr, &1, fn whole, pre, value ->
        if safe?(value), do: whole, else: pre <> "#"
      end)
    )
  end

  defp safe?(value) do
    v =
      value
      |> String.replace(@marker, "")
      |> unescape_entities()
      |> String.replace(~r/[\x00-\x20\x7F]/u, "")

    case Regex.run(~r/\A([a-zA-Z][a-zA-Z0-9+.-]*):/, v) do
      [_, scheme] -> String.downcase(scheme) in @allowed
      # relative: no entity may hide a scheme before the first path, query or fragment character
      nil -> not (v |> String.split(["/", "?", "#"], parts: 2) |> hd() |> String.contains?("&"))
    end
  end

  # the value as a browser decodes it (numeric entities, `&colon;`, `&Tab;`, `&NewLine;`, then `&amp;`)
  defp unescape_entities(v) do
    v
    |> then(
      &Regex.replace(~r/&#x([0-9a-f]+);?/i, &1, fn _, h -> codepoint(String.to_integer(h, 16)) end)
    )
    |> then(&Regex.replace(~r/&#([0-9]+);?/, &1, fn _, d -> codepoint(String.to_integer(d)) end))
    |> then(&Regex.replace(~r/&colon;/i, &1, ":"))
    |> then(&Regex.replace(~r/&(tab|newline);/i, &1, ""))
    |> String.replace("&amp;", "&")
  end

  defp codepoint(n) when n in 0..0x10FFFF, do: <<n::utf8>>
  defp codepoint(_n), do: ""

  @doc "Removes `notrack` markers."
  @spec strip(String.t()) :: String.t()
  def strip(s), do: String.replace(s, @marker, "")

  @doc """
  Rewrites the `http(s)` anchors of `html` to signed click URLs of delivery `dlv_id` and strips the markers.
  Without a public URL the links stay as they are (a relative click URL would not work in a mail client).
  """
  @spec rewrite(String.t(), String.t()) :: String.t()
  def rewrite(html, dlv_id) do
    b = base()

    if b == "",
      do: strip(html),
      else: html |> replace_anchors(dlv_id, b, b <> "/p/v1/") |> strip()
  end

  defp replace_anchors(html, dlv_id, b, own) do
    counter = :counters.new(1, [])

    Regex.replace(@anchor, html, fn whole, pre, q, value ->
      url = value |> String.replace("&amp;", "&") |> String.trim()

      if String.contains?(value, @marker) or String.starts_with?(url, own) or
           not Regex.match?(~r/\Ahttps?:\/\//i, url) do
        whole
      else
        i = :counters.get(counter, 1)
        :counters.add(counter, 1, 1)
        pre <> q <> b <> "/l/v1/c/" <> click_token(dlv_id, i, url) <> q
      end
    end)
  end

  @doc """
  The hrefs of template source `html` that sends track, in click-token index order (the broadcast link table and
  click map, 22 §6.1): `http(s)` anchors and Liquid-valued ones, without `notrack` links and Ket's unsubscribe and
  preference links. shortcut: read from the source, so an href whose Liquid renders to a non-tracked URL shifts the
  later indexes; storing each click's URL would make it exact.
  """
  @spec tracked(String.t()) :: [String.t()]
  def tracked(html) do
    for [_, _pre, _q, value] <- Regex.scan(@anchor, html),
        url = value |> String.replace("&amp;", "&") |> String.trim(),
        not String.contains?(url, [
          @marker,
          "notrack",
          "ket.unsubscribe_url",
          "ket.preferences_url"
        ]),
        Regex.match?(~r/\Ahttps?:\/\//i, url) or String.starts_with?(url, "{{"),
        do: url
  end

  @doc "The signed click token of link `index` (`url`) in delivery `dlv_id`."
  @spec click_token(String.t(), non_neg_integer(), String.t()) :: String.t()
  def click_token(dlv_id, index, url) do
    payload = Base.url_encode64("#{dlv_id}\n#{index}\n#{url}", padding: false)
    payload <> "." <> mac(payload)
  end

  @doc "`{:ok, %{delivery_id, index, url}}` for a valid click token, else `:error`."
  @spec verify_click(String.t()) :: {:ok, map()} | :error
  def verify_click(token) do
    with {:ok, payload} <- verified(token),
         {:ok, bin} <- Base.url_decode64(payload, padding: false),
         [dlv, i, url] <- String.split(bin, "\n", parts: 3),
         {i, ""} <- Integer.parse(i) do
      {:ok, %{delivery_id: dlv, index: i, url: url}}
    else
      _ -> :error
    end
  end

  @doc """
  The unsubscribe (`:unsubscribe`) or preference center (`:preferences`) URL of a user (05 §11.8). An unsubscribe
  URL carries the message's `topic` (a key) when it has one, so its one-click POST leaves only that topic; both carry
  the delivery `dlv` when given (22 §6.1).
  """
  @spec user_url(
          :unsubscribe | :preferences,
          String.t(),
          String.t(),
          DateTime.t(),
          String.t() | nil,
          String.t() | nil
        ) ::
          String.t()
  def user_url(kind, env_id, user_id, now \\ DateTime.utc_now(), topic \\ nil, dlv \\ nil) do
    if kind == :unsubscribe,
      do: base() <> "/p/v1/u/" <> user_token(env_id, user_id, now, topic, dlv, @unsub_ttl_s),
      else: base() <> "/p/v1/prefs/" <> user_token(env_id, user_id, now, nil, dlv)
  end

  @doc """
  A `{env, usr, exp[, topic][, dlv]}` token, valid for `ttl_s` from `now` (default 90 days; unsubscribe links get 2
  years, as one-click links must keep working in old mail). With a delivery the topic field is always present (empty
  without a topic).
  """
  @spec user_token(
          String.t(),
          String.t(),
          DateTime.t(),
          String.t() | nil,
          String.t() | nil,
          pos_integer()
        ) :: String.t()
  def user_token(
        env_id,
        user_id,
        now \\ DateTime.utc_now(),
        topic \\ nil,
        dlv \\ nil,
        ttl_s \\ @user_ttl_s
      ) do
    exp = DateTime.to_unix(now) + ttl_s

    fields =
      cond do
        is_binary(dlv) -> [env_id, user_id, exp, topic || "", dlv]
        is_binary(topic) -> [env_id, user_id, exp, topic]
        true -> [env_id, user_id, exp]
      end

    payload = Base.url_encode64(Enum.join(fields, "\n"), padding: false)
    payload <> "." <> mac(payload)
  end

  @doc """
  `{:ok, %{env_id, user_id, topic, delivery_id}}` for a valid, unexpired user token (`topic` and `delivery_id` nil
  without one), else `:error`.
  """
  @spec verify_user_token(String.t(), DateTime.t()) :: {:ok, map()} | :error
  def verify_user_token(token, now \\ DateTime.utc_now()) do
    with {:ok, payload} <- verified(token),
         {:ok, bin} <- Base.url_decode64(payload, padding: false),
         [env, usr, exp | rest] when length(rest) <= 2 <- String.split(bin, "\n"),
         {exp, ""} <- Integer.parse(exp),
         true <- exp > DateTime.to_unix(now) do
      [topic, dlv] = Enum.take(rest ++ [nil, nil], 2)
      {:ok, %{env_id: env, user_id: usr, topic: blank(topic), delivery_id: blank(dlv)}}
    else
      _ -> :error
    end
  end

  defp blank(""), do: nil
  defp blank(v), do: v

  defp verified(token) when is_binary(token) do
    with [payload, sig] <- String.split(token, ".", parts: 2),
         true <- Plug.Crypto.secure_compare(mac(payload), sig) do
      {:ok, payload}
    else
      _ -> :error
    end
  end

  defp verified(_), do: :error

  defp mac(payload) do
    :crypto.mac(:hmac, :sha256, key(), payload)
    |> binary_part(0, 16)
    |> Base.url_encode64(padding: false)
  end

  defp key do
    secret =
      Keyword.get(Application.get_env(:ket, :boot, []), :secret_key_base) || "ket-dev-links"

    :crypto.mac(:hmac, :sha256, secret, "ket:messaging:links:v1")
  end
end
