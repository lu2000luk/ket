defmodule Ket.AI.Translate.Stream do
  @moduledoc """
  Translated SSE (04 §5.4): upstream bytes of the egress format in, client SSE of the ingress format out. Lines are
  split across any chunk boundary (only the incomplete last line is kept), each complete event is decoded by the
  egress codec into IR events, and the ingress codec renders them with its own framing (indices, item ids,
  `[DONE]`, …). An upstream error event ends the stream with the ingress format's error event (§3.5); `finish/1`
  at upstream EOF flushes a pending event and closes the client stream: cleanly when the upstream sent a stop
  reason (Gemini has no end event of its own), else with the ingress error event (a truncated stream). A codec
  failure on an odd event also ends the stream with the error event. Both set `failed: true` for the caller.

  State is the codecs' (≤ 1 KB plus open tool-argument buffers; the Responses encoder also keeps the response text,
  which its final `response.completed` event repeats) and one event's bytes, capped at `@max_event`.
  """
  alias Ket.AI.{Formats, Translate, Usage}
  alias Ket.Error

  @max_event 8 * 1024 * 1024

  defstruct [
    :dec_mod,
    :enc_mod,
    :dec,
    :enc,
    :ingress,
    :rid,
    tail: "",
    event: nil,
    data: [],
    size: 0,
    ended: false,
    stopped: false,
    failed: false
  ]

  @type t :: %__MODULE__{}

  @doc "A translator from upstream `egress` SSE to client `ingress` SSE (`rid` for error events)."
  @spec new(atom(), atom(), String.t()) :: t()
  def new(egress, ingress, rid) do
    dec = Translate.codec(egress)
    enc = Translate.codec(ingress)

    %__MODULE__{
      dec_mod: dec,
      enc_mod: enc,
      dec: dec.decoder(),
      enc: enc.encoder(),
      ingress: ingress,
      rid: rid
    }
  end

  @doc "Feeds one upstream chunk: `{client_iodata, state}`."
  @spec feed(t(), binary()) :: {iodata(), t()}
  def feed(%{ended: true} = s, _bin), do: {[], s}

  def feed(s, bin) do
    [first | rest] = :binary.split(bin, "\n", [:global])

    case rest do
      [] ->
        tail = s.tail <> first
        if byte_size(tail) > @max_event, do: overflow(s), else: {[], %{s | tail: tail}}

      _ ->
        {lines, [tail]} = Enum.split([s.tail <> first | rest], -1)

        {out, s} =
          Enum.reduce(lines, {[], %{s | tail: ""}}, fn l, {acc, s} -> line(acc, s, l) end)

        if byte_size(tail) > @max_event do
          {more, s} = overflow(s)
          {[out, more], s}
        else
          {out, %{s | tail: tail}}
        end
    end
  end

  @doc "Upstream EOF: flushes the last event and ends the client stream if it is still open."
  @spec finish(t()) :: {iodata(), t()}
  def finish(%{ended: true} = s), do: {[], s}

  def finish(s) do
    {out, s} = if s.tail == "", do: {[], s}, else: line([], %{s | tail: ""}, s.tail)
    {out, s} = if s.data == [], do: {out, s}, else: dispatch(out, s)

    cond do
      s.ended -> {out, s}
      s.stopped -> guarded(out, s, fn -> emit(out, s, [:end]) end)
      true -> fail(out, s, "the provider ended the stream early")
    end
  end

  defp fail(acc, s, msg) do
    e = Error.new(:upstream_error, msg)
    {[acc, Formats.stream_error(s.ingress, e, s.rid)], %{s | ended: true, failed: true}}
  end

  # a codec crash on an odd upstream event ends the client stream with the error event, not the request process
  defp guarded(acc, s, fun) do
    fun.()
  rescue
    _e -> fail(acc, s, "the provider's stream cannot be translated")
  catch
    {:ket_translate, _e} -> fail(acc, s, "the provider's stream cannot be translated")
  end

  defp overflow(s) do
    e = Error.new(:upstream_error, "an upstream stream event is over #{@max_event} bytes")
    {Formats.stream_error(s.ingress, e, s.rid), %{s | ended: true, tail: "", data: []}}
  end

  defp line(acc, %{ended: true} = s, _line), do: {acc, s}

  defp line(acc, s, line) do
    case trim_cr(line) do
      "" ->
        if s.data == [], do: {acc, %{s | event: nil}}, else: dispatch(acc, s)

      "event:" <> name ->
        {acc, %{s | event: String.trim(name)}}

      "data:" <> data ->
        data = trim_space(data)
        size = s.size + byte_size(data)

        if size > @max_event,
          do: prepend(acc, overflow(s)),
          else: {acc, %{s | data: [data | s.data], size: size}}

      _ ->
        {acc, s}
    end
  end

  defp prepend(acc, {out, s}), do: {[acc, out], s}

  defp dispatch(acc, s) do
    data = s.data |> Enum.reverse() |> Enum.join("\n")
    parsed = if data == "[DONE]", do: :done, else: Usage.decode(data)
    s = %{s | data: [], size: 0}

    guarded(acc, s, fn ->
      {evs, dec} = s.dec_mod.decode_event(s.event, parsed, s.dec)
      emit(acc, %{s | dec: dec, event: nil}, evs)
    end)
  end

  defp emit(acc, s, []), do: {acc, s}
  defp emit(acc, %{ended: true} = s, _evs), do: {acc, s}

  defp emit(acc, s, [{:error, msg} | _]) do
    e = Error.new(:upstream_error, "provider: " <> msg, %{own_message: true})
    {[acc, Formats.stream_error(s.ingress, e, s.rid)], %{s | ended: true}}
  end

  defp emit(acc, s, [ev | rest]) do
    {out, enc} = s.enc_mod.encode_event(ev, s.enc)

    s = %{
      s
      | enc: enc,
        ended: ev == :end,
        stopped: s.stopped or ev == :end or match?({:stop, _}, ev)
    }

    emit([acc, out], s, rest)
  end

  defp trim_cr(line) do
    size = byte_size(line)
    if size > 0 and :binary.last(line) == ?\r, do: binary_part(line, 0, size - 1), else: line
  end

  defp trim_space(" " <> data), do: data
  defp trim_space(data), do: data
end
