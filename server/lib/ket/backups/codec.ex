defmodule Ket.Backups.Codec do
  @moduledoc """
  Streaming compression of `.ketbak` bodies (13 §5.6): `zstd` (OTP `:zstd`, levels 1–19, default 3, content
  checksum on; ultra levels 20–22 refused), `gzip` (`:zlib` with the gzip wrapper, 1–9, default 6) and `none`.

  Decompression is bounded: `:zstd.stream/2` hands back at most one output block per call with the unread input,
  and gzip uses `:zlib.safeInflate/2`, so a decompression bomb is fed to the consumer piece by piece instead of
  being expanded in memory. A corrupt stream throws `:corrupt`.
  """

  @type algo :: :zstd | :gzip | :none

  @doc "Validates `{algo, level}` (or `:none`) and fills the default level; returns `{algo, level}`."
  @spec normalize(term()) :: {:ok, {algo, non_neg_integer()}} | :error
  def normalize(:none), do: {:ok, {:none, 0}}
  def normalize({:none, 0}), do: {:ok, {:none, 0}}
  def normalize(:zstd), do: {:ok, {:zstd, 3}}
  def normalize(:gzip), do: {:ok, {:gzip, 6}}
  def normalize({:zstd, l}) when l in 1..19, do: {:ok, {:zstd, l}}
  def normalize({:gzip, l}) when l in 1..9, do: {:ok, {:gzip, l}}
  def normalize(_), do: :error

  @doc "Parses the CLI form `zstd:3`, `gzip`, `none`."
  @spec parse(String.t()) :: {:ok, {algo, non_neg_integer()}} | :error
  def parse(text) do
    case String.split(text, ":") do
      [a] when a in ~w(zstd gzip none) -> normalize(String.to_existing_atom(a))
      [a, l] when a in ~w(zstd gzip) -> parse_level(a, l)
      _ -> :error
    end
  end

  defp parse_level(a, l) do
    case Integer.parse(l) do
      {n, ""} -> normalize({String.to_existing_atom(a), n})
      _ -> :error
    end
  end

  # --- compressing ----------------------------------------------------------------------------------------------

  @doc "A compressor for `{algo, level}`."
  @spec compressor({algo, non_neg_integer()}) :: term()
  def compressor({:none, _}), do: :none

  def compressor({:zstd, level}) do
    {:ok, ctx} = :zstd.context(:compress, %{compressionLevel: level, checksumFlag: true})
    {:zstd, ctx}
  end

  def compressor({:gzip, level}) do
    z = :zlib.open()
    :ok = :zlib.deflateInit(z, level, :deflated, 31, 8, :default)
    {:gzip, z}
  end

  @doc "Compresses a piece; returns the output produced so far."
  @spec compress(term(), iodata()) :: iodata()
  def compress(:none, data), do: data

  def compress({:zstd, ctx}, data) do
    case :zstd.stream(ctx, data) do
      {:continue, out} -> out
      {:continue, rest, out} -> [out | compress({:zstd, ctx}, rest)]
    end
  end

  def compress({:gzip, z}, data), do: :zlib.deflate(z, data)

  @doc "Ends the stream; returns the remaining output and releases the context."
  @spec finish(term()) :: iodata()
  def finish(:none), do: []

  def finish({:zstd, ctx}) do
    {:done, out} = :zstd.finish(ctx, <<>>)
    :zstd.close(ctx)
    out
  end

  def finish({:gzip, z}) do
    out = :zlib.deflate(z, [], :finish)
    :zlib.deflateEnd(z)
    :zlib.close(z)
    out
  end

  # --- decompressing --------------------------------------------------------------------------------------------

  @doc "A decompressor for `algo`."
  @spec decompressor(algo) :: term()
  def decompressor(:none), do: :none

  def decompressor(:zstd) do
    {:ok, ctx} = :zstd.context(:decompress)
    {:zstd, ctx}
  end

  def decompressor(:gzip) do
    z = :zlib.open()
    :ok = :zlib.inflateInit(z, 31)
    {:gzip, z}
  end

  @doc "Feeds compressed bytes; calls `emit.(piece, acc)` for each bounded output piece."
  @spec decompress(term(), binary(), term(), (binary(), term() -> term())) :: {term(), term()}
  def decompress(:none, data, acc, emit), do: {:none, emit.(data, acc)}

  def decompress({:zstd, ctx} = d, data, acc, emit) do
    case nif(fn -> :zstd.stream(ctx, data) end) do
      {:continue, out} -> {d, emit_io(out, acc, emit)}
      {:continue, rest, out} -> decompress(d, rest, emit_io(out, acc, emit), emit)
    end
  end

  def decompress({:gzip, z} = d, data, acc, emit), do: {d, inflate(z, data, acc, emit)}

  # `finished` means the queued input is used up (not the end of the gzip stream, which inflateEnd checks)
  defp inflate(z, data, acc, emit) do
    case nif(fn -> :zlib.safeInflate(z, data) end) do
      {:continue, out} -> inflate(z, [], emit_io(out, acc, emit), emit)
      {:finished, out} -> emit_io(out, acc, emit)
    end
  end

  # only the library call is guarded: errors raised by `emit` (the consumer) pass through unchanged
  defp nif(fun) do
    fun.()
  catch
    :error, _ -> throw(:corrupt)
  end

  defp emit_io(out, acc, emit) do
    case IO.iodata_to_binary(out) do
      "" -> acc
      bin -> emit.(bin, acc)
    end
  end

  @doc "Ends decompression; a gzip stream without its end (truncated) throws `:corrupt`."
  @spec decompress_end(term()) :: :ok
  def decompress_end(:none), do: :ok

  def decompress_end({:zstd, ctx}) do
    :zstd.close(ctx)
    :ok
  end

  def decompress_end({:gzip, z}) do
    nif(fn -> :zlib.inflateEnd(z) end)
    :ok
  after
    :zlib.close(z)
  end
end
