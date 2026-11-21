defmodule Ket.Wire do
  @moduledoc """
  KPK packed format codec: framing/decompression in Elixir, row decoding in the `ket_wire` Rust NIF.

  The frame layout is 02 §4.3; the body and event record are decoded by `Ket.Wire.Native`.
  """
  use Boundary, deps: [], exports: []

  import Bitwise

  alias Ket.Wire.{Batch, Native}

  @max_events 1000
  @max_body 4 * 1024 * 1024
  # 02 §4.14: below both, a decode stays well under the 1 ms NIF budget on a normal scheduler.
  @normal_max_events 200
  @normal_max_body 256 * 1024

  @flag_dict 0x01
  @flag_crc 0x02
  @flag_reserved 0xF8

  @type error ::
          :invalid_frame
          | :unsupported_wire_version
          | :unsupported_codec
          | :unsupported_dict
          | :unsupported_flags
          | :batch_too_large
          | :body_too_large
          | :unsupported_section
          | :unsupported_value

  @doc "Decodes a whole KPK frame (header plus possibly compressed body)."
  @spec decode(binary()) :: {:ok, Batch.t()} | {:error, error()}
  def decode(
        <<"KPK", 1, codec, flags, count::little-16, batch_id::binary-16, sent_at::little-64,
          body_len::little-32, data::binary>>
      ) do
    with :ok <- check_header(flags, count, body_len),
         {:ok, body} <- decompress(codec, data, body_len) do
      decode_body(body, batch_id, count, sent_at)
    end
  end

  def decode(<<"KPK", version, _::binary>>) when version != 1,
    do: {:error, :unsupported_wire_version}

  def decode(_), do: {:error, :invalid_frame}

  @doc "Whether a batch this size is decoded on a dirty CPU scheduler (02 §4.14)."
  @spec dirty?(non_neg_integer(), non_neg_integer()) :: boolean()
  def dirty?(event_count, body_len),
    do: event_count > @normal_max_events or body_len > @normal_max_body

  defp check_header(flags, _, _) when (flags &&& @flag_reserved) != 0,
    do: {:error, :invalid_frame}

  # No dictionaries are advertised in /i/v1/capabilities yet.
  defp check_header(flags, _, _) when (flags &&& @flag_dict) != 0, do: {:error, :unsupported_dict}
  # shortcut: CRC-32C bodies are refused until roadmap #19 adds the check (no SDK sets it yet).
  defp check_header(flags, _, _) when (flags &&& @flag_crc) != 0, do: {:error, :unsupported_flags}
  defp check_header(_, 0, _), do: {:error, :invalid_frame}
  defp check_header(_, count, _) when count > @max_events, do: {:error, :batch_too_large}
  defp check_header(_, _, len) when len > @max_body, do: {:error, :body_too_large}
  defp check_header(_, _, _), do: :ok

  defp decode_body(body, batch_id, count, sent_at) do
    result =
      if dirty?(count, byte_size(body)),
        do: Native.decode_dirty(body, batch_id),
        else: Native.decode(body, batch_id)

    case result do
      {:ok, base_ts, ^count, contexts, events, warnings} ->
        {:ok,
         %Batch{
           batch_id: batch_id,
           sent_at: sent_at,
           base_ts: base_ts,
           contexts: contexts,
           events: events,
           warnings: warnings
         }}

      {:ok, _, _, _, _, _} ->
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
