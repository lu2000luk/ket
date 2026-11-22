defmodule Ket.Crashes.Envelope do
  @moduledoc """
  The streaming envelope parser (06 §2.2.1): the Sentry envelope framing, shared by Ket SDKs and Sentry SDKs.

      Envelope = Header "\\n" { ItemHeader "\\n" Payload "\\n" }   ; the final "\\n" is optional
      Payload  = exactly ItemHeader.length bytes, or (no `length`) the bytes up to the next "\\n" or the end

  Feed it the request body chunk by chunk (`new/2`, `feed/2`, `finish/1`, or `stream_parse/3` over an
  enumerable). `Content-Encoding` `gzip`, `deflate` and `zstd` are inflated as the chunks arrive; `br` is not
  supported (OTP has no brotli; 415).

  Limits (06 §2.2.1; everything comes from a public key, so every size is bounded before it is buffered):
  - compressed body 25 MiB, inflated body 120 MiB, and an inflate ratio above 100:1 once past 1 MiB out
    (decompression bombs): the request fails with `:payload_too_large`;
  - header lines 64 KiB, at most 100 items: past them parsing stops (`:truncated` / `:too_many_items`) and the
    complete items before are kept;
  - kept JSON items: `event` and `ket.crash` 1 MiB (one per envelope, a second is `:extra_event`),
    `client_report` 16 KiB, `ket.feedback` and `user_report` 64 KiB, Sentry `feedback` 1 MiB (any number, each
    read by `Ket.Feedback.Ingest`); `attachment` 20 MiB, `attachment_type: event.minidump` 100 MiB, streamed to the
    `sink` (never buffered); an item over its limit is skipped (`:item_too_large`), unread. A `ctx` (from
    `:on_header`) carrying `attachment_limits: %{attachment: n, minidump: n}` lowers or raises the two attachment
    limits (per environment, `Ket.Crashes.Settings`), never above 100 MiB.
  - `ket.session` (4 KiB), `session` and `sessions` (64 KiB) are kept JSON items (release health, #87);
  - `ket.feedback` (64 KiB), `feedback` (1 MiB) and `user_report` (64 KiB) are kept JSON items (feedback, #90);
    any other type (transactions, profiles, replays, check-ins, ...) is skipped unread and counted as
    `:unsupported_item`.

  A JSON payload is only framed here (decoding is `Ket.Crashes.Normalize`), so malformed JSON in one item never
  drops another. A broken item header (not a JSON object with a string `type`, a bad `length`) loses the framing:
  parsing stops there with `:truncated`, keeping the items before it. A body that ends inside a payload with a
  `length` drops that item (`:truncated`).

  The sink (`:sink` option) is a module with `open(item_headers) :: {:ok, h} | :drop`, `write(h, data) ::
  {:ok, h} | :drop`, `close(h) :: {:ok, ref} | :drop`, `abort(h)` and `delete(ref)`. Without one attachments are
  skipped as `:attachment_dropped`. `discard/1` deletes what the sink stored, for a request that fails later.
  """

  @max_in 25 * 1024 * 1024
  @max_out 120 * 1024 * 1024
  @ratio 100
  @ratio_floor 1024 * 1024
  @max_line 65_536
  @max_items 100
  @mib 1024 * 1024
  # release-health session items (06 §2.2.1, #87): `Ket.Crashes.Sessions`; feedback items (#90): `Ket.Feedback.Ingest`
  @json %{
    "event" => @mib,
    "ket.crash" => @mib,
    "client_report" => 16 * 1024,
    "ket.session" => 4 * 1024,
    "session" => 64 * 1024,
    "sessions" => 64 * 1024,
    "ket.feedback" => 64 * 1024,
    "feedback" => @mib,
    "user_report" => 64 * 1024
  }
  @events ~w(event ket.crash)
  @attachment_max 20 * @mib
  @minidump_max 100 * @mib

  defstruct codec: :identity,
            z: nil,
            bytes_in: 0,
            bytes_out: 0,
            stage: :header,
            acc: [],
            acc_size: 0,
            item: nil,
            header: nil,
            ctx: nil,
            items: [],
            count: 0,
            event?: false,
            warnings: %{},
            sink: nil,
            on_header: nil

  @type item ::
          %{type: String.t(), headers: map(), payload: binary()}
          | %{type: String.t(), headers: map(), ref: term(), size: non_neg_integer()}
  @type result :: %{
          header: map(),
          ctx: term(),
          items: [item()],
          warnings: %{atom() => pos_integer()}
        }
  @type reason :: :payload_too_large | :invalid_envelope | :invalid_encoding | {:rejected, term()}

  @doc """
  A parser for a body with `Content-Encoding` `encoding`. Options: `:sink` (see the moduledoc), `:on_header`
  (`(map -> {:ok, ctx} | {:error, term})`, called once with the envelope header before any item is read; an
  error stops the request as `{:rejected, term}`), `:prefix` (inflated bytes parsed before the body: the legacy
  `/store/` endpoint wraps its bare event this way), `:rest` (true: the payload the prefix opens, an item without
  `length`, ends only with the body, so a pretty-printed `/store/` event keeps its newlines).
  """
  @spec new(String.t() | nil, keyword()) :: {:ok, t()} | {:error, reason() | :unsupported_codec}
  def new(encoding, opts \\ []) do
    with {:ok, codec, z} <- codec(encoding) do
      p = %__MODULE__{codec: codec, z: z, sink: opts[:sink], on_header: opts[:on_header]}

      rest? = opts[:rest] == true

      case parse(p, opts[:prefix] || "") do
        {:ok, %{stage: {:take_line, limit}} = p} when rest? ->
          {:ok, %{p | stage: {:take_rest, limit}}}

        {:ok, p} ->
          {:ok, p}

        {:error, reason, _p} ->
          {:error, reason}
      end
    end
  end

  @type t :: %__MODULE__{}

  defp codec(enc) when enc in [nil, "", "identity"], do: {:ok, :identity, nil}

  defp codec(enc) when enc in ["gzip", "x-gzip", "deflate"] do
    z = :zlib.open()
    :ok = :zlib.inflateInit(z, if(enc == "deflate", do: 15, else: 31))
    {:ok, :zlib, z}
  end

  defp codec("zstd") do
    {:ok, ctx} = :zstd.context(:decompress, %{windowLogMax: 23})
    {:ok, :zstd, ctx}
  end

  defp codec(_), do: {:error, :unsupported_codec}

  @doc "Parses `chunks` (an enumerable of binaries) to the end; on an error what the sink stored is deleted."
  @spec stream_parse(Enumerable.t(), String.t() | nil, keyword()) ::
          {:ok, result()} | {:error, reason() | :unsupported_codec}
  def stream_parse(chunks, encoding, opts \\ []) do
    with {:ok, p} <- new(encoding, opts) do
      chunks
      |> Enum.reduce_while({:ok, p}, fn chunk, {:ok, p} -> continue(feed(p, chunk)) end)
      |> case do
        {:ok, p} ->
          finish(p)

        {:error, reason, p} ->
          discard(p)
          {:error, reason}
      end
    end
  end

  defp continue({:ok, _} = ok), do: {:cont, ok}
  defp continue(error), do: {:halt, error}

  @doc "Feeds one compressed chunk. On `{:error, reason, p}` call `discard(p)`."
  @spec feed(t(), binary()) :: {:ok, t()} | {:error, reason(), t()}
  def feed(p, chunk) do
    p = %{p | bytes_in: p.bytes_in + byte_size(chunk)}

    cond do
      p.bytes_in > @max_in -> {:error, :payload_too_large, p}
      # nothing more is parsed: do not inflate either
      p.stage == :halt -> {:ok, p}
      true -> inflate(p, chunk)
    end
  end

  @doc "Whether the parser stopped reading (framing lost or the item cap): the rest of the body is not needed."
  @spec halted?(t()) :: boolean()
  def halted?(p), do: p.stage == :halt

  @doc "Ends the body: the parsed envelope, or `:invalid_envelope` when it had no valid header."
  @spec finish(t()) :: {:ok, result()} | {:error, reason(), t()} | {:error, reason()}
  def finish(p) do
    p = close_codec(p)

    case end_stage(p) do
      {:ok, %{header: nil} = p} ->
        discard(p)
        {:error, :invalid_envelope}

      {:ok, p} ->
        {:ok, %{header: p.header, ctx: p.ctx, items: Enum.reverse(p.items), warnings: p.warnings}}

      {:error, reason, p} ->
        discard(p)
        {:error, reason}
    end
  end

  @doc "Deletes the attachments the sink stored (and an open one) for a request that is not accepted."
  @spec discard(t() | %{items: [item()]}) :: :ok
  def discard(%__MODULE__{} = p) do
    with {:spool, _, h} <- p.stage, do: p.sink.abort(h)
    close_codec(p)
    delete(p.sink, p.items)
  end

  def discard(%{items: items}), do: delete(nil, items)

  # a parser's own items name their sink; a finished result's items carry it
  defp delete(sink, items) do
    for %{ref: ref} = item <- items, s = item[:sink] || sink, do: s.delete(ref)
    :ok
  end

  defp close_codec(%{codec: :zlib, z: z} = p) when z != nil do
    :zlib.close(z)
    %{p | z: nil}
  end

  defp close_codec(%{codec: :zstd, z: z} = p) when z != nil do
    :zstd.close(z)
    %{p | z: nil}
  end

  defp close_codec(p), do: p

  # -- inflate: every output piece is checked against the bounds before it is parsed

  defp inflate(%{codec: :identity} = p, chunk), do: out(p, chunk)

  defp inflate(%{codec: :zlib, z: z} = p, chunk),
    do: zlib_loop(p, decode(:zlib, :safeInflate, [z, chunk]))

  defp inflate(%{codec: :zstd, z: z} = p, chunk),
    do: zstd_loop(p, decode(:zstd, :stream, [z, chunk]))

  # only the codec call is guarded: the error must carry the latest parser, which knows the open spool handle and
  # the attachments already closed in this chunk, so `discard/1` removes them
  defp decode(m, f, args) do
    apply(m, f, args)
  catch
    :error, _ -> :invalid_encoding
  end

  defp zlib_loop(p, :invalid_encoding), do: {:error, :invalid_encoding, p}

  defp zlib_loop(p, {status, data}) do
    with {:ok, p} <- out(p, IO.iodata_to_binary(data)) do
      if status == :continue and p.stage != :halt,
        do: zlib_loop(p, decode(:zlib, :safeInflate, [p.z, []])),
        else: {:ok, p}
    end
  end

  defp zstd_loop(p, :invalid_encoding), do: {:error, :invalid_encoding, p}

  defp zstd_loop(p, result) do
    {rest, data} =
      case result do
        {:continue, rest, data} -> {rest, data}
        {:continue, data} -> {[], data}
      end

    data = IO.iodata_to_binary(data)

    with {:ok, p} <- out(p, data) do
      if (data == "" and IO.iodata_length(rest) == 0) or p.stage == :halt,
        do: {:ok, p},
        else: zstd_loop(p, decode(:zstd, :stream, [p.z, rest]))
    end
  end

  defp out(p, ""), do: {:ok, p}

  defp out(p, data) do
    p = %{p | bytes_out: p.bytes_out + byte_size(data)}
    out = p.bytes_out

    if out > @max_out or (out > @ratio_floor and out > @ratio * p.bytes_in),
      do: {:error, :payload_too_large, p},
      else: parse(p, data)
  end

  # -- framing

  defp parse(p, ""), do: {:ok, p}
  defp parse(%{stage: :halt} = p, _data), do: {:ok, p}

  defp parse(%{stage: s, acc_size: n} = p, data) when s in [:header, :item_header] do
    case :binary.match(data, "\n") do
      {i, 1} when n + i <= @max_line ->
        line = IO.iodata_to_binary([p.acc, binary_part(data, 0, i)])
        rest = binary_part(data, i + 1, byte_size(data) - i - 1)

        with {:ok, p} <- line(%{p | acc: [], acc_size: 0}, s, line), do: parse(p, rest)

      {_, 1} ->
        long_line(p, s)

      :nomatch when n + byte_size(data) > @max_line ->
        long_line(p, s)

      :nomatch ->
        {:ok, %{p | acc: [p.acc | data], acc_size: n + byte_size(data)}}
    end
  end

  defp parse(%{stage: {:take, left}} = p, data) when byte_size(data) < left,
    do: {:ok, %{p | stage: {:take, left - byte_size(data)}, acc: [p.acc | data]}}

  defp parse(%{stage: {:take, left}} = p, data) do
    payload = IO.iodata_to_binary([p.acc | binary_part(data, 0, left)])
    p |> keep(payload) |> parse(rest(data, left))
  end

  defp parse(%{stage: {:take_line, limit}, acc_size: n} = p, data) do
    case :binary.match(data, "\n") do
      {i, 1} when n + i <= limit ->
        payload = IO.iodata_to_binary([p.acc | binary_part(data, 0, i)])
        parse(%{keep(p, payload) | stage: :item_header}, rest(data, i + 1))

      {i, 1} ->
        parse(%{drop_item(p, :item_too_large) | stage: :item_header}, rest(data, i + 1))

      :nomatch when n + byte_size(data) > limit ->
        {:ok, %{drop_item(p, :item_too_large) | stage: :skip_line}}

      :nomatch ->
        {:ok, %{p | acc: [p.acc | data], acc_size: n + byte_size(data)}}
    end
  end

  defp parse(%{stage: {:take_rest, limit}, acc_size: n} = p, data)
       when n + byte_size(data) > limit,
       do: {:ok, halt(p, :item_too_large)}

  defp parse(%{stage: {:take_rest, _}, acc_size: n} = p, data),
    do: {:ok, %{p | acc: [p.acc | data], acc_size: n + byte_size(data)}}

  defp parse(%{stage: {:skip, left}} = p, data) when byte_size(data) < left,
    do: {:ok, %{p | stage: {:skip, left - byte_size(data)}}}

  defp parse(%{stage: {:skip, left}} = p, data), do: parse(%{p | stage: :sep}, rest(data, left))

  defp parse(%{stage: :skip_line} = p, data) do
    case :binary.match(data, "\n") do
      {i, 1} -> parse(%{p | stage: :item_header}, rest(data, i + 1))
      :nomatch -> {:ok, p}
    end
  end

  defp parse(%{stage: {:spool, left, h}} = p, data) do
    n = min(left, byte_size(data))

    case p.sink.write(h, binary_part(data, 0, n)) do
      {:ok, h} when n < left ->
        {:ok, %{p | stage: {:spool, left - n, h}}}

      {:ok, h} ->
        p |> close_attachment(h) |> parse(rest(data, n))

      :drop ->
        p = %{drop_item(p, :attachment_dropped) | stage: {:skip, left}}
        parse(p, data)
    end
  end

  # the "\n" after a payload with a `length`; tolerated when missing (the next line is then the item header)
  defp parse(%{stage: :sep} = p, <<?\n, rest::binary>>),
    do: parse(%{p | stage: :item_header}, rest)

  defp parse(%{stage: :sep} = p, data), do: parse(%{p | stage: :item_header}, data)

  defp rest(data, n), do: binary_part(data, n, byte_size(data) - n)

  defp long_line(p, :header), do: {:error, :invalid_envelope, p}
  defp long_line(p, :item_header), do: {:ok, halt(p, :truncated)}

  defp halt(p, code), do: %{warn(p, code) | stage: :halt, acc: [], acc_size: 0, item: nil}

  defp warn(p, code), do: %{p | warnings: Map.update(p.warnings, code, 1, &(&1 + 1))}

  # -- lines

  defp line(p, :header, line) do
    with {:ok, %{} = header} <- decode(line),
         {:ok, ctx} <- on_header(p.on_header, header) do
      {:ok, %{p | header: header, ctx: ctx, stage: :item_header}}
    else
      {:error, {:rejected, _} = reason} -> {:error, reason, p}
      _ -> {:error, :invalid_envelope, p}
    end
  end

  # blank lines between items (and the optional final "\n") are not items
  defp line(p, :item_header, ""), do: {:ok, p}

  defp line(p, :item_header, line) do
    p = %{p | count: p.count + 1}

    with true <- p.count <= @max_items || :too_many,
         {:ok, %{"type" => type} = h} when is_binary(type) <- decode(line),
         len when is_nil(len) or (is_integer(len) and len >= 0) <- h["length"] do
      item(%{p | item: %{type: type, headers: h}}, type, len)
    else
      :too_many -> {:ok, halt(p, :too_many_items)}
      _ -> {:ok, halt(p, :truncated)}
    end
  end

  defp on_header(nil, _header), do: {:ok, nil}

  defp on_header(fun, header) do
    case fun.(header) do
      {:ok, ctx} -> {:ok, ctx}
      {:error, e} -> {:error, {:rejected, e}}
    end
  end

  defp decode(line) do
    Jason.decode(line)
  rescue
    _ -> :error
  end

  # -- items: decide from the header what is buffered, streamed or skipped

  defp item(%{event?: true} = p, type, len) when type in @events, do: skip(p, len, :extra_event)

  defp item(p, type, len) when is_map_key(@json, type) do
    limit = @json[type]
    p = if type in @events, do: %{p | event?: true}, else: p

    cond do
      len == nil -> {:ok, %{p | stage: {:take_line, limit}}}
      len > limit -> skip(p, len, :item_too_large)
      len == 0 -> {:ok, keep(p, "")}
      true -> {:ok, %{p | stage: {:take, len}}}
    end
  end

  defp item(p, "attachment", nil), do: skip(p, nil, :invalid_item)

  defp item(p, "attachment", len) do
    {attachment, minidump} =
      case p.ctx do
        %{attachment_limits: %{attachment: a, minidump: m}} -> {a, m}
        _ -> {@attachment_max, @minidump_max}
      end

    max =
      if p.item.headers["attachment_type"] == "event.minidump",
        do: min(minidump, @minidump_max),
        else: min(attachment, @minidump_max)

    cond do
      len > max -> skip(p, len, :item_too_large)
      p.sink == nil -> skip(p, len, :attachment_dropped)
      true -> open_attachment(p, len)
    end
  end

  defp item(p, _type, len), do: skip(p, len, :unsupported_item)

  defp skip(p, nil, code), do: {:ok, %{drop_item(p, code) | stage: :skip_line}}
  defp skip(p, 0, code), do: {:ok, %{drop_item(p, code) | stage: :sep}}
  defp skip(p, len, code), do: {:ok, %{drop_item(p, code) | stage: {:skip, len}}}

  defp drop_item(p, code), do: %{warn(p, code) | item: nil, acc: [], acc_size: 0}

  defp keep(p, payload) do
    item = Map.put(p.item, :payload, payload)
    %{p | items: [item | p.items], item: nil, acc: [], acc_size: 0, stage: :sep}
  end

  defp open_attachment(p, len) do
    case p.sink.open(p.item.headers) do
      {:ok, h} when len == 0 -> {:ok, close_attachment(p, h)}
      {:ok, h} -> {:ok, %{p | stage: {:spool, len, h}}}
      :drop -> skip(p, len, :attachment_dropped)
    end
  end

  defp close_attachment(p, h) do
    case p.sink.close(h) do
      {:ok, ref} ->
        size = p.item.headers["length"]
        item = Map.merge(p.item, %{ref: ref, size: size, sink: p.sink})
        %{p | items: [item | p.items], item: nil, stage: :sep}

      :drop ->
        %{drop_item(p, :attachment_dropped) | stage: :sep}
    end
  end

  # -- the end of the body

  defp end_stage(%{stage: :header, acc_size: 0} = p), do: {:ok, p}

  # a header line without its "\n" (an envelope of only a header)
  defp end_stage(%{stage: :header} = p) do
    with {:ok, p} <- line(%{p | acc: [], acc_size: 0}, :header, IO.iodata_to_binary(p.acc)),
         do: {:ok, %{p | stage: :done}}
  end

  # a last payload without `length` ends with the body (Sentry JS writes no final "\n")
  defp end_stage(%{stage: {tag, _}} = p) when tag in [:take_line, :take_rest],
    do: {:ok, %{keep(p, IO.iodata_to_binary(p.acc)) | stage: :done}}

  # a last item header without its newline: complete only when its payload is empty
  defp end_stage(%{stage: :item_header, acc_size: n} = p) when n > 0 do
    {:ok, p} = line(%{p | acc: [], acc_size: 0}, :item_header, IO.iodata_to_binary(p.acc))
    end_stage(p)
  end

  defp end_stage(%{stage: {:take, _}} = p), do: {:ok, halt(p, :truncated)}
  defp end_stage(%{stage: {:skip, _}} = p), do: {:ok, halt(p, :truncated)}

  defp end_stage(%{stage: {:spool, _, h}} = p) do
    p.sink.abort(h)
    {:ok, halt(%{p | stage: :done}, :truncated)}
  end

  defp end_stage(p), do: {:ok, p}
end
