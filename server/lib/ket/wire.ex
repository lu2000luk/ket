defmodule Ket.Wire do
  @moduledoc """
  KPK packed format codec: framing/decompression in Elixir, row decoding in the `ket_wire` Rust NIF.

  The frame layout is 02 §4.3; the body and event record are decoded by `Ket.Wire.Native`.
  """
  use Boundary, deps: [], exports: [Batch]

  import Bitwise

  alias Ket.Wire.{Batch, Native}

  @max_events 1000
  @max_body 4 * 1024 * 1024
  # 02 §4.14: below both, a decode stays well under the 1 ms NIF budget on a normal scheduler.
  @normal_max_events 200
  @normal_max_body 256 * 1024

  @flag_dict 0x01
  @flag_crc 0x02
  @flag_retry 0x04
  @flag_reserved 0xF8

  @type error ::
          :invalid_frame
          | :unsupported_wire_version
          | :unsupported_codec
          | :unsupported_dict
          | :batch_too_large
          | :body_too_large
          | :unsupported_section
          | :unsupported_value

  @typedoc "The frame header (02 §4.3); `data` is the still-compressed body."
  @type header :: %{
          codec: non_neg_integer(),
          event_count: pos_integer(),
          batch_id: <<_::128>>,
          sent_at: non_neg_integer(),
          body_len: non_neg_integer(),
          crc32c: non_neg_integer() | nil,
          retry: boolean(),
          data: binary()
        }

  @doc """
  Parses and checks the frame header without decompressing, so the edge can dedup on `batch_id`
  and rate-limit first (02 §4.3).
  """
  @spec header(binary()) :: {:ok, header()} | {:error, error()}
  def header(
        <<"KPK", 1, codec, flags, count::little-16, batch_id::binary-16, sent_at::little-64,
          body_len::little-32, rest::binary>>
      ) do
    with :ok <- check_flags(flags),
         {:ok, crc, data} <- split_crc(flags, rest),
         :ok <- check_sizes(count, body_len) do
      {:ok,
       %{
         codec: codec,
         event_count: count,
         batch_id: batch_id,
         sent_at: sent_at,
         body_len: body_len,
         crc32c: crc,
         retry: (flags &&& @flag_retry) != 0,
         data: data
       }}
    end
  end

  def header(<<"KPK", version, _::binary>>) when version != 1,
    do: {:error, :unsupported_wire_version}

  def header(_), do: {:error, :invalid_frame}

  @doc "Decodes a whole KPK frame (header plus possibly compressed body)."
  @spec decode(binary()) :: {:ok, Batch.t()} | {:error, error()}
  def decode(frame) do
    with {:ok, h} <- header(frame),
         {:ok, body} <- decompress(h.codec, h.data, h.body_len) do
      decode_body(body, h)
    end
  end

  @doc "Whether a batch this size is decoded on a dirty CPU scheduler (02 §4.14)."
  @spec dirty?(non_neg_integer(), non_neg_integer()) :: boolean()
  def dirty?(event_count, body_len),
    do: event_count > @normal_max_events or body_len > @normal_max_body

  defp check_flags(flags) when (flags &&& @flag_reserved) != 0, do: {:error, :invalid_frame}
  # No dictionaries are advertised in /i/v1/capabilities yet.
  defp check_flags(flags) when (flags &&& @flag_dict) != 0, do: {:error, :unsupported_dict}
  defp check_flags(_), do: :ok

  defp split_crc(flags, <<crc::little-32, data::binary>>) when (flags &&& @flag_crc) != 0,
    do: {:ok, crc, data}

  defp split_crc(flags, _) when (flags &&& @flag_crc) != 0, do: {:error, :invalid_frame}
  defp split_crc(_, data), do: {:ok, nil, data}

  defp check_sizes(0, _), do: {:error, :invalid_frame}
  defp check_sizes(count, _) when count > @max_events, do: {:error, :batch_too_large}
  defp check_sizes(_, len) when len > @max_body, do: {:error, :body_too_large}
  defp check_sizes(_, _), do: :ok

  # The NIF checks the CRC-32C, so a 4 MiB checksum runs on the dirty scheduler with the decode.
  defp decode_body(body, %{event_count: count} = h) do
    result =
      if dirty?(count, byte_size(body)),
        do: Native.decode_dirty(body, h.batch_id, h.crc32c),
        else: Native.decode(body, h.batch_id, h.crc32c)

    case result do
      {:ok, base_ts, ^count, contexts, events, warnings, identity, sdk_stats} ->
        {:ok,
         %Batch{
           batch_id: h.batch_id,
           sent_at: h.sent_at,
           retry: h.retry,
           base_ts: base_ts,
           contexts: contexts,
           events: events,
           warnings: warnings,
           identity: identity,
           sdk_stats: sdk_stats && :json.decode(sdk_stats)
         }}

      {:ok, _, _, _, _, _, _, _} ->
        {:error, :invalid_frame}

      {:error, _} = error ->
        error
    end
  end

  # Every decompressor stops at body_len + one output chunk (bomb guard, 02 §4.3).
  defp decompress(0, data, len) when byte_size(data) == len, do: {:ok, data}
  defp decompress(0, _, _), do: {:error, :invalid_frame}
  defp decompress(1, data, len), do: inflate(data, len, -15)
  defp decompress(2, data, len), do: inflate(data, len, 31)
  defp decompress(3, data, len), do: unzstd(data, len)
  defp decompress(_, _, _), do: {:error, :unsupported_codec}

  defp inflate(data, len, window_bits) do
    z = :zlib.open()

    try do
      :ok = :zlib.inflateInit(z, window_bits)
      inflate_loop(z, :zlib.safeInflate(z, data), [], 0, len)
    catch
      :error, _ -> {:error, :invalid_frame}
    after
      :zlib.close(z)
    end
  end

  defp inflate_loop(z, {status, out}, acc, size, len) do
    size = size + IO.iodata_length(out)

    cond do
      size > len -> {:error, :invalid_frame}
      status == :continue -> inflate_loop(z, :zlib.safeInflate(z, []), [acc | out], size, len)
      size == len and :zlib.inflateEnd(z) == :ok -> {:ok, IO.iodata_to_binary([acc | out])}
      true -> {:error, :invalid_frame}
    end
  end

  # Only zstd:stream/2 is used: zstd:finish/2 flushes without an output bound.
  defp unzstd(data, len) do
    {:ok, ctx} = :zstd.context(:decompress, %{windowLogMax: 22})

    try do
      unzstd_loop(ctx, :zstd.stream(ctx, data), [], 0, len)
    catch
      :error, _ -> {:error, :invalid_frame}
    after
      :zstd.close(ctx)
    end
  end

  defp unzstd_loop(ctx, result, acc, size, len) do
    {rest, out} =
      case result do
        {:continue, rest, out} -> {rest, out}
        {:continue, out} -> {[], out}
      end

    out_size = IO.iodata_length(out)
    size = size + out_size
    drained? = out_size == 0 and IO.iodata_length(rest) == 0

    cond do
      size > len -> {:error, :invalid_frame}
      drained? and size == len -> {:ok, IO.iodata_to_binary(acc)}
      drained? -> {:error, :invalid_frame}
      true -> unzstd_loop(ctx, :zstd.stream(ctx, rest), [acc | out], size, len)
    end
  end
end
