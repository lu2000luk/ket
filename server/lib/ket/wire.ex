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

  @doc "CRC-32C (Castagnoli) of `data`, as in the frame and the edge WAL record framing (01 §6.3)."
  @spec crc32c(binary()) :: non_neg_integer()
  def crc32c(data) when byte_size(data) > @normal_max_body, do: Native.crc32c_dirty(data)
  def crc32c(data), do: Native.crc32c(data)

  @doc "fsyncs a directory, so a file created or renamed in it survives a crash (OTP cannot open one)."
  @spec fsync_dir(Path.t()) :: :ok | {:error, String.t()}
  def fsync_dir(path), do: Native.fsync_dir(IO.chardata_to_string(path))

  @typedoc "A KRM series definition: `{ref, name, kind (0..3), unit, [{key, value}], hash}`."
  @type krm_def ::
          {non_neg_integer(), String.t(), integer(), String.t(), [{String.t(), String.t()}],
           non_neg_integer()}
  @typedoc "A KRM point: `{ref, ts_ms, value, min, max, count, p95}` (nil when absent)."
  @type krm_point ::
          {non_neg_integer(), integer(), float(), float() | nil, float() | nil,
           non_neg_integer() | nil, float() | nil}

  @doc """
  Decodes a decompressed KRM native batch (`krm.v1` `Batch`, 26 §8.2) in the NIF, on a dirty CPU scheduler:
  `{:ok, %{batch_id, seq, sent_at_ms, config_version, defs, points, logs, otlp, stats, part, parts}}` (`defs` of
  `t:krm_def/0`, `points` of `t:krm_point/0`, `logs` the encoded OTLP `ResourceLogs`, `otlp` encoded export
  requests `{signal, body}`, `stats` a map of the agent's counters or nil), or `{:error, :invalid_frame | :batch_too_large}` (over 50 000 points or defs).
  """
  @spec krm_decode(binary()) :: {:ok, map()} | {:error, :invalid_frame | :batch_too_large}
  def krm_decode(body) do
    case Native.krm_decode(body) do
      {:ok, {id, seq, sent, version, defs, points, logs, stats, part, parts, otlp}} ->
        {:ok,
         %{
           batch_id: id,
           seq: seq,
           sent_at_ms: sent,
           config_version: version,
           defs: defs,
           points: points,
           logs: logs,
           otlp: otlp,
           stats: krm_stats(stats),
           part: part,
           parts: parts
         }}

      {:error, _} = e ->
        e
    end
  end

  @krm_stats ~w(points_collected series_active series_dropped buffer_bytes buffer_batches dropped_batches
               dropped_points send_errors resent_batches)a

  defp krm_stats(nil), do: nil
  defp krm_stats(t), do: Map.new(Enum.zip(@krm_stats, Tuple.to_list(t)))

  @doc "The agent's KRM `series_hash` (SipHash-1-3, 26 §4.1) of each `{name, [{key, value}]}`."
  @spec krm_series_hashes([{String.t(), [{String.t(), String.t()}]}]) :: [non_neg_integer()]
  def krm_series_hashes([]), do: []
  def krm_series_hashes(series), do: Native.krm_series_hashes(series)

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
    case native(body, h) do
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

  # The header count is passed down: the NIF checks it against EVENTS before it allocates for it.
  # A batch the normal scheduler's small output budget refuses is retried once with the full one.
  defp native(body, %{event_count: count, batch_id: id, crc32c: crc}) do
    if dirty?(count, byte_size(body)) do
      Native.decode_dirty(body, id, crc, count)
    else
      case Native.decode(body, id, crc, count) do
        {:error, :output_budget} -> Native.decode_dirty(body, id, crc, count)
        result -> result
      end
    end
  end

  # Every decompressor stops at body_len + one output chunk (bomb guard, 02 §4.3).
  defp decompress(0, data, len) when byte_size(data) == len, do: {:ok, data}
  defp decompress(0, _, _), do: {:error, :invalid_frame}
  defp decompress(1, data, len), do: inflate(data, len, -15)
  defp decompress(2, data, len), do: inflate(data, len, 31)
  defp decompress(3, data, len), do: unzstd(data, len)
  defp decompress(_, _, _), do: {:error, :unsupported_codec}

  # The stream must end at the last input byte (SPEC §3): no trailing garbage, no further gzip
  # members. Erlang's zlib stops at the end of the first stream and answers `continue`, then an
  # empty `finished`, when input is left over. A clean stream can end that way too (output an exact
  # multiple of its 16 KiB chunk), so that case is settled by inflating the input minus its last
  # byte: a clean stream is then truncated, a stream with a tail still complete.
  defp inflate(data, len, window_bits) do
    case inflate_once(data, len, window_bits) do
      {:ok, body, :maybe_tail} ->
        trimmed = binary_part(data, 0, byte_size(data) - 1)

        case inflate_once(trimmed, len, window_bits) do
          {:ok, _, _} -> {:error, :invalid_frame}
          {:error, _} -> {:ok, body}
        end

      {:ok, body, :done} ->
        {:ok, body}

      {:error, _} = error ->
        error
    end
  end

  defp inflate_once(data, len, window_bits) do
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
    n = IO.iodata_length(out)
    size = size + n

    cond do
      size > len ->
        {:error, :invalid_frame}

      status == :continue ->
        inflate_loop(z, :zlib.safeInflate(z, []), [acc | out], size, len)

      size == len and :zlib.inflateEnd(z) == :ok ->
        {:ok, IO.iodata_to_binary([acc | out]), if(n == 0, do: :maybe_tail, else: :done)}

      true ->
        {:error, :invalid_frame}
    end
  end

  # Only zstd:stream/2 is used: zstd:finish/2 flushes without an output bound.
  defp unzstd(data, len) do
    if zstd_frame_end(data) == byte_size(data),
      do: unzstd_frame(data, len),
      else: {:error, :invalid_frame}
  end

  defp unzstd_frame(data, len) do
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

  # Where the zstd frame at the start of `data` ends (RFC 8878 §3.1): the decoder API does not
  # say, and a second frame (even an empty or skippable one) must not follow the first.
  defp zstd_frame_end(<<0xFD2FB528::little-32, fhd, rest::binary>>) do
    single = fhd >>> 5 &&& 1
    fcs = if single == 1 and fhd >>> 6 == 0, do: 1, else: elem({0, 2, 4, 8}, fhd >>> 6)
    head = 1 - single + elem({0, 1, 2, 4}, fhd &&& 3) + fcs

    case rest do
      <<_::binary-size(^head), blocks::binary>> -> zstd_blocks(blocks, 5 + head, fhd >>> 2 &&& 1)
      _ -> :error
    end
  end

  defp zstd_frame_end(_), do: :error

  defp zstd_blocks(<<h::little-24, rest::binary>>, at, checksum) when (h >>> 1 &&& 3) != 3 do
    skip = if (h >>> 1 &&& 3) == 1, do: 1, else: h >>> 3

    case rest do
      <<_::binary-size(^skip), tail::binary>> when (h &&& 1) == 0 ->
        zstd_blocks(tail, at + 3 + skip, checksum)

      <<_::binary-size(^skip), tail::binary>> when byte_size(tail) >= 4 * checksum ->
        at + 3 + skip + 4 * checksum

      _ ->
        :error
    end
  end

  defp zstd_blocks(_, _, _), do: :error
end
