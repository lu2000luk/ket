defmodule Ket.Ingest.Decompress do
  @moduledoc "Bounded `Content-Encoding` decoding for JSON bodies: output past `limit` is `payload_too_large`."

  @spec run(String.t() | nil, binary(), pos_integer()) ::
          {:ok, binary()} | {:error, :payload_too_large | :invalid_frame | :unsupported_codec}
  def run(enc, data, limit) when enc in [nil, "", "identity"],
    do: if(byte_size(data) > limit, do: {:error, :payload_too_large}, else: {:ok, data})

  def run(enc, data, limit) when enc in ["gzip", "x-gzip"], do: inflate(data, limit, 31)
  def run("deflate", data, limit), do: inflate(data, limit, 15)
  def run("zstd", data, limit), do: unzstd(data, limit)
  def run(_, _, _), do: {:error, :unsupported_codec}

  defp inflate(data, limit, window) do
    z = :zlib.open()

    try do
      :ok = :zlib.inflateInit(z, window)
      inflate_loop(z, :zlib.safeInflate(z, data), [], 0, limit)
    catch
      :error, _ -> {:error, :invalid_frame}
    after
      :zlib.close(z)
    end
  end

  defp inflate_loop(z, {status, out}, acc, size, limit) do
    size = size + IO.iodata_length(out)

    cond do
      size > limit -> {:error, :payload_too_large}
      status == :continue -> inflate_loop(z, :zlib.safeInflate(z, []), [acc | out], size, limit)
      true -> {:ok, IO.iodata_to_binary([acc | out])}
    end
  end

  defp unzstd(data, limit) do
    {:ok, ctx} = :zstd.context(:decompress, %{windowLogMax: 22})

    try do
      unzstd_loop(ctx, :zstd.stream(ctx, data), [], 0, limit)
    catch
      :error, _ -> {:error, :invalid_frame}
    after
      :zstd.close(ctx)
    end
  end

  defp unzstd_loop(ctx, result, acc, size, limit) do
    {rest, out} =
      case result do
        {:continue, rest, out} -> {rest, out}
        {:continue, out} -> {[], out}
      end

    out_size = IO.iodata_length(out)
    size = size + out_size
    acc = [acc | out]

    cond do
      size > limit -> {:error, :payload_too_large}
      out_size == 0 and IO.iodata_length(rest) == 0 -> {:ok, IO.iodata_to_binary(acc)}
      true -> unzstd_loop(ctx, :zstd.stream(ctx, rest), acc, size, limit)
    end
  end
end
