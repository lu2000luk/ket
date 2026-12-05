defmodule Ket.Proxy.Parse do
  @moduledoc """
  Forwarding header parsers (12 §3.3): addresses with or without ports and brackets, RFC 7239 `Forwarded`, and
  `X-Forwarded-For`, plus the right-to-left walk past trusted hops. Every address is checked with
  `:inet.parse_strict_address/1`; anything else is `:garbage`.
  """

  @type hop :: {:addr, :inet.ip_address()} | :unknown | :garbage

  @doc """
  An address from a header value: `1.2.3.4`, `1.2.3.4:443`, `2001:db8::1`, `[2001:db8::1]` or
  `"[2001:db8::1]:443"` (quotes allowed).
  """
  @spec addr(String.t()) :: {:ok, :inet.ip_address()} | :error
  def addr(text) when is_binary(text) do
    text = text |> String.trim() |> unquote_value()

    strict(host(text))
  end

  def addr(_), do: :error

  defp host("[" <> rest) do
    case String.split(rest, "]", parts: 2) do
      [v6, ""] -> v6
      [v6, ":" <> port] -> with_port(v6, port)
      _ -> :bad
    end
  end

  defp host(text) do
    case String.split(text, ":") do
      [v4, port] -> with_port(v4, port)
      _ -> text
    end
  end

  defp with_port(host, port), do: if(port?(port), do: host, else: :bad)

  @doc "`CloudFront-Viewer-Address`: `ip:port`, split on the last colon (IPv6 has no brackets there)."
  @spec viewer_address(String.t()) :: {:ok, :inet.ip_address()} | :error
  def viewer_address(text) when is_binary(text) do
    text = String.trim(text)

    case :binary.matches(text, ":") do
      [] ->
        strict(text)

      ms ->
        {at, 1} = List.last(ms)

        if port?(binary_part(text, at + 1, byte_size(text) - at - 1)),
          do: strict(binary_part(text, 0, at)),
          else: :error
    end
  end

  def viewer_address(_), do: :error

  @doc """
  RFC 7239 `Forwarded`: every header line joined, elements split on `,`, pairs on `;`, names case-insensitive.
  One `{hop, proto}` per element, left to right; `for=unknown` and obfuscated `_name` nodes are `:unknown`, an
  element without `for=` or with an unparsable one `:garbage`.
  """
  @spec forwarded([String.t()]) :: [{hop(), String.t() | nil}]
  def forwarded(values) do
    values
    |> Enum.join(",")
    |> split_unquoted(?,)
    |> Enum.reject(&(String.trim(&1) == ""))
    |> Enum.map(fn element ->
      pairs =
        for pair <- split_unquoted(element, ?;),
            [k, v] <- [String.split(pair, "=", parts: 2)],
            into: %{},
            do: {k |> String.trim() |> String.downcase(), v |> String.trim() |> unquote_value()}

      {for_node(pairs["for"]), proto(pairs["proto"])}
    end)
  end

  defp for_node(nil), do: :garbage
  defp for_node("_" <> _), do: :unknown

  defp for_node(v) do
    if String.downcase(v) == "unknown", do: :unknown, else: hop(v)
  end

  @doc "`X-Forwarded-For`: every header line merged in order, one hop per entry, left to right."
  @spec xff([String.t()]) :: [hop()]
  def xff(values) do
    values
    |> Enum.flat_map(&String.split(&1, ","))
    |> Enum.map(&String.trim/1)
    |> Enum.reject(&(&1 == ""))
    |> Enum.map(fn v -> if String.downcase(v) == "unknown", do: :unknown, else: hop(v) end)
  end

  defp hop(v) do
    case addr(v) do
      {:ok, ip} -> {:addr, ip}
      :error -> :garbage
    end
  end

  @doc """
  The client from `hops` (`[{hop, meta}]`, left to right), walking right to left: trusted hops (`trusted?`) are
  skipped and the first untrusted one is the client; all trusted: the leftmost. Entries left of the client are
  client-supplied and never read.

    * `{:ok, ip, meta}`: the client;
    * `{:unknown, ip | nil, meta}`: an `unknown`/obfuscated node ended the walk; `ip` is the last trusted hop seen
      (nil: none, the caller uses the peer);
    * `:none`: no hops, or a garbage entry where the walk needed an address.
  """
  @spec walk([{hop(), term()}], (:inet.ip_address() -> boolean())) ::
          {:ok, :inet.ip_address(), term()} | {:unknown, :inet.ip_address() | nil, term()} | :none
  def walk(hops, trusted?) do
    hops
    |> Enum.reverse()
    |> Enum.reduce_while(:none, fn
      {{:addr, ip}, meta}, _acc ->
        if trusted?.(ip), do: {:cont, {:ok, ip, meta}}, else: {:halt, {:ok, ip, meta}}

      {:unknown, meta}, acc ->
        {:halt, {:unknown, last_ip(acc), meta}}

      {:garbage, _meta}, _acc ->
        {:halt, :none}
    end)
  end

  defp last_ip({:ok, ip, _}), do: ip
  defp last_ip(_), do: nil

  defp proto(nil), do: nil

  defp proto(p) do
    case String.downcase(p) do
      p when p in ["http", "https"] -> p
      _ -> nil
    end
  end

  defp strict(text) when is_binary(text) and text != "" do
    case :inet.parse_strict_address(to_charlist(text)) do
      {:ok, ip} -> {:ok, ip}
      _ -> :error
    end
  end

  defp strict(_), do: :error

  defp port?(p), do: p =~ ~r/\A[0-9]{1,5}\z/

  defp unquote_value(<<?", rest::binary>>) do
    if String.ends_with?(rest, "\""),
      do: rest |> binary_part(0, byte_size(rest) - 1) |> String.replace("\\\"", "\""),
      else: rest
  end

  defp unquote_value(v), do: v

  # splits on `sep` outside double quotes
  defp split_unquoted(text, sep), do: split_unquoted(text, sep, false, [], [])

  defp split_unquoted(<<>>, _sep, _q, cur, acc),
    do: Enum.reverse([cur |> Enum.reverse() |> IO.iodata_to_binary() | acc])

  defp split_unquoted(<<?\\, c, rest::binary>>, sep, true, cur, acc),
    do: split_unquoted(rest, sep, true, [c, ?\\ | cur], acc)

  defp split_unquoted(<<?", rest::binary>>, sep, q, cur, acc),
    do: split_unquoted(rest, sep, not q, [?" | cur], acc)

  defp split_unquoted(<<c, rest::binary>>, sep, false, cur, acc) when c == sep,
    do:
      split_unquoted(rest, sep, false, [], [cur |> Enum.reverse() |> IO.iodata_to_binary() | acc])

  defp split_unquoted(<<c, rest::binary>>, sep, q, cur, acc),
    do: split_unquoted(rest, sep, q, [c | cur], acc)
end
