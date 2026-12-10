defmodule Ket.Obs.RemoteRead do
  @moduledoc """
  Prometheus remote read on the wire (21 §5.3.4): a `ReadRequest` arrives as snappy-compressed protobuf; the answer
  is a snappy-compressed `ReadResponse` (`SAMPLES`) or, when the client accepts `STREAMED_XOR_CHUNKS`, a stream of
  `ChunkedReadResponse` frames (uvarint size, big-endian CRC32C, message) whose chunks are Gorilla XOR encoded as
  Prometheus's `chunkenc` writes them (≤ 120 samples per chunk). The messages are the `prometheus/prompb` ones
  (`remote.proto`, `types.proto`), encoded and decoded here by hand: the few fields remote read uses.

  The decoders of the answers (`decode_read_response/1`, `decode_frames/1`, `decode_xor/1`) are what a client
  does; the tests use them.
  """

  import Bitwise

  @max_body 32 * 1024 * 1024
  @chunk_samples 120
  @types %{0 => "=", 1 => "!=", 2 => "=~", 3 => "!~"}
  @nan_bits 0x7FF8000000000001
  @inf_bits 0x7FF0000000000000
  @ninf_bits 0xFFF0000000000000

  @crc_table (for n <- 0..255 do
                Enum.reduce(1..8, n, fn _, c ->
                  if (c &&& 1) == 1, do: bxor(c >>> 1, 0x82F63B78), else: c >>> 1
                end)
              end)
             |> List.to_tuple()

  @doc "The protobuf `ResponseType`s: 0 `SAMPLES`, 1 `STREAMED_XOR_CHUNKS`."
  def samples, do: 0
  def streamed, do: 1

  # ---- the request ----

  @doc """
  A snappy-compressed `ReadRequest`: `{:ok, %{queries: [%{start_ms, end_ms, matchers: [{name, op, value}]}],
  accepted: [type]}}` or `{:error, reason}`.
  """
  @spec decode_request(binary()) :: {:ok, map()} | {:error, String.t()}
  def decode_request(body) do
    with {:ok, raw} <- snappy_decode(body), {:ok, fields} <- fields(raw) do
      queries = for {1, bin} <- fields, do: query(bin)
      accepted = Enum.flat_map(fields, &accepted/1)
      {:ok, %{queries: queries, accepted: accepted}}
    end
  catch
    {:bad, reason} -> {:error, reason}
  end

  defp query(bin) do
    fs = ok!(fields(bin))

    %{
      start_ms: int64(field(fs, 1, 0)),
      end_ms: int64(field(fs, 2, 0)),
      matchers: for({3, m} <- fs, do: matcher(m))
    }
  end

  defp matcher(bin) do
    fs = ok!(fields(bin))

    case Map.fetch(@types, field(fs, 1, 0)) do
      {:ok, op} -> {field(fs, 2, ""), op, field(fs, 3, "")}
      :error -> throw({:bad, "unknown matcher type"})
    end
  end

  # `accepted_response_types`, packed or not
  defp accepted({2, n}) when is_integer(n), do: [n]
  defp accepted({2, bin}) when is_binary(bin), do: varints(bin, [])
  defp accepted(_field), do: []

  defp varints(<<>>, acc), do: Enum.reverse(acc)

  defp varints(bin, acc) do
    {n, rest} = uvarint!(bin)
    varints(rest, [n | acc])
  end

  defp field(fs, n, default) do
    case List.keyfind(fs, n, 0) do
      {^n, v} -> v
      nil -> default
    end
  end

  defp ok!({:ok, v}), do: v
  defp ok!({:error, reason}), do: throw({:bad, reason})

  @doc "Encodes a `ReadRequest` (clients and tests), snappy-compressed."
  @spec encode_request([map()], [non_neg_integer()]) :: binary()
  def encode_request(queries, accepted) do
    q =
      Enum.map(
        queries,
        &msg(1, [
          vint(1, &1.start_ms),
          vint(2, &1.end_ms) | Enum.map(&1.matchers, fn m -> encode_matcher(m) end)
        ])
      )

    snappy_encode(IO.iodata_to_binary([q | Enum.map(accepted, &vint(2, &1))]))
  end

  defp encode_matcher({name, op, value}) do
    {type, _op} = Enum.find(@types, fn {_k, v} -> v == op end)
    msg(3, [vint(1, type), bytes(2, name), bytes(3, value)])
  end

  # ---- SAMPLES ----

  @doc """
  The snappy-compressed `ReadResponse` of `results` (one per query: a list of `%{labels: [{name, value}], samples:
  [{t_ms, value}]}`, labels sorted by name).
  """
  @spec read_response([[map()]]) :: binary()
  def read_response(results) do
    results
    |> Enum.map(fn series -> msg(1, Enum.map(series, &timeseries/1)) end)
    |> IO.iodata_to_binary()
    |> snappy_encode()
  end

  defp timeseries(%{labels: labels, samples: samples}) do
    msg(1, [
      Enum.map(labels, &label/1),
      Enum.map(samples, fn {t, v} -> msg(2, [double(1, v), vint(2, t)]) end)
    ])
  end

  defp label({name, value}), do: msg(1, [bytes(1, name), bytes(2, value)])

  @doc "Decodes a snappy-compressed `ReadResponse`: `{:ok, [[%{labels, samples}]]}`."
  @spec decode_read_response(binary()) :: {:ok, [[map()]]} | {:error, String.t()}
  def decode_read_response(body) do
    with {:ok, raw} <- snappy_decode(body), {:ok, fs} <- fields(raw) do
      {:ok,
       for {1, result} <- fs do
         for {1, ts} <- ok!(fields(result)), do: series(ts, :samples)
       end}
    end
  catch
    {:bad, reason} -> {:error, reason}
  end

  defp series(bin, kind) do
    fs = ok!(fields(bin))
    labels = for {1, l} <- fs, do: decode_label(l)

    case kind do
      :samples ->
        %{
          labels: labels,
          samples:
            for {2, s} <- fs do
              sf = ok!(fields(s))
              {int64(field(sf, 2, 0)), float_of(field(sf, 1, <<0::64>>))}
            end
        }

      :chunks ->
        %{labels: labels, chunks: for({2, c} <- fs, do: chunk(c))}
    end
  end

  defp decode_label(bin) do
    fs = ok!(fields(bin))
    {field(fs, 1, ""), field(fs, 2, "")}
  end

  defp chunk(bin) do
    fs = ok!(fields(bin))

    %{
      min_time_ms: int64(field(fs, 1, 0)),
      max_time_ms: int64(field(fs, 2, 0)),
      type: field(fs, 3, 0),
      samples: decode_xor(field(fs, 4, <<0, 0>>))
    }
  end

  # ---- STREAMED_XOR_CHUNKS ----

  @doc """
  The `ChunkedReadResponse` frames of `results` (as `read_response/1`), one frame per series: iodata of uvarint
  size, big-endian CRC32C (Castagnoli) and the message.
  """
  @spec frames([[map()]]) :: iodata()
  def frames(results) do
    for {series, i} <- Enum.with_index(results), s <- series do
      chunks =
        s.samples
        |> Enum.chunk_every(@chunk_samples)
        |> Enum.map(fn part ->
          {t0, _} = hd(part)
          {tn, _} = List.last(part)
          msg(2, [vint(1, t0), vint(2, tn), vint(3, 1), bytes(4, xor_chunk(part))])
        end)

      body = IO.iodata_to_binary([msg(1, [Enum.map(s.labels, &label/1), chunks]), vint(2, i)])
      [uvarint(byte_size(body)), <<crc32c(body)::32>>, body]
    end
  end

  @doc "Decodes a stream of frames: `{:ok, [%{query_index, series: [%{labels, chunks}]}]}` (CRCs checked)."
  @spec decode_frames(binary()) :: {:ok, [map()]} | {:error, String.t()}
  def decode_frames(bin) do
    {:ok, frames_loop(bin, [])}
  catch
    {:bad, reason} -> {:error, reason}
  end

  defp frames_loop(<<>>, acc), do: Enum.reverse(acc)

  defp frames_loop(bin, acc) do
    {size, rest} = uvarint!(bin)

    case rest do
      <<crc::32, body::binary-size(^size), more::binary>> ->
        if crc32c(body) != crc, do: throw({:bad, "frame checksum mismatch"})
        fs = ok!(fields(body))

        frame = %{
          query_index: int64(field(fs, 2, 0)),
          series: for({1, s} <- fs, do: series(s, :chunks))
        }

        frames_loop(more, [frame | acc])

      _ ->
        throw({:bad, "truncated frame"})
    end
  end

  # ---- XOR chunks (Prometheus chunkenc) ----

  @doc "One XOR chunk of `samples` (`{t_ms, value}`, at most 65535)."
  @spec xor_chunk([{integer(), term()}]) :: binary()
  def xor_chunk(samples) do
    st = %{bits: <<>>, t: 0, delta: 0, v: 0, leading: 0xFF, trailing: 0}

    st =
      samples
      |> Enum.with_index()
      |> Enum.reduce(st, fn {{t, v}, i}, st -> append(st, i, t, float_bits(v)) end)

    bits = st.bits
    pad = rem(8 - rem(bit_size(bits), 8), 8)
    <<length(samples)::16, bits::bitstring, 0::size(pad)>>
  end

  defp append(st, 0, t, vb),
    do: %{st | bits: <<st.bits::bitstring, varint(t)::binary, vb::64>>, t: t, v: vb}

  defp append(st, 1, t, vb) do
    delta = t - st.t
    st = %{st | bits: <<st.bits::bitstring, uvarint(delta)::binary>>, t: t, delta: delta}
    write_value(st, vb)
  end

  defp append(st, _i, t, vb) do
    delta = t - st.t
    dod = delta - st.delta

    head =
      cond do
        dod == 0 -> <<0::1>>
        in_range?(dod, 14) -> <<0b10::2, dod::size(14)>>
        in_range?(dod, 17) -> <<0b110::3, dod::size(17)>>
        in_range?(dod, 20) -> <<0b1110::4, dod::size(20)>>
        true -> <<0b1111::4, dod::size(64)>>
      end

    write_value(%{st | bits: <<st.bits::bitstring, head::bitstring>>, t: t, delta: delta}, vb)
  end

  defp in_range?(x, n), do: x >= -((1 <<< (n - 1)) - 1) and x <= 1 <<< (n - 1)

  defp write_value(st, vb) do
    delta = bxor(vb, st.v)
    st = %{st | v: vb}

    if delta == 0 do
      %{st | bits: <<st.bits::bitstring, 0::1>>}
    else
      leading = min(64 - bit_length(delta), 31)
      trailing = trailing_zeros(delta, 0)

      if st.leading != 0xFF and leading >= st.leading and trailing >= st.trailing do
        sig = 64 - st.leading - st.trailing

        %{
          st
          | bits: <<st.bits::bitstring, 0b10::2, delta >>> st.trailing::size(sig)>>
        }
      else
        sig = 64 - leading - trailing

        %{
          st
          | bits:
              <<st.bits::bitstring, 0b11::2, leading::5, rem(sig, 64)::6,
                delta >>> trailing::size(sig)>>,
            leading: leading,
            trailing: trailing
        }
      end
    end
  end

  defp bit_length(0), do: 0
  defp bit_length(x), do: x |> Integer.digits(2) |> length()

  defp trailing_zeros(x, n) when (x &&& 1) == 1, do: n
  defp trailing_zeros(x, n), do: trailing_zeros(x >>> 1, n + 1)

  @doc "Decodes an XOR chunk to `[{t_ms, value}]`."
  @spec decode_xor(binary()) :: [{integer(), term()}]
  def decode_xor(<<0::16, _::bitstring>>), do: []

  def decode_xor(<<n::16, rest::bitstring>>) do
    {t, rest} = read_varint(rest)
    <<vb::64, rest::bitstring>> = rest
    first = {t, bits_float(vb)}

    if n == 1 do
      [first]
    else
      {delta, rest} = read_uvarint(rest)
      {vb2, l, tr, rest} = read_value(rest, vb, 0xFF, 0)
      st = %{t: t + delta, delta: delta, v: vb2, leading: l, trailing: tr}
      [first, {st.t, bits_float(vb2)} | read_more(rest, st, n - 2)]
    end
  end

  defp read_more(_rest, _st, 0), do: []

  defp read_more(rest, st, n) do
    {dod, rest} = read_dod(rest)
    delta = st.delta + dod
    t = st.t + delta
    {vb, l, tr, rest} = read_value(rest, st.v, st.leading, st.trailing)

    [
      {t, bits_float(vb)}
      | read_more(rest, %{t: t, delta: delta, v: vb, leading: l, trailing: tr}, n - 1)
    ]
  end

  defp read_dod(<<0::1, rest::bitstring>>), do: {0, rest}
  defp read_dod(<<0b10::2, x::signed-14, rest::bitstring>>), do: {fix(x, 14), rest}
  defp read_dod(<<0b110::3, x::signed-17, rest::bitstring>>), do: {fix(x, 17), rest}
  defp read_dod(<<0b1110::4, x::signed-20, rest::bitstring>>), do: {fix(x, 20), rest}
  defp read_dod(<<0b1111::4, x::signed-64, rest::bitstring>>), do: {x, rest}

  # chunkenc reads n bits unsigned and wraps above 2^(n-1); the bound itself stays positive
  defp fix(x, n), do: if(x == -(1 <<< (n - 1)), do: 1 <<< (n - 1), else: x)

  defp read_value(<<0::1, rest::bitstring>>, v, l, t), do: {v, l, t, rest}

  defp read_value(<<0b10::2, rest::bitstring>>, v, l, t) do
    sig = 64 - l - t
    <<x::size(^sig), rest::bitstring>> = rest
    {bxor(v, x <<< t), l, t, rest}
  end

  defp read_value(<<0b11::2, l::5, sig::6, rest::bitstring>>, v, _l, _t) do
    sig = if sig == 0, do: 64, else: sig
    t = 64 - l - sig
    <<x::size(^sig), rest::bitstring>> = rest
    {bxor(v, x <<< t), l, t, rest}
  end

  defp read_varint(bits) do
    {u, rest} = read_uvarint(bits)
    {if((u &&& 1) == 1, do: -((u >>> 1) + 1), else: u >>> 1), rest}
  end

  defp read_uvarint(bits), do: read_uvarint(bits, 0, 0)

  defp read_uvarint(<<more::1, b::7, rest::bitstring>>, shift, acc) do
    acc = acc ||| b <<< shift
    if more == 1, do: read_uvarint(rest, shift + 7, acc), else: {acc, rest}
  end

  defp float_bits(:nan), do: @nan_bits
  defp float_bits(:inf), do: @inf_bits
  defp float_bits(:ninf), do: @ninf_bits

  defp float_bits(f) do
    <<b::64>> = <<f * 1.0::float-64>>
    b
  end

  defp bits_float(@inf_bits), do: :inf
  defp bits_float(@ninf_bits), do: :ninf
  defp bits_float(b) when (b &&& 0x7FF0000000000000) == 0x7FF0000000000000, do: :nan

  defp bits_float(b) do
    <<f::float-64>> = <<b::64>>
    f
  end

  defp float_of(<<b::little-64>>), do: bits_float(b)

  # ---- protobuf wire format ----

  defp fields(bin) do
    {:ok, fields_loop(bin, [])}
  catch
    {:bad, reason} -> {:error, reason}
  end

  defp fields_loop(<<>>, acc), do: Enum.reverse(acc)

  defp fields_loop(bin, acc) when is_binary(bin) do
    {key, rest} = uvarint!(bin)
    {value, rest} = wire(key &&& 7, rest)
    fields_loop(rest, [{key >>> 3, value} | acc])
  end

  defp fields_loop(_bin, _acc), do: throw({:bad, "malformed protobuf"})

  defp wire(0, bin), do: uvarint!(bin)
  defp wire(1, <<v::binary-8, rest::binary>>), do: {v, rest}
  defp wire(5, <<v::binary-4, rest::binary>>), do: {v, rest}

  defp wire(2, bin) do
    {len, rest} = uvarint!(bin)

    case rest do
      <<v::binary-size(^len), more::binary>> -> {v, more}
      _ -> throw({:bad, "truncated protobuf"})
    end
  end

  defp wire(_type, _bin), do: throw({:bad, "malformed protobuf"})

  defp uvarint!(bin), do: uvarint!(bin, 0, 0)

  defp uvarint!(<<1::1, b::7, rest::binary>>, shift, acc) when shift < 63,
    do: uvarint!(rest, shift + 7, acc ||| b <<< shift)

  defp uvarint!(<<0::1, b::7, rest::binary>>, shift, acc), do: {acc ||| b <<< shift, rest}
  defp uvarint!(_bin, _shift, _acc), do: throw({:bad, "malformed varint"})

  defp int64(n) when n >= 1 <<< 63, do: n - (1 <<< 64)
  defp int64(n), do: n

  defp uvarint(n) when n < 0x80, do: <<n>>
  defp uvarint(n), do: <<1::1, n &&& 0x7F::7, uvarint(n >>> 7)::binary>>

  # zigzag, as Go's binary.PutVarint
  defp varint(n) when n >= 0, do: uvarint(n <<< 1)
  defp varint(n), do: uvarint(bxor(n <<< 1, -1) &&& 0xFFFFFFFFFFFFFFFF)

  defp key(n, type), do: uvarint(n <<< 3 ||| type)
  defp vint(n, v) when v < 0, do: [key(n, 0), uvarint(v + (1 <<< 64))]
  defp vint(n, v), do: [key(n, 0), uvarint(v)]
  defp bytes(n, bin), do: [key(n, 2), uvarint(byte_size(bin)), bin]
  defp double(n, v), do: [key(n, 1), <<float_bits(v)::little-64>>]

  defp msg(n, iodata) do
    bin = IO.iodata_to_binary(iodata)
    [key(n, 2), uvarint(byte_size(bin)), bin]
  end

  # ---- CRC32C ----

  @doc "CRC32C (Castagnoli), as remote read's frames carry it."
  @spec crc32c(binary()) :: non_neg_integer()
  def crc32c(bin), do: bxor(crc(bin, 0xFFFFFFFF), 0xFFFFFFFF)

  defp crc(<<b, rest::binary>>, c),
    do: crc(rest, bxor(elem(@crc_table, bxor(c, b) &&& 0xFF), c >>> 8))

  defp crc(<<>>, c), do: c

  # ---- snappy (block format) ----

  @doc "Decompresses a snappy block (≤ 32 MiB uncompressed)."
  @spec snappy_decode(binary()) :: {:ok, binary()} | {:error, String.t()}
  def snappy_decode(bin) do
    {len, rest} = uvarint!(bin)
    if len > @max_body, do: throw({:bad, "the request is larger than 32 MiB"})
    out = snappy(rest, <<>>)
    if byte_size(out) == len, do: {:ok, out}, else: {:error, "corrupt snappy block"}
  catch
    {:bad, reason} -> {:error, reason}
  end

  defp snappy(<<>>, out), do: out

  defp snappy(<<len1::6, 0::2, rest::binary>>, out) when len1 < 60,
    do: literal(rest, len1 + 1, out)

  defp snappy(<<w::6, 0::2, rest::binary>>, out) do
    n = w - 59
    <<len1::little-size(^n * 8), rest::binary>> = rest
    literal(rest, len1 + 1, out)
  end

  defp snappy(<<hi::3, len4::3, 1::2, lo, rest::binary>>, out),
    do: snappy(rest, copy(out, hi <<< 8 ||| lo, len4 + 4))

  defp snappy(<<len1::6, 2::2, off::little-16, rest::binary>>, out),
    do: snappy(rest, copy(out, off, len1 + 1))

  defp snappy(<<len1::6, 3::2, off::little-32, rest::binary>>, out),
    do: snappy(rest, copy(out, off, len1 + 1))

  defp snappy(_bin, _out), do: throw({:bad, "corrupt snappy block"})

  defp literal(bin, len, out) do
    case bin do
      <<lit::binary-size(^len), rest::binary>> -> snappy(rest, <<out::binary, lit::binary>>)
      _ -> throw({:bad, "corrupt snappy block"})
    end
  end

  defp copy(out, off, len) when off > 0 and off <= byte_size(out) do
    if byte_size(out) + len > @max_body, do: throw({:bad, "the request is larger than 32 MiB"})
    pattern = binary_part(out, byte_size(out) - off, off)
    piece = if off >= len, do: binary_part(pattern, 0, len), else: repeat(pattern, len)
    <<out::binary, piece::binary>>
  end

  defp copy(_out, _off, _len), do: throw({:bad, "corrupt snappy block"})

  defp repeat(pattern, len),
    do: pattern |> :binary.copy(div(len, byte_size(pattern)) + 1) |> binary_part(0, len)

  @doc "Compresses into a snappy block of literals (valid snappy; remote read answers are small)."
  @spec snappy_encode(binary()) :: binary()
  def snappy_encode(bin) do
    literals =
      for <<part::binary-size(65_536) <- bin>>, reduce: {[], 0} do
        {acc, n} -> {[acc, lit(part)], n + 1}
      end

    {acc, n} = literals
    tail = binary_part(bin, n * 65_536, byte_size(bin) - n * 65_536)
    IO.iodata_to_binary([uvarint(byte_size(bin)), acc, if(tail == "", do: [], else: lit(tail))])
  end

  defp lit(part) do
    n = byte_size(part) - 1

    head =
      cond do
        n < 60 -> <<n::6, 0::2>>
        n < 256 -> <<60::6, 0::2, n>>
        true -> <<61::6, 0::2, n::little-16>>
      end

    [head, part]
  end
end
