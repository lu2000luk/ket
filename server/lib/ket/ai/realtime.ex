defmodule Ket.AI.Realtime do
  @moduledoc """
  The accounting of one realtime session (04 §25.7, #169), pure. `new/1` takes the session's wire format:
  `:oa_realtime` (OpenAI Realtime events) or `:gm_live` (Gemini Live messages); `client/2` and `server/2` see every
  data frame. A JSON frame is decoded once, to

    * sum the provider's token usage into `Ket.AI.Usage` fields: OpenAI `response.done` → `response.usage` and the
      input transcription's `usage`, Gemini `usageMetadata` (the last one of each turn counts, committed at
      `serverContent.turnComplete` or at the end, so running totals within a turn are not summed **[verify]**: the
      live smoke checks that Gemini does not send per-message deltas);
    * measure audio seconds from the base64 audio payloads, without decoding them: OpenAI `input_audio_buffer.append`
      / `input_audio` parts in and `response.(output_)audio.delta` out, at the session's audio format (`pcm16` /
      `audio/pcm` 16-bit at its `rate`, default 24 kHz; G.711 `g711_ulaw`/`g711_alaw`/`audio/pcmu`/`audio/pcma`
      8 kHz), taken from the provider's `session.created` and `session.updated` only (a client `session.update` the
      provider rejects must not change the meter); PCM rates outside 8–48 kHz are ignored; Gemini inline blobs
      (`realtimeInput.audio`, `mediaChunks`, `clientContent` parts in, `serverContent` parts out) at the
      `audio/pcm;rate=N` of their `mimeType` (default 16 kHz in, 24 kHz out);
    * give the frame for the `full` log with every audio or media payload replaced by
      `{"$media": {"mime", "bytes"}}` (`strip/2`), so audio bytes never reach a stored body.

  `setup_model/1` and `put_model/2` read and rewrite the model of a Gemini `setup` message.
  """

  defstruct format: nil,
            input: 0,
            output: 0,
            cache_read: 0,
            reasoning: 0,
            reported: false,
            turn: nil,
            audio_in: 0.0,
            audio_out: 0.0,
            in_bps: 48_000,
            out_bps: 48_000,
            frames_in: 0,
            frames_out: 0

  @type t :: %__MODULE__{}
  @type format :: :oa_realtime | :gm_live

  # 16-bit PCM sample rates the meter accepts; anything else keeps the default (no divide by a client's 10^400)
  @rates 8_000..48_000
  @gm_in_rate 16_000
  @gm_out_rate 24_000

  @doc "A fresh meter for a session of `format`."
  @spec new(format()) :: t()
  def new(format), do: %__MODULE__{format: format}

  @doc "Decodes a frame payload as JSON (a map), else nil."
  @spec decode(binary()) :: map() | nil
  def decode(data) do
    case :json.decode(data) do
      %{} = m -> m
      _ -> nil
    end
  rescue
    _ -> nil
  end

  @doc "Accounts one client frame (payload bytes). `{meter, decoded frame or nil}`."
  @spec client(t(), binary()) :: {t(), map() | nil}
  def client(st, data) do
    term = decode(data)
    st = %{st | frames_in: st.frames_in + 1}
    {if(term, do: client_term(st, term), else: st), term}
  end

  @doc "Accounts one server frame (payload bytes). `{meter, decoded frame or nil}`."
  @spec server(t(), binary()) :: {t(), map() | nil}
  def server(st, data) do
    term = decode(data)
    st = %{st | frames_out: st.frames_out + 1}
    {if(term, do: server_term(st, term), else: st), term}
  end

  # --- OpenAI Realtime ----------------------------------------------------------------------------------------------

  defp client_term(%{format: :oa_realtime} = st, %{"type" => type} = f) do
    case type do
      "input_audio_buffer.append" ->
        add_in(st, b64_bytes(f["audio"]), st.in_bps)

      "conversation.item.create" ->
        parts = get_in_list(f, ["item", "content"])

        Enum.reduce(parts, st, fn
          %{"type" => "input_audio", "audio" => a}, st -> add_in(st, b64_bytes(a), st.in_bps)
          _, st -> st
        end)

      _ ->
        st
    end
  end

  # --- Gemini Live --------------------------------------------------------------------------------------------------

  defp client_term(%{format: :gm_live} = st, f) do
    (blobs(f["realtimeInput"], []) ++ blobs(f["clientContent"], []))
    |> Enum.reduce(st, fn {mime, n}, st ->
      case pcm_rate(mime, @gm_in_rate) do
        nil -> st
        rate -> add_in(st, n, rate * 2)
      end
    end)
  end

  defp client_term(st, _f), do: st

  defp server_term(%{format: :oa_realtime} = st, %{"type" => type} = f) do
    case type do
      t when t in ["session.created", "session.updated"] ->
        session(st, f["session"])

      t when t in ["response.audio.delta", "response.output_audio.delta"] ->
        add_out(st, b64_bytes(f["delta"]), st.out_bps)

      "response.done" ->
        oa_usage(st, get_in_map(f, ["response", "usage"]))

      "conversation.item.input_audio_transcription.completed" ->
        oa_usage(st, f["usage"])

      _ ->
        st
    end
  end

  defp server_term(%{format: :gm_live} = st, f) do
    st =
      f["serverContent"]
      |> blobs([])
      |> Enum.reduce(st, fn {mime, n}, st ->
        case pcm_rate(mime, @gm_out_rate) do
          nil -> st
          rate -> add_out(st, n, rate * 2)
        end
      end)

    st = if is_map(f["usageMetadata"]), do: %{st | turn: f["usageMetadata"]}, else: st
    if get_in_map(f, ["serverContent", "turnComplete"]) == true, do: commit(st), else: st
  end

  defp server_term(st, _f), do: st

  # beta: `input_audio_format: "pcm16"`; GA: `audio: {input: {format: {type: "audio/pcm", rate: 24000}}}`
  defp session(st, %{} = s) do
    st
    |> then(&%{&1 | in_bps: bps(s["input_audio_format"], &1.in_bps)})
    |> then(&%{&1 | out_bps: bps(s["output_audio_format"], &1.out_bps)})
    |> then(&%{&1 | in_bps: bps(get_in_map(s, ["audio", "input", "format"]), &1.in_bps)})
    |> then(&%{&1 | out_bps: bps(get_in_map(s, ["audio", "output", "format"]), &1.out_bps)})
  end

  defp session(st, _), do: st

  defp bps(f, _cur) when f in ["pcm16", "audio/pcm"], do: 48_000
  defp bps(f, _cur) when f in ["g711_ulaw", "g711_alaw", "audio/pcmu", "audio/pcma"], do: 8_000

  defp bps(%{"type" => "audio/pcm"} = f, _cur) do
    case f["rate"] do
      r when is_integer(r) and r in @rates -> r * 2
      _ -> 48_000
    end
  end

  defp bps(%{"type" => t}, cur), do: bps(t, cur)
  defp bps(_f, cur), do: cur

  defp oa_usage(st, %{} = u) do
    cached = int(get_in_map(u, ["input_token_details"]), "cached_tokens")

    %{
      st
      | input: st.input + max(int(u, "input_tokens") - cached, 0),
        output: st.output + int(u, "output_tokens"),
        cache_read: st.cache_read + cached,
        reported: true
    }
  end

  defp oa_usage(st, _), do: st

  defp gm_usage(st, %{} = u) do
    cached = int(u, "cachedContentTokenCount")
    prompt = int(u, "promptTokenCount") + int(u, "toolUsePromptTokenCount")
    out = int(u, "responseTokenCount") + int(u, "candidatesTokenCount")

    %{
      st
      | input: st.input + max(prompt - cached, 0),
        output: st.output + out,
        cache_read: st.cache_read + cached,
        reasoning: st.reasoning + int(u, "thoughtsTokenCount"),
        reported: true
    }
  end

  defp gm_usage(st, _), do: st

  # the turn's last `usageMetadata` (Gemini may repeat running totals within a turn)
  defp commit(%{turn: nil} = st), do: st
  defp commit(st), do: gm_usage(%{st | turn: nil}, st.turn)

  # every `{mimeType, base64 bytes}` blob under `t` (maps with a string `data` and a `mimeType` / `mime_type`)
  defp blobs(%{"data" => d} = m, acc) when is_binary(d) do
    case m["mimeType"] || m["mime_type"] do
      mime when is_binary(mime) -> [{mime, b64_bytes(d)} | acc]
      _ -> acc
    end
  end

  defp blobs(%{} = m, acc), do: Enum.reduce(m, acc, fn {_k, v}, acc -> blobs(v, acc) end)
  defp blobs(l, acc) when is_list(l), do: Enum.reduce(l, acc, &blobs/2)
  defp blobs(_, acc), do: acc

  # 16-bit PCM bytes per second / 2 = the sample rate of `audio/pcm[;rate=N]`; other audio and non-audio blobs: nil
  defp pcm_rate("audio/pcm" <> params, default) do
    case Regex.run(~r/rate=(\d{3,6})/, params) do
      [_, r] -> if String.to_integer(r) in @rates, do: String.to_integer(r), else: default
      nil -> default
    end
  end

  defp pcm_rate(_mime, _default), do: nil

  defp add_in(st, bytes, bps), do: %{st | audio_in: st.audio_in + bytes / bps}
  defp add_out(st, bytes, bps), do: %{st | audio_out: st.audio_out + bytes / bps}

  @doc "Decoded size of a base64 string, from its length (0 for anything else)."
  @spec b64_bytes(term()) :: non_neg_integer()
  def b64_bytes(s) when is_binary(s) and byte_size(s) >= 2 do
    pad =
      case binary_part(s, byte_size(s) - 2, 2) do
        "==" -> 2
        <<_, ?=>> -> 1
        _ -> 0
      end

    max(div(byte_size(s) * 3, 4) - pad, 0)
  end

  def b64_bytes(_), do: 0

  @doc """
  The session usage for `Ket.AI.Observe`: token fields of `Ket.AI.Usage` plus `audio_seconds_in` /
  `audio_seconds_out` (3 decimals), and whether the provider reported tokens.
  """
  @spec usage(t()) :: {map(), boolean()}
  def usage(st) do
    st = commit(st)

    {%{
       input: st.input,
       output: st.output,
       cache_read: st.cache_read,
       cache_write_5m: 0,
       cache_write_1h: 0,
       reasoning: st.reasoning,
       upstream_cost_micros: nil,
       audio_seconds_in: Float.round(st.audio_in * 1.0, 3),
       audio_seconds_out: Float.round(st.audio_out * 1.0, 3)
     }, st.reported}
  end

  # --- log copy -------------------------------------------------------------------------------------------------

  @media_keys ~w(audio data delta)

  @doc """
  The frame for the `full` log: string values under `audio`, `data` (Gemini blobs) and the `delta` of an audio
  delta event become `{"$media": {"mime", "bytes"}}`. Text deltas and transcripts stay (and are redacted later).
  """
  @spec strip(map(), format()) :: map()
  def strip(%{"type" => t} = f, :oa_realtime)
      when t in ["response.audio.delta", "response.output_audio.delta"],
      do: f |> Map.update("delta", nil, &media(&1, nil)) |> walk(nil)

  def strip(f, _format), do: walk(f, nil)

  defp walk(%{} = m, _mime) do
    mime = m["mimeType"] || m["mime_type"]

    Map.new(m, fn
      {k, v} when k in @media_keys and k != "delta" and is_binary(v) -> {k, media(v, mime)}
      {k, v} -> {k, walk(v, nil)}
    end)
  end

  defp walk(l, _mime) when is_list(l), do: Enum.map(l, &walk(&1, nil))
  defp walk(v, _mime), do: v

  defp media(v, mime) when is_binary(v),
    do: %{
      "$media" => %{
        "mime" => if(is_binary(mime), do: mime, else: "audio"),
        "bytes" => b64_bytes(v)
      }
    }

  defp media(v, _mime), do: v

  # --- Gemini setup -------------------------------------------------------------------------------------------------

  @doc "The model of a Gemini `setup` message without its `models/` prefix, or nil."
  @spec setup_model(map() | nil) :: String.t() | nil
  def setup_model(%{"setup" => %{"model" => m}}) when is_binary(m) and m != "",
    do: String.replace_prefix(m, "models/", "")

  def setup_model(_), do: nil

  @doc "The `setup` message with its model set to `models/<upstream>`."
  @spec put_model(map(), String.t()) :: map()
  def put_model(%{"setup" => %{} = s} = f, upstream),
    do: %{f | "setup" => Map.put(s, "model", "models/" <> upstream)}

  def put_model(f, _upstream), do: f

  # --- helpers ------------------------------------------------------------------------------------------------------

  defp get_in_map(m, [k | rest]) when is_map(m), do: get_in_map(m[k], rest)
  defp get_in_map(v, []), do: v
  defp get_in_map(_, _), do: nil

  defp get_in_list(m, path) do
    case get_in_map(m, path) do
      l when is_list(l) -> l
      _ -> []
    end
  end

  defp int(m, k) when is_map(m) do
    case m[k] do
      n when is_integer(n) and n > 0 -> n
      _ -> 0
    end
  end

  defp int(_, _), do: 0
end
