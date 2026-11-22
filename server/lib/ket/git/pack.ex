defmodule Ket.Git.Pack do
  @moduledoc """
  Pack files (gitformat-pack, version 2 and 3): `read/2` indexes a received pack with OFS/REF deltas and thin-pack
  bases, `stream/2` writes a no-delta pack from stored deflated objects (03 §21.2: zero recompression).

  Limits (03 §21.5), each a `read/2` option: `max_objects` (100,000), `max_depth` delta chain (50),
  `max_object_bytes` per inflated object (64 MiB), `max_inflated_bytes` per pack (512 MiB, a decompression-bomb guard),
  `deadline` (monotonic ms). Resolved delta objects whose deflated form is over `spill_bytes` (1 MiB) are written to a
  file under `tmp_dir` while indexing (the caller removes the directory).

  Every failure is `{:error, reason}` with a short reason for `unpack <reason>`; malformed input never raises.
  """

  import Bitwise

  alias Ket.Git.Object

  @defaults [
    max_objects: 100_000,
    max_depth: 50,
    max_object_bytes: 64 * 1024 * 1024,
    max_inflated_bytes: 512 * 1024 * 1024,
    spill_bytes: 1024 * 1024,
    tmp_dir: nil,
    base: nil,
    deadline: nil
  ]

  @typedoc "An indexed object: `z` is the zlib stream as a binary or `{:file, path}`; `body` is nil for blobs."
  @type object :: %{
          sha: Object.sha(),
          type: Object.type(),
          size: non_neg_integer(),
          body: binary() | nil,
          z: binary() | {:file, String.t()}
        }

  @doc """
  Indexes `pack` (the whole pack, trailer included). `opts[:base]` is `fn sha -> {:ok, type, body} | :error end` for
  REF_DELTA bases outside the pack (thin packs). Returns the objects in pack order, duplicates dropped.
  """
  @spec read(binary(), keyword()) :: {:ok, [object()]} | {:error, String.t()}
  def read(pack, opts \\ []) do
    opts = Map.new(Keyword.merge(@defaults, opts))

    with {:ok, count} <- header(pack, opts),
         :ok <- trailer(pack) do
      {entries, inflated} = scan(pack, 12, count, opts, [], 0)
      {:ok, resolve(pack, entries, inflated, opts)}
    end
  catch
    {:pack, reason} -> {:error, reason}
  end

  defp header(<<"PACK", v::32, n::32, _::binary>>, opts) when v in [2, 3] do
    if n <= opts.max_objects,
      do: {:ok, n},
      else: {:error, "pack has #{n} objects, limit #{opts.max_objects}"}
  end

  defp header(<<"PACK", _::binary>>, _), do: {:error, "unsupported pack version"}
  defp header(_, _), do: {:error, "not a pack"}

  # the pack trailer is SHA-1 by the pack format
  # sobelow_skip ["Crypto.WeakHash"]
  defp trailer(pack) when byte_size(pack) >= 32 do
    body = binary_part(pack, 0, byte_size(pack) - 20)

    if :crypto.hash(:sha, body) == binary_part(pack, byte_size(pack), -20),
      do: :ok,
      else: {:error, "pack checksum mismatch"}
  end

  defp trailer(_), do: {:error, "truncated pack"}

  # -- pass 1: entry headers, inflate, ids of whole objects ---------------------------------------------------------

  defp scan(pack, pos, 0, _opts, acc, inflated) do
    if pos == byte_size(pack) - 20,
      do: {Enum.reverse(acc), inflated},
      else: throw({:pack, "trailing data after the last object"})
  end

  defp scan(pack, pos, left, opts, acc, inflated) do
    deadline!(opts)
    {code, size, p} = obj_header(pack, pos)

    if size > opts.max_object_bytes,
      do: throw({:pack, "object of #{size} bytes over the #{opts.max_object_bytes} limit"})

    {base, p} =
      case code do
        c when c in 1..4 -> {nil, p}
        6 -> ofs_base(pack, pos, p)
        7 -> ref_base(pack, p)
        _ -> throw({:pack, "bad object type #{code}"})
      end

    {data, zlen} = inflate(pack, p, size)
    inflated = inflated + size
    if inflated > opts.max_inflated_bytes, do: throw({:pack, "pack inflates past the limit"})
    entry = %{off: pos, base: base, zstart: p, zlen: zlen, depth: 0}

    entry =
      if base do
        Map.merge(entry, %{delta: data})
      else
        {:ok, type} = Object.type(code)
        %{entry | depth: 0} |> Map.merge(whole(type, data))
      end

    scan(pack, p + zlen, left - 1, opts, [entry | acc], inflated)
  end

  defp whole(type, data),
    do: %{
      type: type,
      size: byte_size(data),
      sha: Object.sha(type, data),
      body: if(type == :blob, do: nil, else: data)
    }

  defp obj_header(pack, pos) do
    case pack do
      <<_::binary-size(^pos), c, rest::binary>> ->
        size_varint(rest, c &&& 0x80, c >>> 4 &&& 7, c &&& 15, 4, pos + 1)

      _ ->
        throw({:pack, "truncated object header"})
    end
  end

  defp size_varint(_rest, 0, type, size, _shift, pos), do: {type, size, pos}

  defp size_varint(_rest, _more, _type, _size, shift, _pos) when shift > 60,
    do: throw({:pack, "bad object size"})

  defp size_varint(<<c, rest::binary>>, _more, type, size, shift, pos),
    do: size_varint(rest, c &&& 0x80, type, size ||| (c &&& 0x7F) <<< shift, shift + 7, pos + 1)

  defp size_varint(_, _, _, _, _, _), do: throw({:pack, "truncated object header"})

  defp ofs_base(pack, entry_pos, p) do
    {ofs, p} =
      case pack do
        <<_::binary-size(^p), c, rest::binary>> -> ofs_varint(rest, c, c &&& 0x7F, p + 1, 0)
        _ -> throw({:pack, "truncated delta offset"})
      end

    base = entry_pos - ofs
    if ofs == 0 or base < 12, do: throw({:pack, "bad delta base offset"})
    {{:ofs, base}, p}
  end

  defp ofs_varint(_rest, c, ofs, p, _n) when (c &&& 0x80) == 0, do: {ofs, p}
  defp ofs_varint(_rest, _c, _ofs, _p, n) when n > 8, do: throw({:pack, "bad delta base offset"})

  defp ofs_varint(<<c, rest::binary>>, _prev, ofs, p, n),
    do: ofs_varint(rest, c, (ofs + 1) <<< 7 ||| (c &&& 0x7F), p + 1, n + 1)

  defp ofs_varint(_, _, _, _, _), do: throw({:pack, "truncated delta offset"})

  defp ref_base(pack, p) do
    case pack do
      <<_::binary-size(^p), sha::binary-20, _::binary>> -> {{:ref, sha}, p + 20}
      _ -> throw({:pack, "truncated delta base id"})
    end
  end

  # Inflates the zlib stream at `start` and finds where it ends. OTP's zlib does not report the input it consumed, so
  # the end is the first adler32 trailer of the output after which the prefix inflates completely (a false match
  # inside the compressed data cannot: the deflate stream would be cut short).
  defp inflate(pack, start, size) do
    avail = byte_size(pack) - 20 - start
    if avail < 6, do: throw({:pack, "truncated object data"})
    rest = binary_part(pack, start, avail)
    data = bounded_inflate(rest, size)
    if byte_size(data) != size, do: throw({:pack, "object size mismatch"})
    {data, stream_end(rest, <<:erlang.adler32(data)::32>>, data, 2)}
  end

  defp bounded_inflate(input, size) do
    z = :zlib.open()

    try do
      :ok = :zlib.inflateInit(z)
      inflate_loop(z, :zlib.safeInflate(z, input), size, [], 0, 0)
    rescue
      ErlangError -> throw({:pack, "corrupt object data"})
    after
      :zlib.close(z)
    end
  end

  defp inflate_loop(_z, {:finished, out}, size, acc, n, _idle) do
    n = n + IO.iodata_length(out)
    if n > size, do: throw({:pack, "object size mismatch"})
    IO.iodata_to_binary([acc | out])
  end

  # all input is queued at once: two calls in a row without output mean the stream never ends
  defp inflate_loop(_z, {:continue, []}, _size, _acc, _n, 2),
    do: throw({:pack, "truncated object data"})

  defp inflate_loop(z, {:continue, out}, size, acc, n, idle) do
    m = IO.iodata_length(out)
    if n + m > size, do: throw({:pack, "object size mismatch"})
    idle = if m == 0, do: idle + 1, else: 0
    inflate_loop(z, :zlib.safeInflate(z, []), size, [acc | out], n + m, idle)
  end

  defp stream_end(rest, adler, data, from) do
    case :binary.match(rest, adler, scope: {from, byte_size(rest) - from}) do
      {at, 4} ->
        zlen = at + 4

        if complete?(binary_part(rest, 0, zlen), data),
          do: zlen,
          else: stream_end(rest, adler, data, at + 1)

      :nomatch ->
        throw({:pack, "corrupt object data"})
    end
  end

  # prefix is a prefix of a stream bounded_inflate/2 already inflated within the declared size (max_object_bytes)
  # sobelow_skip ["DOS.Decompression"]
  defp complete?(prefix, data) do
    :zlib.uncompress(prefix) == data
  rescue
    ErlangError -> false
  end

  # -- pass 2: deltas -----------------------------------------------------------------------------------------------

  defp resolve(pack, entries, inflated, opts) do
    by_off = for(e <- entries, not Map.has_key?(e, :delta), into: %{}, do: {e.off, e})
    by_sha = for({off, e} <- by_off, into: %{}, do: {e.sha, off})
    deltas = Enum.filter(entries, &Map.has_key?(&1, :delta))
    st = %{done: by_off, by_sha: by_sha, inflated: inflated}
    st = resolve_deltas(pack, deltas, st, opts)

    entries
    |> Enum.map(&Map.fetch!(st.done, &1.off))
    |> Enum.uniq_by(& &1.sha)
    |> Enum.map(&finish(pack, &1))
  end

  defp resolve_deltas(_pack, [], st, _opts), do: st

  defp resolve_deltas(pack, pending, st, opts) do
    {st, left} =
      Enum.reduce(pending, {st, []}, fn d, {st, left} ->
        case base_of(d.base, st, opts) do
          {:ok, base, st} -> {apply_entry(pack, d, base, st, opts), left}
          :later -> {st, [d | left]}
        end
      end)

    cond do
      left == [] -> st
      length(left) == length(pending) -> throw({:pack, "delta base missing"})
      true -> resolve_deltas(pack, Enum.reverse(left), st, opts)
    end
  end

  defp base_of({:ofs, off}, st, _opts) do
    case st.done do
      %{^off => base} -> {:ok, base, st}
      _ -> :later
    end
  end

  defp base_of({:ref, sha}, st, opts) do
    case st.by_sha do
      %{^sha => off} ->
        {:ok, Map.fetch!(st.done, off), st}

      _ ->
        case opts.base && opts.base.(sha) do
          {:ok, type, body} ->
            key = {:ext, sha}

            ext = %{
              off: key,
              sha: sha,
              type: type,
              size: byte_size(body),
              body: body,
              depth: 0,
              ext: true
            }

            {:ok, ext,
             %{st | done: Map.put(st.done, key, ext), by_sha: Map.put(st.by_sha, sha, key)}}

          _ ->
            :later
        end
    end
  end

  defp apply_entry(pack, d, base, st, opts) do
    deadline!(opts)
    depth = base.depth + 1
    if depth > opts.max_depth, do: throw({:pack, "delta chain deeper than #{opts.max_depth}"})

    data =
      case apply_delta(body_of(pack, base), d.delta, opts.max_object_bytes) do
        {:ok, data} -> data
        {:error, reason} -> throw({:pack, reason})
      end

    inflated = st.inflated + byte_size(data)
    if inflated > opts.max_inflated_bytes, do: throw({:pack, "pack inflates past the limit"})
    z = spill(:zlib.compress(data), opts)
    obj = Map.merge(%{off: d.off, depth: depth, z: z}, whole(base.type, data))

    %{
      st
      | done: Map.put(st.done, d.off, obj),
        by_sha: Map.put_new(st.by_sha, obj.sha, d.off),
        inflated: inflated
    }
  end

  # path is a random name under the caller's private temp dir
  # sobelow_skip ["Traversal.FileModule"]
  defp spill(z, %{tmp_dir: dir, spill_bytes: max}) when is_binary(dir) and byte_size(z) > max do
    path = Path.join(dir, Base.encode16(:crypto.strong_rand_bytes(8), case: :lower))
    File.write!(path, z)
    {:file, path}
  end

  defp spill(z, _opts), do: z

  # the streams were inflated within max_object_bytes while indexing, or deflated by Ket; spill files are ours
  defp body_of(_pack, %{body: body}) when is_binary(body), do: body
  # sobelow_skip ["DOS.Decompression", "Traversal.FileModule"]
  defp body_of(_pack, %{z: {:file, path}}), do: :zlib.uncompress(File.read!(path))
  # sobelow_skip ["DOS.Decompression"]
  defp body_of(_pack, %{z: z}) when is_binary(z), do: :zlib.uncompress(z)
  # sobelow_skip ["DOS.Decompression"]
  defp body_of(pack, %{zstart: s, zlen: n}), do: :zlib.uncompress(binary_part(pack, s, n))

  defp finish(pack, o) do
    z = Map.get_lazy(o, :z, fn -> binary_part(pack, o.zstart, o.zlen) end)
    %{sha: o.sha, type: o.type, size: o.size, body: o.body, z: z}
  end

  defp deadline!(%{deadline: nil}), do: :ok

  defp deadline!(%{deadline: d}) do
    if System.monotonic_time(:millisecond) > d, do: throw({:pack, "push took too long"})
    :ok
  end

  # -- delta format -------------------------------------------------------------------------------------------------

  @doc "Applies a git delta to `base`; the result is at most `max` bytes."
  @spec apply_delta(binary(), binary(), non_neg_integer()) ::
          {:ok, binary()} | {:error, String.t()}
  def apply_delta(base, delta, max \\ 64 * 1024 * 1024) do
    with {:ok, src, rest} <- varint(delta, 0, 0),
         {:ok, dst, rest} <- varint(rest, 0, 0),
         true <- src == byte_size(base) || {:error, "delta base size mismatch"},
         true <- dst <= max || {:error, "delta result over the size limit"},
         {:ok, out} <- instructions(rest, base, dst, [], 0) do
      {:ok, IO.iodata_to_binary(out)}
    end
  end

  defp varint(_bin, _acc, shift) when shift > 56, do: {:error, "bad delta header"}

  defp varint(<<1::1, b::7, rest::binary>>, acc, shift),
    do: varint(rest, acc ||| b <<< shift, shift + 7)

  defp varint(<<0::1, b::7, rest::binary>>, acc, shift), do: {:ok, acc ||| b <<< shift, rest}
  defp varint(_, _, _), do: {:error, "bad delta header"}

  defp instructions(<<>>, _base, dst, acc, n) do
    if n == dst, do: {:ok, acc}, else: {:error, "delta result size mismatch"}
  end

  defp instructions(<<1::1, flags::7, rest::binary>>, base, dst, acc, n) do
    with {:ok, off, rest} <- le_bytes(rest, flags &&& 0x0F, 4),
         {:ok, size, rest} <- le_bytes(rest, flags >>> 4, 3) do
      size = if size == 0, do: 0x10000, else: size

      cond do
        off + size > byte_size(base) -> {:error, "delta copies past the base"}
        n + size > dst -> {:error, "delta result size mismatch"}
        true -> instructions(rest, base, dst, [acc | binary_part(base, off, size)], n + size)
      end
    end
  end

  defp instructions(<<0, _::binary>>, _base, _dst, _acc, _n),
    do: {:error, "reserved delta opcode"}

  defp instructions(<<0::1, len::7, rest::binary>>, base, dst, acc, n) do
    cond do
      byte_size(rest) < len ->
        {:error, "truncated delta"}

      n + len > dst ->
        {:error, "delta result size mismatch"}

      true ->
        instructions(
          binary_part(rest, len, byte_size(rest) - len),
          base,
          dst,
          [acc | binary_part(rest, 0, len)],
          n + len
        )
    end
  end

  # little-endian bytes present per bit of `mask` (bit i = byte i of the value)
  defp le_bytes(bin, mask, count), do: le_bytes(bin, mask, count, 0, 0)
  defp le_bytes(bin, _mask, count, i, acc) when i == count, do: {:ok, acc, bin}

  defp le_bytes(bin, mask, count, i, acc) do
    if (mask >>> i &&& 1) == 1 do
      case bin do
        <<b, rest::binary>> -> le_bytes(rest, mask, count, i + 1, acc ||| b <<< (8 * i))
        _ -> {:error, "truncated delta"}
      end
    else
      le_bytes(bin, mask, count, i + 1, acc)
    end
  end

  # -- writing ------------------------------------------------------------------------------------------------------

  @doc "The pack entry header of a whole object."
  @spec entry_header(Object.type(), non_neg_integer()) :: binary()
  def entry_header(type, size) do
    first = Object.code(type) <<< 4 ||| (size &&& 0x0F)
    rest = size >>> 4
    if rest == 0, do: <<first>>, else: <<first ||| 0x80>> <> size_bytes(rest)
  end

  defp size_bytes(n) when n < 0x80, do: <<n>>
  defp size_bytes(n), do: <<(n &&& 0x7F) ||| 0x80>> <> size_bytes(n >>> 7)

  @doc """
  A no-delta pack of `count` objects as a stream of iodata: `entries` yields `{type, size, zlib_stream}` (the stored
  deflated bytes, written as they are); the trailer SHA-1 is computed on the way.
  """
  @spec stream(Enumerable.t(), non_neg_integer()) :: Enumerable.t()
  # the pack trailer is SHA-1 by the pack format
  # sobelow_skip ["Crypto.WeakHash"]
  def stream(entries, count) do
    [[<<"PACK", 2::32, count::32>>]]
    |> Stream.concat(Stream.map(entries, fn {type, size, z} -> [entry_header(type, size), z] end))
    |> Stream.concat([:trailer])
    |> Stream.transform(:crypto.hash_init(:sha), fn
      :trailer, h -> {[:crypto.hash_final(h)], h}
      data, h -> {[data], :crypto.hash_update(h, data)}
    end)
  end
end
