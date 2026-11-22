defmodule Ket.AI.SSE.Scan do
  @moduledoc """
  The passthrough SSE scanner (04 §3.4): fed every upstream chunk the relay forwards unchanged, it keeps only the
  incomplete last line (`tail`, capped at `@max_tail`; a longer line is skipped, `overflow` is set while skipping), the usage, the finish reason, the first-token time and a
  running count of content bytes (for the partial-usage estimate of §3.5). Ordinary delta events are never
  JSON-decoded:

    * `:oa_chat`: the event with a `"usage":{` object is decoded; `finish_reason` is read with a byte match
    * `:oa_resp`: `response.completed` / `response.incomplete` / `response.failed` is decoded
    * `:an_msg`: `message_start` (input and cache usage) and `message_delta` (output usage, stop reason) are decoded
    * `:gm_gen`: only the last `data:` event is kept and decoded by `finish/1`
    * `:gm_int` (Interactions, #166): `content.delta` counts text, `interaction.complete` is decoded

  Event boundaries may fall anywhere inside chunks: the same events come out for any split of the same bytes.
  """
  alias Ket.AI.Usage

  @max_tail 65_536

  defstruct [
    :format,
    :usage,
    :finish,
    :first_token_at,
    :last,
    event: nil,
    tail: "",
    out_bytes: 0,
    events: 0,
    error: false,
    overflow: false
  ]

  @type t :: %__MODULE__{}

  @doc "A scanner for upstream format `format`."
  @spec new(atom()) :: t()
  def new(format), do: %__MODULE__{format: format}

  @doc "Feeds one chunk; `now` stamps the first token."
  @spec feed(t() | nil, binary(), integer()) :: t() | nil
  def feed(nil, _bin, _now), do: nil

  # an over-long line (e.g. a base64 image in one Gemini `data:` event) is dropped up to its newline; scanning resumes
  # after it, so the small usage event that follows is still seen
  def feed(%{overflow: true} = s, bin, now) do
    case :binary.match(bin, "
") do
      :nomatch ->
        s

      {p, 1} ->
        feed(%{s | overflow: false}, binary_part(bin, p + 1, byte_size(bin) - p - 1), now)
    end
  end

  def feed(s, bin, now) do
    [first | rest] = :binary.split(bin, "\n", [:global])

    case rest do
      [] ->
        tail = s.tail <> first

        if byte_size(tail) > @max_tail,
          do: %{s | overflow: true, tail: ""},
          else: %{s | tail: tail}

      _ ->
        {lines, [tail]} = Enum.split([s.tail <> first | rest], -1)
        s = Enum.reduce(lines, %{s | tail: ""}, &line(&2, &1, now))

        if byte_size(tail) > @max_tail,
          do: %{s | overflow: true, tail: ""},
          else: %{s | tail: tail}
    end
  end

  @doc "Flushes the scanner at upstream EOF (the Gemini last event is decoded here)."
  @spec finish(t() | nil) :: t() | nil
  def finish(nil), do: nil

  def finish(%{format: :gm_gen, last: last} = s) when is_binary(last) do
    case Usage.decode(last) do
      %{} = m ->
        finish =
          case m["candidates"] do
            [%{"finishReason" => r} | _] when is_binary(r) -> r
            _ -> s.finish
          end

        %{s | usage: field(m, "usageMetadata") || s.usage, finish: finish, last: nil}

      _ ->
        %{s | last: nil}
    end
  end

  def finish(s), do: s

  @doc "Normalized usage (`Ket.AI.Usage.t()`) seen so far, or nil."
  @spec usage(t() | nil) :: Usage.t() | nil
  def usage(nil), do: nil
  def usage(s), do: Usage.normalize(s.format, s.usage)

  defp line(s, line, now) do
    line = trim_cr(line)

    case line do
      "" -> %{s | event: nil}
      "event:" <> name -> %{s | event: String.trim_leading(name)}
      "data:" <> data -> data(%{s | events: s.events + 1}, trim_space(data), now)
      _ -> s
    end
  end

  defp trim_cr(line) do
    size = byte_size(line)
    if size > 0 and :binary.last(line) == ?\r, do: binary_part(line, 0, size - 1), else: line
  end

  defp trim_space(" " <> data), do: data
  defp trim_space(data), do: data

  defp data(s, "[DONE]", _now), do: s

  defp data(%{format: :oa_chat} = s, data, now) do
    s = first_token(s, now)

    s =
      if :binary.match(data, "\"usage\":{") != :nomatch,
        do: %{s | usage: field(Usage.decode(data), "usage") || s.usage},
        else: s

    s = if f = Usage.string_after(data, "\"finish_reason\":\""), do: %{s | finish: f}, else: s
    s = if :binary.match(data, "\"error\":{") != :nomatch, do: %{s | error: true}, else: s
    %{s | out_bytes: s.out_bytes + text_bytes(data, ["\"content\":\"", "\"arguments\":\""])}
  end

  defp data(%{format: :oa_resp} = s, data, now) do
    type = s.event || Usage.string_after(data, "\"type\":\"")

    case type do
      t when t in ["response.completed", "response.incomplete", "response.failed"] ->
        r = field(Usage.decode(data), "response") || %{}
        %{s | usage: field(r, "usage") || s.usage, finish: str(r["status"]) || s.finish}

      "response.output_text.delta" ->
        s = first_token(s, now)
        %{s | out_bytes: s.out_bytes + text_bytes(data, ["\"delta\":\""])}

      "error" ->
        %{s | error: true}

      _ ->
        s
    end
  end

  defp data(%{format: :an_msg} = s, data, now),
    do: an_msg(s.event || Usage.string_after(data, "\"type\":\""), s, data, now)

  defp data(%{format: :gm_gen} = s, data, now) do
    s = first_token(s, now)
    s = if :binary.match(data, "\"error\":{") != :nomatch, do: %{s | error: true}, else: s
    # a copy: the sub-binary would keep the whole upstream chunk alive until the next event
    %{s | last: :binary.copy(data), out_bytes: s.out_bytes + text_bytes(data, ["\"text\":\""])}
  end

  # Gemini Interactions (04 §25.6) **[verify]**: `content.delta` events carry the text, `interaction.complete` the
  # interaction's usage and status
  defp data(%{format: :gm_int} = s, data, now) do
    case s.event || Usage.string_after(data, "\"event_type\":\"") do
      "content.delta" ->
        s = first_token(s, now)
        %{s | out_bytes: s.out_bytes + text_bytes(data, ["\"text\":\""])}

      "interaction.complete" ->
        i = field(Usage.decode(data), "interaction") || %{}
        %{s | usage: field(i, "usage") || s.usage, finish: str(i["status"]) || s.finish}

      "error" ->
        %{s | error: true}

      _ ->
        s
    end
  end

  defp data(s, _data, _now), do: s

  defp an_msg("message_start", s, data, _now) do
    msg = field(Usage.decode(data), "message") || %{}
    %{s | usage: Usage.merge(s.usage, field(msg, "usage"))}
  end

  defp an_msg("message_delta", s, data, _now) do
    m = Usage.decode(data) || %{}
    finish = m |> field("delta") |> then(&(&1 && str(&1["stop_reason"])))
    %{s | usage: Usage.merge(s.usage, field(m, "usage")), finish: finish || s.finish}
  end

  defp an_msg("content_block_delta", s, data, now) do
    s = first_token(s, now)
    keys = ["\"text\":\"", "\"partial_json\":\"", "\"thinking\":\""]
    %{s | out_bytes: s.out_bytes + text_bytes(data, keys)}
  end

  defp an_msg("error", s, _data, _now), do: %{s | error: true}
  defp an_msg(_type, s, _data, _now), do: s

  defp first_token(%{first_token_at: nil} = s, now), do: %{s | first_token_at: now}
  defp first_token(s, _now), do: s

  defp field(%{} = m, k), do: if(is_map(m[k]), do: m[k])
  defp field(_, _), do: nil

  defp str(v) when is_binary(v), do: v
  defp str(_), do: nil

  # bytes of every string value after one of `keys` in this event (escapes counted as written)
  defp text_bytes(data, keys) do
    data
    |> :binary.matches(keys)
    |> Enum.reduce(0, fn {p, l}, acc ->
      case Usage.string_len(data, p + l) do
        {:ok, n} -> acc + n
        :error -> acc
      end
    end)
  end
end
