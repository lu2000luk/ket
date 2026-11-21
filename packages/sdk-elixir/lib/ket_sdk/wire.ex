defmodule KetSdk.Wire do
  @moduledoc """
  KPK v1 encoder (`packages/wire/SPEC.md`), the canonical encoding of `packages/wire/SDK_SPEC.md` §3: the body it
  writes is byte-identical to the golden vectors in `packages/wire/vectors`.

  An event is a map with atom keys in the JSON batch field names (02 §5.2): `:event`, `:ts` (epoch ms),
  `:uuid`, `:anonymous_id`, `:app_user_id`, `:session_id`, `:context`, `:consent`, `:properties`, `:set`,
  `:set_once`, `:unset`, `:groups`. Objects are maps or, to fix the key order, non-empty lists of `{key, value}`
  pairs (keyword lists included); `[]` is an empty array, `%{}` an empty object. Values follow `JSON.stringify`
  semantics (§3.2): `nil` is null, `DateTime` a timestamp, other atoms and `String.Chars` structs strings.
  """
  import Bitwise

  alias KetSdk.JSON

  @t_null 0x00
  @t_false 0x01
  @t_true 0x02
  @t_int 0x03
  @t_float 0x04
  @t_str 0x05
  @t_inline 0x06
  @t_array 0x07
  @t_object 0x08
  @t_ts 0x09
  @t_uuid 0x0A
  @t_bool 0x10

  @max_fields 64
  @max_schemas 64
  @max_depth 8
  @inline_over 256
  @max_body 4 * 1024 * 1024
  @i64_min -0x8000000000000000
  @i64_max 0x7FFFFFFFFFFFFFFF
  @uuid_re ~r/\A[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}\z/
  @ts_re ~r/\A[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}\.[0-9]{3}Z\z/

  @codecs %{none: 0, deflate_raw: 1, gzip: 2, zstd: 3}

  @type codec :: :none | :deflate_raw | :gzip | :zstd
  @type batch :: %{
          required(:events) => [map()],
          optional(:identity) => [%{app_user_id: String.t(), token: String.t()}],
          optional(:sdk_stats) => map() | keyword() | nil
        }
  @type report :: %{dropped_values: non_neg_integer(), strings: non_neg_integer()}

  @doc """
  The canonical uncompressed body (SPEC.md §4). Raises `ArgumentError` only for a malformed event (`ts` not a
  non-negative integer, a bad uuid or consent, an int outside i64); a value it cannot represent (a pid, a tuple…)
  is left out and counted in `report.dropped_values`. `report.strings` is the STRINGS count (65,536 at most per
  batch, SDK_SPEC.md §2).
  """
  @spec encode_body(batch()) :: {binary(), report()}
  def encode_body(%{events: events} = batch) do
    for %{ts: ts} <- events,
        not (is_integer(ts) and ts >= 0),
        do: raise(ArgumentError, "KPK: bad ts")

    base = events |> Enum.map(& &1.ts) |> Enum.min(fn -> 0 end)
    t = {%{}, 0, []}
    st = %{s: t, u: t, c: t, sc: t, base: base, dropped: 0}

    {evs, st} = Enum.map_reduce(events, st, &event/2)

    {stats, st} =
      case batch[:sdk_stats] do
        nil -> {nil, st}
        s -> opt_map(st, s)
      end

    {ids, st} =
      Enum.map_reduce(batch[:identity] || [], st, fn %{app_user_id: uid, token: tok}, st ->
        {i, st} = str(st, uid)
        tok = wf(tok)
        {[uv(i), uv(byte_size(tok)), tok], st}
      end)

    {_, ns, strs} = st.s
    {_, nu, uuids} = st.u
    {_, nc, ctxs} = st.c
    {_, nsc, schemas} = st.sc

    body = [
      <<base::little-64>>,
      section(0x01, [uv(ns) | strs |> Enum.reverse() |> Enum.map(&[uv(byte_size(&1)), &1])]),
      if(nu > 0,
        do: section(0x02, [uv(nu) | uuids |> Enum.reverse() |> Enum.map(&uuid_bytes/1)]),
        else: []
      ),
      if(nc > 0, do: section(0x03, [uv(nc) | Enum.reverse(ctxs)]), else: []),
      section(0x04, [uv(nsc) | Enum.reverse(schemas)]),
      section(0x05, [uv(length(events)) | evs]),
      if(stats, do: section(0x80, stats), else: []),
      if(ids != [], do: section(0x81, [uv(length(ids)) | ids]), else: [])
    ]

    {IO.iodata_to_binary(body), %{dropped_values: st.dropped, strings: ns}}
  end

  @doc """
  The frame (SPEC.md §3): the header plus the body (codec `:none`) or `opts[:data]`, the body compressed with
  `opts[:codec]`. Opts: `:batch_id` (UUIDv7, required), `:sent_at` (epoch ms), `:event_count` (1..1000, the
  number of events the body holds), `:codec`, `:data`, `:crc`, `:retry`.
  """
  @spec encode_frame(binary(), keyword()) :: binary()
  def encode_frame(body, opts) do
    count = Keyword.fetch!(opts, :event_count)
    codec = Map.fetch!(@codecs, opts[:codec] || :none)
    crc? = opts[:crc] == true
    if count not in 1..1000, do: raise(ArgumentError, "KPK: 1..1000 events")
    if byte_size(body) > @max_body, do: raise(ArgumentError, "KPK: body over 4 MiB")

    data =
      if codec == 0,
        do: body,
        else: opts[:data] || raise(ArgumentError, "KPK: codec without data")

    flags = if(crc?, do: 2, else: 0) ||| if(opts[:retry], do: 4, else: 0)

    IO.iodata_to_binary([
      <<"KPK", 1, codec, flags, count::little-16>>,
      uuid_bytes(Keyword.fetch!(opts, :batch_id)),
      <<Keyword.get(opts, :sent_at, 0)::little-64, byte_size(body)::little-32>>,
      if(crc?, do: <<crc32c(body)::little-32>>, else: <<>>),
      data
    ])
  end

  @doc "A frame for a send attempt: new `sent_at_ms`, plus the `RETRY` flag when `retry?` (SPEC.md §8)."
  @spec stamp(binary(), non_neg_integer(), boolean()) :: binary()
  def stamp(<<head::binary-5, flags, mid::binary-18, _::64, rest::binary>>, sent_at, retry?) do
    flags = if retry?, do: flags ||| 4, else: flags
    <<head::binary, flags, mid::binary, sent_at::little-64, rest::binary>>
  end

  @doc "Compresses a body for codec `:deflate_raw` (RFC 1951), `:gzip` or `:zstd` (OTP's `:zstd`, OTP 28+)."
  @spec compress(binary(), :deflate_raw | :gzip | :zstd) :: binary()
  def compress(body, :gzip), do: :zlib.gzip(body)
  def compress(body, :zstd), do: body |> :zstd.compress() |> IO.iodata_to_binary()

  def compress(body, :deflate_raw) do
    z = :zlib.open()

    try do
      :ok = :zlib.deflateInit(z, :default, :deflated, -15, 8, :default)
      IO.iodata_to_binary(:zlib.deflate(z, body, :finish))
    after
      :zlib.close(z)
    end
  end

  @doc "True when this OTP has the `zstd` module (OTP 28+); otherwise the client sends deflate-raw."
  @spec zstd?() :: boolean()
  def zstd?, do: Code.ensure_loaded?(:zstd)

  @crc (for i <- 0..255 do
          Enum.reduce(1..8, i, fn _, c ->
            if (c &&& 1) == 1, do: bxor(c >>> 1, 0x82F63B78), else: c >>> 1
          end)
        end)
       |> List.to_tuple()

  @doc "CRC-32C (Castagnoli), as the `CRC` frame flag uses."
  @spec crc32c(binary()) :: non_neg_integer()
  def crc32c(data), do: data |> crc(0xFFFFFFFF) |> bxor(0xFFFFFFFF)

  defp crc(<<b, rest::binary>>, c), do: crc(rest, bxor(elem(@crc, bxor(c, b) &&& 255), c >>> 8))
  defp crc(<<>>, c), do: c

  @doc "A new random UUIDv7 for `ms` (epoch ms)."
  @spec uuidv7(non_neg_integer()) :: String.t()
  def uuidv7(ms) do
    <<_::48, _::4, a::4, b, _::2, c::6, rest::binary-7>> = :crypto.strong_rand_bytes(16)
    uuid_string(<<ms &&& 0xFFFFFFFFFFFF::48, 7::4, a::4, b, 2::2, c::6, rest::binary>>)
  end

  @doc "The uuid the server derives for the event at `index` of batch `batch_id` (SPEC.md §8)."
  @spec derive_uuid(non_neg_integer(), String.t(), non_neg_integer()) :: String.t()
  def derive_uuid(ts, batch_id, index) do
    <<_::48, b6, b7, b8, x::56>> = uuid_bytes(batch_id)

    uuid_string(
      <<ts &&& 0xFFFFFFFFFFFF::48, 0x70 ||| (b6 &&& 0x0F), b7, 0x80 ||| (b8 &&& 0x3F),
        bxor(x, index)::56>>
    )
  end

  @doc "The 16 bytes of a uuid string (any case); raises `ArgumentError` for anything else."
  @spec uuid_bytes(String.t()) :: binary()
  def uuid_bytes(s) do
    if not uuid?(s), do: raise(ArgumentError, "KPK: not a uuid: #{inspect(s)}")
    s |> String.downcase() |> String.replace("-", "") |> Base.decode16!(case: :lower)
  end

  @doc false
  def uuid?(s), do: is_binary(s) and String.downcase(s) =~ @uuid_re

  @doc false
  def uuid_string(<<a::binary-4, b::binary-2, c::binary-2, d::binary-2, e::binary-6>>),
    do: Enum.map_join([a, b, c, d, e], "-", &Base.encode16(&1, case: :lower))

  @doc "A well-formed UTF-8 string: invalid sequences become U+FFFD (SDK_SPEC.md §3.2)."
  @spec wf(binary()) :: binary()
  def wf(s), do: if(String.valid?(s), do: s, else: String.replace_invalid(s))

  # --- events, interning in the §3.1 order ---

  defp event(e, st) do
    name = wf(e.event)
    {props, st} = if e[:properties], do: entries(e.properties, 0, st), else: {[], st}
    {fields, extra} = split(props)
    sk = {name, Enum.map(fields, fn {k, n} -> {k, ftype(n)} end)}
    {m, nsc, _} = st.sc

    {fields, extra, sk} =
      if not is_map_key(m, sk) and nsc >= @max_schemas,
        do: {[], props, {name, []}},
        else: {fields, extra, sk}

    {schema, st} = schema(st, sk)
    uuid = e[:uuid]
    consent = e[:consent] || 0
    if consent not in 0..0xFFFF, do: raise(ArgumentError, "KPK: bad consent")

    head =
      bit(uuid, 1) ||| if(extra != [], do: 2, else: 0) ||| bit(e[:set], 4) |||
        bit(e[:set_once], 8) ||| bit(e[:unset], 16) ||| bit(e[:groups], 32)

    {anon, st} = opt_str(st, e[:anonymous_id])
    {app, st} = opt_str(st, e[:app_user_id])
    {ses, st} = opt_uuid(st, e[:session_id])
    {ctx, st} = context(st, e[:context])
    {uid, st} = if uuid, do: idx(uuid(st, uuid)), else: {[], st}
    nf = length(fields)
    presence = if nf > 0, do: for(i <- 0..(nf - 1)//8, do: (1 <<< min(nf - i, 8)) - 1), else: []

    {vals, st} =
      Enum.map_reduce(fields, st, fn {_, {_, v} = n}, st -> payload({ftype(n), v}, 0, st) end)

    {xb, st} = if extra != [], do: map_enc(extra, 0, st), else: {[], st}
    {setb, st} = opt_map(st, e[:set])
    {onceb, st} = opt_map(st, e[:set_once])
    {unset, st} = keys(st, e[:unset])
    {groups, st} = groups(st, e[:groups])

    {[<<head>>, uv(schema), uv(e.ts - st.base), anon, app, ses, ctx, <<consent::little-16>>, uid] ++
       [presence, vals, xb, setb, onceb, unset, groups], st}
  end

  defp bit(nil, _), do: 0
  defp bit(_, b), do: b

  # the first 64 non-null entries are schema fields; null entries and the rest go to `extra` (§3.3)
  defp split(props) do
    {f, x, _} =
      Enum.reduce(props, {[], [], 0}, fn {_, {tag, _}} = p, {f, x, n} ->
        if tag != @t_null and n < @max_fields, do: {[p | f], x, n + 1}, else: {f, [p | x], n}
      end)

    {Enum.reverse(f), Enum.reverse(x)}
  end

  defp ftype({t, _}) when t in [@t_true, @t_false], do: @t_bool
  defp ftype({t, _}), do: t

  defp schema(st, {name, fields} = sk) do
    {m, _, _} = st.sc

    case m do
      %{^sk => i} ->
        {i, st}

      _ ->
        {ni, st} = str(st, name)

        {fs, st} =
          Enum.map_reduce(fields, st, fn {k, t}, st ->
            {ki, st} = str(st, k)
            {[uv(ki), t], st}
          end)

        bytes = IO.iodata_to_binary([uv(ni), uv(length(fields)), fs])
        {m, n, l} = st.sc
        {n, %{st | sc: {Map.put(m, sk, n), n + 1, [bytes | l]}}}
    end
  end

  defp context(st, nil), do: {<<0>>, st}

  defp context(st, ctx) do
    {c, st} = opt_map(st, ctx)
    {i, st} = intern(st, :c, IO.iodata_to_binary(c))
    {uv(i + 1), st}
  end

  defp keys(st, nil), do: {[], st}

  defp keys(st, ks) do
    {l, st} = Enum.map_reduce(ks, st, &idx(str(&2, &1)))
    {[uv(length(ks)) | l], st}
  end

  defp groups(st, nil), do: {[], st}

  defp groups(st, gs) do
    gs = Enum.to_list(gs)

    {l, st} =
      Enum.map_reduce(gs, st, fn {t, k}, st ->
        {a, st} = idx(str(st, t))
        {b, st} = idx(str(st, k))
        {[a, b], st}
      end)

    {[uv(length(gs)) | l], st}
  end

  defp opt_str(st, nil), do: {uv(0), st}
  defp opt_str(st, s), do: plus1(str(st, s))

  defp opt_uuid(st, nil), do: {uv(0), st}
  defp opt_uuid(st, s), do: plus1(uuid(st, s))

  defp opt_map(st, nil), do: {[], st}

  defp opt_map(st, m) do
    {es, st} = entries(m, 0, st)
    map_enc(es, 0, st)
  end

  defp idx({i, st}), do: {uv(i), st}
  defp plus1({i, st}), do: {uv(i + 1), st}

  # --- tables ---

  defp str(st, s), do: intern(st, :s, s |> key() |> wf())
  defp uuid(st, s), do: intern(st, :u, String.downcase(s))

  defp intern(st, t, k) do
    {m, n, l} = Map.fetch!(st, t)

    case m do
      %{^k => i} -> {i, st}
      _ -> {n, Map.put(st, t, {Map.put(m, k, n), n + 1, [k | l]})}
    end
  end

  defp key(k) when is_binary(k), do: k
  defp key(k), do: to_string(k)

  defp section(type, payload), do: [type, uv(IO.iodata_length(payload)), payload]

  # --- values (§3.2) ---

  defp entries(obj, depth, st) do
    {es, _, st} =
      Enum.reduce(Enum.to_list(obj), {[], %{}, st}, fn {k, v}, {es, seen, st} ->
        k = k |> key() |> wf()

        if is_map_key(seen, k) do
          {es, seen, st}
        else
          case norm(v, depth) do
            :drop -> {es, seen, %{st | dropped: st.dropped + 1}}
            n -> {[{k, n} | es], Map.put(seen, k, true), st}
          end
        end
      end)

    {Enum.reverse(es), st}
  end

  defp map_enc(es, depth, st) do
    {body, st} =
      Enum.map_reduce(es, st, fn {k, {tag, _} = n}, st ->
        {ki, st} = str(st, k)
        {p, st} = payload(n, depth, st)
        {[uv(ki), tag, p], st}
      end)

    {[uv(length(es)) | body], st}
  end

  defp norm(nil, _), do: {@t_null, nil}
  defp norm(true, _), do: {@t_true, true}
  defp norm(false, _), do: {@t_false, false}
  defp norm(n, _) when is_integer(n), do: {@t_int, n}

  # JSON.stringify(-0) is 0
  defp norm(f, _) when is_float(f) do
    if <<f::float>> == <<0x8000000000000000::64>>, do: {@t_int, 0}, else: {@t_float, f}
  end

  defp norm(s, _) when is_binary(s), do: string(wf(s))
  defp norm(a, d) when is_atom(a), do: norm(Atom.to_string(a), d)
  defp norm(%DateTime{} = t, _), do: {@t_ts, DateTime.to_unix(t, :millisecond)}

  defp norm(%_{} = s, d),
    do: if(String.Chars.impl_for(s), do: norm(to_string(s), d), else: :drop)

  defp norm(m, d) when is_map(m), do: container(m, d, @t_object)

  defp norm(l, d) when is_list(l),
    do: container(l, d, if(JSON.kv?(l), do: @t_object, else: @t_array))

  defp norm(_, _), do: :drop

  # depth 8 or deeper: the subtree's JSON text, as a string
  defp container(v, d, _) when d >= @max_depth do
    case JSON.encode(v) do
      {:ok, text} -> norm(text, d)
      :error -> :drop
    end
  end

  defp container(v, _, tag), do: {tag, v}

  defp string(w) do
    ms = if byte_size(w) == 24 and w =~ @ts_re, do: ts_ms(w)

    cond do
      byte_size(w) == 36 and w =~ @uuid_re -> {@t_uuid, w}
      ms != nil -> {@t_ts, ms}
      byte_size(w) > @inline_over -> {@t_inline, w}
      true -> {@t_str, w}
    end
  end

  # a real date: re-formatting its time gives the same string
  defp ts_ms(w) do
    with {:ok, dt, 0} <- DateTime.from_iso8601(w),
         ^w <- DateTime.to_iso8601(dt),
         do: DateTime.to_unix(dt, :millisecond),
         else: (_ -> nil)
  end

  defp payload({@t_int, n}, _, st), do: {sv(n), st}
  defp payload({@t_float, f}, _, st), do: {<<f::float-little-64>>, st}
  defp payload({@t_str, s}, _, st), do: idx(str(st, s))
  defp payload({@t_inline, s}, _, st), do: {[uv(byte_size(s)), s], st}
  defp payload({@t_ts, ms}, _, st), do: {sv(ms - st.base), st}
  defp payload({@t_uuid, u}, _, st), do: idx(uuid(st, u))
  defp payload({@t_bool, b}, _, st), do: {if(b, do: <<1>>, else: <<0>>), st}

  defp payload({@t_array, l}, d, st) do
    {items, st} =
      Enum.map_reduce(l, st, fn x, st ->
        case norm(x, d + 1) do
          :drop -> {{@t_null, nil}, %{st | dropped: st.dropped + 1}}
          n -> {n, st}
        end
      end)

    {body, st} =
      Enum.map_reduce(items, st, fn {tag, _} = n, st ->
        {p, st} = payload(n, d + 1, st)
        {[tag, p], st}
      end)

    {[uv(length(items)) | body], st}
  end

  defp payload({@t_object, o}, d, st) do
    {es, st} = entries(o, d + 1, st)
    map_enc(es, d + 1, st)
  end

  defp payload(_, _, st), do: {[], st}

  # --- varints (always minimal) ---

  @doc false
  def uv(n) when n < 128, do: <<n>>
  def uv(n), do: <<(n &&& 127) ||| 128, uv(n >>> 7)::binary>>

  defp sv(n) when n < @i64_min or n > @i64_max,
    do: raise(ArgumentError, "KPK int out of i64 range")

  defp sv(n) when n < 0, do: uv(-2 * n - 1)
  defp sv(n), do: uv(2 * n)
end
