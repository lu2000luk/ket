defmodule Ket.Legal.DER do
  @moduledoc """
  The little ASN.1 DER the seal needs (22 §14.5): building a certificate and a CMS signature, reading certificates and
  P12 files. A read node is `{tag, value, raw}`: `value` the child nodes of a constructed one, else its bytes; `raw` the
  whole encoding, so a name or a certificate is copied and never re-encoded.
  """

  @type tree :: {byte(), [tree()] | binary(), binary()}

  @doc "One value with its tag byte."
  @spec tlv(byte(), iodata()) :: binary()
  def tlv(tag, content) do
    content = IO.iodata_to_binary(content)
    <<tag, len(byte_size(content))::binary, content::binary>>
  end

  defp len(n) when n < 128, do: <<n>>

  defp len(n) do
    bytes = :binary.encode_unsigned(n)
    <<128 + byte_size(bytes), bytes::binary>>
  end

  def seq(items), do: tlv(0x30, items)
  @doc "A SET OF: DER sorts its encodings."
  def set(items), do: tlv(0x31, Enum.sort(items))
  def octets(bin), do: tlv(0x04, bin)
  def bits(bin), do: tlv(0x03, [0, bin])
  def utf8(s), do: tlv(0x0C, s)
  def null, do: <<5, 0>>
  def bool(true), do: <<1, 1, 255>>
  @doc "Context tag `n` around whole values."
  def ctx(n, items), do: tlv(0xA0 + n, items)

  def int(n) when n >= 0 do
    bin = :binary.encode_unsigned(n)
    tlv(0x02, if(:binary.first(bin) > 127, do: [0, bin], else: bin))
  end

  def oid(text) do
    [a, b | rest] = text |> String.split(".") |> Enum.map(&String.to_integer/1)
    tlv(0x06, [base128(a * 40 + b) | Enum.map(rest, &base128/1)])
  end

  defp base128(n), do: base128(div(n, 128), [rem(n, 128)])
  defp base128(0, acc), do: acc
  defp base128(n, acc), do: base128(div(n, 128), [128 + rem(n, 128) | acc])

  @doc "A certificate time: two-digit years until 2049 (RFC 5280 §4.1.2.5)."
  def time(%DateTime{year: y} = t) when y < 2050,
    do: tlv(0x17, Calendar.strftime(t, "%y%m%d%H%M%SZ"))

  def time(t), do: tlv(0x18, Calendar.strftime(t, "%Y%m%d%H%M%SZ"))

  @doc "Reads the first value of `bin`."
  @spec read(binary()) :: {:ok, tree(), binary()} | :error
  def read(<<tag, rest::binary>> = bin) do
    with {:ok, n, body} <- read_len(rest),
         true <- byte_size(body) >= n and Bitwise.band(tag, 31) != 31 do
      <<content::binary-size(^n), rest::binary>> = body
      raw = binary_part(bin, 0, byte_size(bin) - byte_size(rest))

      with {:ok, value} <- value(tag, content), do: {:ok, {tag, value, raw}, rest}
    else
      _ -> :error
    end
  end

  def read(_), do: :error

  # bit 6: a constructed value holds more of them
  defp value(tag, content) when Bitwise.band(tag, 0x20) != 0, do: read_all(content, [])
  defp value(_tag, content), do: {:ok, content}

  defp read_all("", acc), do: {:ok, Enum.reverse(acc)}

  defp read_all(bin, acc),
    do: with({:ok, node, rest} <- read(bin), do: read_all(rest, [node | acc]))

  defp read_len(<<n, rest::binary>>) when n < 128, do: {:ok, n, rest}

  defp read_len(<<n, rest::binary>>) when n in 129..132 and byte_size(rest) >= n - 128 do
    <<len::binary-size(^n - 128), rest::binary>> = rest
    {:ok, :binary.decode_unsigned(len), rest}
  end

  defp read_len(_), do: :error

  @doc "The dotted text of an OID node."
  def oid_text({0x06, bytes, _}) do
    [first | rest] = arcs(bytes, 0)
    a = min(div(first, 40), 2)
    Enum.join([a, first - a * 40 | rest], ".")
  end

  defp arcs("", _), do: []
  defp arcs(<<1::1, v::7, rest::binary>>, acc), do: arcs(rest, acc * 128 + v)
  defp arcs(<<0::1, v::7, rest::binary>>, acc), do: [acc * 128 + v | arcs(rest, 0)]

  def int_value({0x02, bytes, _}), do: :binary.decode_unsigned(bytes)

  @doc "The time of a UTCTime or GeneralizedTime node."
  def time_value({0x17, <<yy::binary-2, rest::binary>>, _}) do
    century = if String.to_integer(yy) < 50, do: "20", else: "19"
    time_of(century <> yy <> rest)
  end

  def time_value({0x18, text, _}), do: time_of(text)

  defp time_of(
         <<y::binary-4, m::binary-2, d::binary-2, h::binary-2, mi::binary-2, s::binary-2, "Z">>
       ) do
    {:ok, t, _} = DateTime.from_iso8601("#{y}-#{m}-#{d}T#{h}:#{mi}:#{s}Z")
    t
  end
end
