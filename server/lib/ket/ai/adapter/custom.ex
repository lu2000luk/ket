defmodule Ket.AI.Adapter.Custom do
  @moduledoc """
  The `custom` apiType (04 §4.4): the provider's attached JS script converts both directions through the sync,
  request-path hooks `ai.provider.convertRequest:<slug>`, `convertResponse`, `convertStream` and the optional
  `convertError`, dispatched by `Ket.Scripts.Dispatch` (only the attached script's handler runs, `max_handlers = 1`).
  Not a `Ket.AI.Adapter` behaviour module: the hooks need the environment and the request id, so the proxy
  (`KetWeb.AI.Proxy`) calls `request/4`, `response/5`, `stream_batch/7` and `classify/6` instead of `build/3`.

    * The script sees the client's original body in its format (`clientFormat`): no IR translation, no passthrough
      scanner, no cache markers. Bodies and stream events are JSON, UTF-8 text or `{base64, contentType}`; inline
      conversion is capped at 1 MB per call (larger → `400 unsupported_feature`).
    * Fail closed: a script error, timeout or invalid result is `502 provider_script_failed` (convertError fails
      open to the default classification of `Ket.AI.Adapter.classify/3`). No deployed handler in the environment:
      `503 no_healthy_target`.
    * `{{apiKey}}` in the returned (and the provider's static) header values is substituted after the hook, so the
      key never enters the isolate. The caller's Ket credentials are never in `ctx.request.headers`. The replace is
      blind: a script that copies a client-controlled string into a header lets the client name `{{apiKey}}` there.
    * Usage: the script's `AiUsageReport` (`inputTokens` = uncached input, as the IR's `input`; an all-zero report
      counts as none; tokens clamped to the UInt32 columns); without one the proxy reads the usage of the converted
      client-format body, else estimates (`usage_estimated`).
    * Streams: `convertStream` gets coalesced batches of upstream events (SSE parsed by `sse/2`; other bodies as
      complete lines by `lines/2`, newline kept), the previous call's `state` (≤ 4 KB) and `final`; its `emit` events
      are framed for the client. `request.body` is the client body on the first call and `null` after it. A
      provider without `supports_stream` (or without a deployed `convertStream`) answers streaming clients with one
      stream synthesized from the converted non-stream response (`synthesize/2`).

  Deploy validation (`check_deploy/3`, run by `Ket.Scripts.Deployments` through `config :ket,
  Ket.Scripts.Deployments, deploy_checks:`): a script attached to a custom provider must register
  `convertRequest` and `convertResponse` for its slug, and `convertStream` when the provider sets
  `supports_stream`. `.background` registrations are rejected by the hook catalog (`no_background`).
  """
  import Ecto.Query

  alias Ket.AI.{Adapter, Attempt, Provider, ProviderRow, Providers, Redacted}
  alias Ket.{Error, Repo}
  alias Ket.Scripts.{Dispatch, Replay, Store}

  @max_inline 1_048_576
  @max_state 4_096
  @max_batch_events 64
  @max_batch_bytes 262_144
  @default_batch_ms 25
  # the UInt32 token columns of ai_requests; costs stay JSON-safe integers
  @max_tokens 4_294_967_295
  @max_cost 9_007_199_254_740_991

  @client_formats %{
    oa_chat: "openai.chat",
    oa_resp: "openai.responses",
    an_msg: "anthropic.messages",
    gm_gen: "gemini.generate"
  }
  @formats_by_name Map.new(@client_formats, fn {k, v} -> {v, k} end)

  # the caller's Ket credentials never reach the script
  @private_headers ~w(authorization x-api-key x-goog-api-key api-key cookie proxy-authorization ket-user-token)
  # set by Ket or the transport
  @reserved_headers ~w(host content-length transfer-encoding connection keep-alive upgrade te trailer
    proxy-authorization proxy-connection expect)
  @methods ~w(GET POST DELETE)
  @token ~r/\A[!#$%&'*+.^_`|~0-9A-Za-z-]{1,128}\z/

  # verdict codes a script may name; anything else keeps the status-derived code
  @verdict_codes %{
    "provider_auth_failed" => :provider_auth_failed,
    "rate_limited" => :rate_limited,
    "context_length_exceeded" => :context_length_exceeded,
    "upstream_error" => :upstream_error,
    "upstream_timeout" => :upstream_timeout,
    "unsupported_feature" => :unsupported_feature,
    "invalid_input" => :invalid_input
  }
  @actions %{"retry" => :retry, "fallback" => :fallback, "fatal" => :fatal}

  @doc "The inline conversion cap (bytes per call)."
  def max_inline, do: @max_inline

  @doc "The hook id of conversion `name` (`convertRequest`, …) for `provider`."
  @spec hook(Provider.t() | String.t(), String.t()) :: String.t()
  def hook(%Provider{slug: slug}, name), do: hook(slug, name)
  def hook(slug, name) when is_binary(slug), do: "ai.provider.#{name}:#{slug}"

  @doc "The script-facing name of ingress format `format` (03 §7 `AiClientFormat`)."
  def client_format(format), do: Map.fetch!(@client_formats, format)

  @doc "Whether a custom provider's script takes ingress format `format`."
  def client_format?(format), do: Map.has_key?(@client_formats, format)

  @doc "The script-facing names of the formats a custom provider takes."
  def client_formats, do: @client_formats |> Map.values() |> Enum.sort()

  @doc "The ingress format of a script-facing name, `:error` when unknown."
  def format_of(name), do: Map.fetch(@formats_by_name, name)

  @doc "The coalescing window of a streaming provider (`settings.stream_batch_ms`, default 25 ms, max 250)."
  def batch_ms(%Provider{settings: s}) do
    case s["stream_batch_ms"] do
      n when is_integer(n) and n in 1..250 -> n
      _ -> @default_batch_ms
    end
  end

  @doc "Flush a pending batch now: 64 events or 256 KB."
  def batch_full?(n, bytes), do: n >= @max_batch_events or bytes >= @max_batch_bytes

  @doc """
  Whether `provider` converts streams in `env_id`: `settings.supports_stream` and a deployed `convertStream` of its
  script. Otherwise streaming clients get a synthesized stream.
  """
  @spec streams?(String.t(), Provider.t()) :: boolean()
  def streams?(env_id, %Provider{} = p) do
    p.settings["supports_stream"] == true and
      Enum.any?(
        Dispatch.handlers(env_id, hook(p, "convertStream")),
        &(&1[:script_id] == p.script_id)
      )
  end

  # --- ctx --------------------------------------------------------------------------------------------------------

  @doc """
  The `AiProviderContext` of one attempt (03 §7): provider, operation, clientFormat, model and the client's original
  request (`raw` decoded, the caller's credentials stripped from its headers).
  """
  @spec ctx(Provider.t(), Attempt.t(), binary() | term(), String.t()) :: map()
  def ctx(%Provider{} = p, %Attempt{} = a, raw, env_id) do
    body = if is_binary(raw), do: payload_in(raw, "application/json"), else: raw

    %{
      "env" => %{"id" => env_id},
      "provider" => %{
        "id" => p.id,
        "slug" => p.slug,
        "baseUrl" => p.base_url,
        "settings" => p.settings || %{}
      },
      "operation" => operation(a.op),
      "clientFormat" => client_format(a.format),
      "model" => %{"kind" => "chat", "upstreamModel" => a.upstream_model},
      "request" => %{
        "body" => body,
        "stream" => a.stream,
        "headers" => client_headers(a.client_headers)
      }
    }
  end

  defp operation(:chat), do: "chat"
  defp operation(op) when is_binary(op), do: op
  defp operation(op), do: Atom.to_string(op)

  defp client_headers(headers) do
    for {k, v} <- headers,
        k = String.downcase(k),
        k not in @private_headers,
        into: %{},
        do: {k, v}
  end

  @doc """
  A body as a script sees it (`AiPayload`): decoded JSON when `content_type` says JSON (or is absent) and it parses,
  else UTF-8 text, else `{base64, contentType}`.
  """
  @spec payload_in(binary(), String.t() | nil) :: term()
  def payload_in(bin, content_type) do
    json? = content_type == nil or String.contains?(content_type, "json")

    with true <- json?,
         {:ok, v} <- Jason.decode(bin) do
      v
    else
      _ ->
        if String.valid?(bin),
          do: bin,
          else: %{
            "base64" => Base.encode64(bin),
            "contentType" => content_type || "application/octet-stream"
          }
    end
  end

  # --- the hooks --------------------------------------------------------------------------------------------------

  @doc """
  Runs conversion hook `name` of `provider`'s script in `env_id` with `ctx`: `{:ok, result}`, `:none` (no deployed
  handler of that script) or `{:error, provider_script_failed}`.
  """
  @spec invoke(String.t(), Provider.t(), String.t(), map(), String.t()) ::
          {:ok, term()} | :none | {:error, Error.t()}
  def invoke(env_id, %Provider{} = p, name, ctx, rid) do
    opts = [trigger_id: rid, request_id: rid, script_id: p.script_id]

    case Dispatch.run(env_id, hook(p, name), fn -> ctx end, opts) do
      {:ok, %{results: [r | _]}} -> {:ok, r}
      {:ok, %{failures: [f | _]}} -> {:error, failed(p, name, f.status)}
      {:ok, _} -> {:error, failed(p, name, "returned nothing")}
      :none -> :none
      {:error, %Error{details: d}} -> {:error, failed(p, name, d[:status] || "error")}
    end
  end

  @doc "The `provider_script_failed` error of hook `name`."
  def failed(p, name, status),
    do:
      Error.new(
        :provider_script_failed,
        "the conversion script of provider #{p.slug} failed in #{name} (#{status})",
        %{hook: name, status: to_string(status)}
      )

  @doc "convertRequest → the upstream request (`Ket.AI.Adapter.request/0`), `{{apiKey}}` substituted."
  @spec request(String.t(), Provider.t(), map(), String.t()) ::
          {:ok, Adapter.request()} | {:error, Error.t()}
  def request(env_id, p, ctx, rid) do
    case invoke(env_id, p, "convertRequest", ctx, rid) do
      {:ok, r} ->
        to_request(p, r, ctx["request"]["stream"], :substitute)

      :none ->
        {:error,
         Error.new(
           :no_healthy_target,
           "custom provider #{p.slug} has no deployed conversion script in this environment"
         )}

      {:error, _} = e ->
        e
    end
  end

  @doc "convertResponse of a complete upstream response (`upstream`: status, headers list, body binary)."
  @spec response(String.t(), Provider.t(), map(), map(), String.t()) ::
          {:ok, map()} | {:error, Error.t()}
  def response(env_id, p, ctx, upstream, rid) do
    case invoke(env_id, p, "convertResponse", with_upstream(ctx, upstream), rid) do
      {:ok, r} -> with_failure(to_response(r), p, "convertResponse")
      :none -> {:error, failed(p, "convertResponse", "not deployed")}
      {:error, _} = e -> e
    end
  end

  @doc """
  convertStream of one batch of upstream `events` with the previous `state`: `{:ok, %{frames, state, usage}}`.
  """
  @spec stream_batch(String.t(), Provider.t(), map(), [map()], term(), boolean(), String.t()) ::
          {:ok, map()} | {:error, Error.t()}
  def stream_batch(env_id, p, ctx, events, state, final, rid) do
    ctx = Map.merge(ctx, %{"events" => events, "state" => state, "final" => final})

    case invoke(env_id, p, "convertStream", ctx, rid) do
      {:ok, r} -> with_failure(to_stream(r), p, "convertStream")
      :none -> {:error, failed(p, "convertStream", "not deployed")}
      {:error, _} = e -> e
    end
  end

  @doc """
  The verdict on an upstream error (04 §7.7): convertError when the script has it (fail open), else the default
  classification. Returns `{action, %Ket.Error{}, retry_after_ms}`; the error carries the client-facing code and
  status (the upstream's 4xx status, 502 for 5xx and auth failures, 429 for rate limits).
  """
  @spec classify(String.t(), Provider.t(), map(), map(), String.t()) ::
          {:retry | :fallback | :fatal, Error.t(), non_neg_integer() | nil}
  def classify(env_id, p, ctx, upstream, rid) do
    default = Adapter.classify(upstream.status, upstream.headers, upstream.body)

    case invoke(env_id, p, "convertError", with_upstream(ctx, upstream), rid) do
      {:ok, %{} = v} -> verdict(p, upstream.status, v, default)
      _ -> verdict(p, upstream.status, %{}, default)
    end
  end

  @doc false
  def verdict(p, status, v, {d_action, d_code, d_ms}) do
    code = Map.get(@verdict_codes, v["code"], d_code)
    details = %{upstream_status: status, own_message: v["message"] not in [nil, ""]}
    e = Error.new(code, verdict_message(p, status, v["message"]), details)

    {Map.get(@actions, v["action"], d_action), %{e | status: client_status(code, status, e)},
     retry_ms(v["retryAfterMs"], d_ms)}
  end

  defp retry_ms(n, _default) when is_integer(n) and n >= 0, do: min(n, 60_000)
  defp retry_ms(_, default), do: default

  defp verdict_message(_p, _status, m) when is_binary(m) and m != "", do: String.slice(m, 0, 500)
  defp verdict_message(p, status, _), do: "provider #{p.slug} answered #{status}"

  # a provider 4xx keeps its status; 5xx and auth failures are Ket's 502
  defp client_status(:rate_limited, _status, _e), do: 429
  defp client_status(:upstream_error, status, _e) when status in 400..499, do: status
  defp client_status(_code, _status, e), do: e.status

  defp with_upstream(ctx, %{status: s, headers: h, body: b}) do
    hs = Map.new(h, fn {k, v} -> {String.downcase(k), v} end)

    Map.put(ctx, "upstream", %{
      "status" => s,
      "headers" => hs,
      "body" => payload_in(b, hs["content-type"])
    })
  end

  defp with_failure({:ok, _} = ok, _p, _name), do: ok

  defp with_failure({:error, msg}, p, name),
    do: {:error, %{failed(p, name, "invalid_result") | message: "#{name} of #{p.slug}: #{msg}"}}

  # --- result validation (shared with ai_providers.simulate_convert) -----------------------------------------------

  @doc """
  An `AiUpstreamRequest` → `{:ok, request}`. `key_mode` `:substitute` puts the provider's key into `{{apiKey}}`
  placeholders; `:keep` leaves them (the dry run never shows the key).
  """
  @spec to_request(Provider.t(), term(), boolean(), :substitute | :keep) ::
          {:ok, Adapter.request()} | {:error, Error.t()}
  def to_request(%Provider{} = p, %{} = r, stream, key_mode) do
    result =
      with {:ok, method} <- method(r["method"]),
           {:ok, url} <- url(p.base_url, r["url"]),
           {:ok, {body, ctype}} <- payload_out(r["body"]),
           {:ok, script_headers} <- headers(r["headers"]) do
        sub = substituter(p, key_mode)
        static = Enum.map(p.headers || %{}, fn {k, v} -> {String.downcase(k), sub.(v)} end)
        script = Enum.map(script_headers, fn {k, v} -> {k, sub.(v)} end)
        accept = if stream, do: "text/event-stream", else: "application/json"
        ctype = if ctype && body != "", do: [{"content-type", ctype}], else: []

        {:ok,
         %{
           method: method,
           url: url,
           headers: merge_headers([[{"accept", accept} | ctype], static, script]),
           body: body
         }}
      end

    script_error(result, p, "convertRequest")
  end

  def to_request(p, _r, _stream, _mode),
    do: script_error({:error, "the result is not an object"}, p, "convertRequest")

  defp substituter(p, :substitute) do
    key = Redacted.value(p.api_key) || ""
    &String.replace(&1, "{{apiKey}}", key)
  end

  defp substituter(_p, :keep), do: & &1

  defp script_error({:error, msg}, p, name) when is_binary(msg),
    do: {:error, %{failed(p, name, "invalid_result") | message: "#{name} of #{p.slug}: #{msg}"}}

  defp script_error(other, _p, _name), do: other

  # later lists win per header name
  defp merge_headers(lists) do
    lists
    |> Enum.concat()
    |> Enum.reverse()
    |> Enum.uniq_by(&elem(&1, 0))
    |> Enum.reverse()
  end

  @doc "An `AiClientResponse` → `{:ok, %{status, headers, body, usage}}` or `{:error, message}`."
  @spec to_response(term()) :: {:ok, map()} | {:error, String.t()}
  def to_response(%{} = r) do
    with {:ok, status} <- status(r["status"]),
         {:ok, {body, ctype}} <- payload_out(r["body"]),
         {:ok, hs} <- headers(r["headers"]),
         {:ok, usage} <- usage(r["usage"]) do
      hs = if ctype, do: merge_headers([[{"content-type", ctype}], hs]), else: hs
      {:ok, %{status: status, headers: hs, body: body, usage: usage}}
    end
  end

  def to_response(_), do: {:error, "the result is not an object"}

  @doc """
  An `AiStreamResult` → `{:ok, %{frames: iodata, events: n, state, usage, error}}` or `{:error, message}`: each
  emit `{event?, data}` becomes an SSE frame, `{base64}` its raw bytes. `error` (`{code?, message?}`) says the upstream
  failed mid-stream (the script already emitted the client's error event): Ket ends the stream and records the failure.
  """
  @spec to_stream(term()) :: {:ok, map()} | {:error, String.t()}
  def to_stream(%{} = r) do
    with {:ok, frames} <- frames(r["emit"]),
         :ok <- state_size(r["state"]),
         {:ok, usage} <- usage(r["usage"]),
         {:ok, error} <- stream_error(r["error"]) do
      {:ok,
       %{frames: frames, events: length(frames), state: r["state"], usage: usage, error: error}}
    end
  end

  def to_stream(_), do: {:error, "the result is not an object"}

  defp method(nil), do: {:ok, "POST"}
  defp method(m) when m in @methods, do: {:ok, m}
  defp method(_), do: {:error, "method must be GET, POST or DELETE"}

  defp url(base, nil), do: {:ok, base}

  defp url(base, u) when is_binary(u) and byte_size(u) <= 8_192 do
    cond do
      String.match?(u, ~r/[\s\x00-\x1f]/) -> {:error, "url has whitespace or control characters"}
      String.starts_with?(u, ["http://", "https://"]) -> {:ok, u}
      String.starts_with?(u, ["/", "?"]) -> {:ok, Adapter.join(base, u)}
      true -> {:ok, Adapter.join(base, "/" <> u)}
    end
  end

  defp url(_base, _u), do: {:error, "url must be a string"}

  defp status(nil), do: {:ok, 200}
  defp status(s) when is_integer(s) and s in 200..599, do: {:ok, s}
  defp status(_), do: {:error, "status must be an integer from 200 to 599"}

  # {bytes, content_type}
  defp payload_out(nil), do: {:ok, {"", nil}}

  defp payload_out(%{"base64" => b, "contentType" => ct} = m)
       when is_binary(b) and is_binary(ct) and map_size(m) == 2 do
    with true <- header_value?(ct),
         {:ok, bin} <- Base.decode64(b, ignore: :whitespace) do
      {:ok, {bin, ct}}
    else
      _ -> {:error, "body.base64 is not valid base64 (or contentType is not a header value)"}
    end
  end

  defp payload_out(b) when is_binary(b), do: {:ok, {b, "text/plain; charset=utf-8"}}
  defp payload_out(v), do: {:ok, {Jason.encode!(v), "application/json"}}

  defp headers(nil), do: {:ok, []}

  defp headers(%{} = h) when map_size(h) <= 64 do
    Enum.reduce_while(h, {:ok, []}, fn
      {k, v}, {:ok, acc} when is_binary(k) and is_binary(v) ->
        name = String.downcase(k)

        cond do
          not Regex.match?(@token, k) -> {:halt, {:error, "header name #{inspect(k)} is invalid"}}
          name in @reserved_headers -> {:halt, {:error, "header #{name} is set by Ket"}}
          not header_value?(v) -> {:halt, {:error, "header #{name} has a line break"}}
          true -> {:cont, {:ok, [{name, v} | acc]}}
        end

      _, _ ->
        {:halt, {:error, "headers must map strings to strings"}}
    end)
    |> case do
      {:ok, l} -> {:ok, Enum.reverse(l)}
      e -> e
    end
  end

  defp headers(_), do: {:error, "headers must be an object of at most 64 strings"}

  defp header_value?(v),
    do: byte_size(v) <= 8_192 and not String.contains?(v, ["\r", "\n", <<0>>])

  defp frames(nil), do: {:ok, []}

  defp frames(list) when is_list(list) do
    Enum.reduce_while(list, {:ok, []}, fn e, {:ok, acc} ->
      case frame(e) do
        {:ok, f} -> {:cont, {:ok, [f | acc]}}
        {:error, _} = err -> {:halt, err}
      end
    end)
    |> case do
      {:ok, l} -> {:ok, Enum.reverse(l)}
      e -> e
    end
  end

  defp frames(_), do: {:error, "emit must be a list"}

  defp frame(%{"base64" => b}) when is_binary(b) do
    case Base.decode64(b, ignore: :whitespace) do
      {:ok, bin} -> {:ok, bin}
      :error -> {:error, "an emit event has invalid base64"}
    end
  end

  defp frame(%{"data" => d} = e) when is_binary(d) do
    case e["event"] do
      nil ->
        {:ok, sse_frame(nil, d)}

      ev when is_binary(ev) and ev != "" ->
        if header_value?(ev),
          do: {:ok, sse_frame(ev, d)},
          else: {:error, "an emit event name has a line break"}

      _ ->
        {:error, "emit event must be a string"}
    end
  end

  defp frame(_), do: {:error, "an emit event needs data (string) or base64"}

  @doc "One SSE frame (`data` split on newlines)."
  def sse_frame(nil, data), do: [data_lines(data), "\n"]
  def sse_frame(ev, data), do: ["event: ", ev, "\n", data_lines(data), "\n"]

  defp data_lines(data),
    do: data |> String.split(~r/\r\n|\r|\n/) |> Enum.map(&["data: ", &1, "\n"])

  defp stream_error(nil), do: {:ok, nil}

  defp stream_error(%{} = e) do
    code = Map.get(@verdict_codes, e["code"], :upstream_error)

    msg =
      if is_binary(e["message"]) and e["message"] != "", do: String.slice(e["message"], 0, 500)

    {:ok, Error.new(code, msg || "the provider failed mid-stream", %{own_message: msg != nil})}
  end

  defp stream_error(_), do: {:error, "error must be an object {code?, message?}"}

  defp state_size(nil), do: :ok

  defp state_size(s) do
    if byte_size(Jason.encode!(s)) <= @max_state,
      do: :ok,
      else: {:error, "state is over #{@max_state} bytes"}
  end

  @doc """
  An `AiUsageReport` → the IR usage map (`Ket.AI.Usage.t/0`) plus the non-token units it reports (`images_out`,
  `audio_seconds_in`, `audio_seconds_out`, `video_seconds`, `input_chars`, `search_units`); nil stays nil.
  """
  @spec usage(term()) :: {:ok, map() | nil} | {:error, String.t()}
  def usage(nil), do: {:ok, nil}

  def usage(%{} = u) do
    base = %{
      input: tokens(u["inputTokens"]),
      output: tokens(u["outputTokens"]),
      cache_read: tokens(u["cacheReadTokens"]),
      cache_write_5m: tokens(u["cacheWriteTokens"]),
      cache_write_1h: 0,
      reasoning: tokens(u["reasoningTokens"]),
      upstream_cost_micros:
        case u["costMicros"] do
          n when is_number(n) and n >= 0 -> n |> min(@max_cost) |> round()
          _ -> nil
        end
    }

    units =
      for {k, field} <- [
            {"images", :images_out},
            {"audioSecondsIn", :audio_seconds_in},
            {"audioSecondsOut", :audio_seconds_out},
            {"videoSeconds", :video_seconds},
            {"inputChars", :input_chars},
            {"searchUnits", :search_units}
          ],
          is_number(u[k]) and u[k] >= 0,
          into: %{},
          do: {field, min(u[k], @max_tokens)}

    # wrong field names map to zeros: that is no report, the proxy estimates (04 §4.4)
    if base.input + base.output + base.cache_read + base.cache_write_5m + base.reasoning == 0 and
         units == %{} and base.upstream_cost_micros == nil,
       do: {:ok, nil},
       else: {:ok, Map.merge(base, units)}
  end

  def usage(_), do: {:error, "usage must be an object"}

  defp tokens(n) when is_integer(n) and n >= 0, do: min(n, @max_tokens)
  defp tokens(n) when is_float(n) and n >= 0, do: n |> min(@max_tokens) |> round()
  defp tokens(_), do: 0

  # --- upstream stream events --------------------------------------------------------------------------------------

  @doc """
  Parses SSE: `buffer` (the incomplete tail of the previous chunks) plus `chunk` → `{events, tail}`, events as
  `%{"event"?, "data"}` (multi-line data joined with newlines; comments, `id` and `retry` dropped). Lines end in
  CRLF, LF or CR. The tail is kept LF-normalized (plus a held-back trailing CR, maybe half a CRLF), so each chunk
  is normalized and scanned once, not the whole tail again.
  """
  @spec sse(binary(), binary()) :: {[map()], binary()}
  def sse(tail, chunk) do
    {norm, cr} = held_cr(tail)
    {new, carry} = held_cr(cr <> chunk)
    data = norm <> String.replace(new, ~r/\r\n?/, "\n")
    from = max(byte_size(norm) - 1, 0)

    case :binary.match(data, "\n\n", scope: {from, byte_size(data) - from}) do
      :nomatch ->
        {[], data <> carry}

      _ ->
        {complete, [rest]} = data |> String.split("\n\n") |> Enum.split(-1)
        {Enum.flat_map(complete, &sse_event/1), rest <> carry}
    end
  end

  defp held_cr(bin) do
    if String.ends_with?(bin, "\r"),
      do: {binary_part(bin, 0, byte_size(bin) - 1), "\r"},
      else: {bin, ""}
  end

  @doc """
  Splits a non-SSE upstream stream (NDJSON, JSON lines, text) into complete lines: `tail` plus `chunk` →
  `{events, tail}`, each line with its `\n` as one `raw_event/1`, so concatenating them is the stream and no event
  splits a UTF-8 codepoint of a text stream.
  """
  @spec lines(binary(), binary()) :: {[map()], binary()}
  def lines(tail, chunk) do
    case :binary.match(chunk, "\n") do
      :nomatch ->
        {[], tail <> chunk}

      _ ->
        {complete, [rest]} = (tail <> chunk) |> String.split("\n") |> Enum.split(-1)
        {Enum.map(complete, &raw_event(&1 <> "\n")), rest}
    end
  end

  @doc "The events of the tail left when the upstream stream ended (`sse?`: an SSE stream)."
  @spec rest(boolean(), binary()) :: [map()]
  def rest(true, tail), do: tail |> sse("\n\n") |> elem(0)
  def rest(false, ""), do: []
  def rest(false, tail), do: [raw_event(tail)]

  defp sse_event(block) do
    {ev, data} =
      block
      |> String.split("\n")
      |> Enum.reduce({nil, []}, fn
        "event:" <> name, {_, d} -> {String.trim_leading(name), d}
        "data:" <> line, {e, d} -> {e, [strip_one(line) | d]}
        _, acc -> acc
      end)

    case {ev, data} do
      {nil, []} -> []
      {nil, d} -> [%{"data" => d |> Enum.reverse() |> Enum.join("\n")}]
      {e, d} -> [%{"event" => e, "data" => d |> Enum.reverse() |> Enum.join("\n")}]
    end
  end

  defp strip_one(" " <> rest), do: rest
  defp strip_one(line), do: line

  @doc "A non-SSE upstream line as one event: UTF-8 text in `data`, else `base64`."
  def raw_event(bin) do
    if String.valid?(bin), do: %{"data" => bin}, else: %{"base64" => Base.encode64(bin)}
  end

  # --- synthesized streams ----------------------------------------------------------------------------------------

  @doc """
  One client stream in `format`'s framing built from a complete converted response body (04 §4.4: streaming
  clients of a provider without `convertStream`; `ket-warning: stream_synthesized`).
  """
  @spec synthesize(atom(), binary()) :: iodata()
  def synthesize(format, body) do
    case Jason.decode(body) do
      {:ok, %{} = m} -> events(format, m)
      _ -> [sse_frame(nil, body)]
    end
  end

  defp events(:oa_chat, m) do
    head = Map.take(m, ["id", "created", "model", "system_fingerprint"])

    chunk = fn choices, extra ->
      json_frame(
        nil,
        head
        |> Map.merge(extra)
        |> Map.merge(%{"object" => "chat.completion.chunk", "choices" => choices})
      )
    end

    choices = List.wrap(m["choices"])

    deltas =
      for c <- choices, is_map(c) do
        msg = c["message"] || %{}

        delta =
          msg
          |> Map.take(["role", "content", "refusal", "reasoning", "reasoning_content"])
          |> Map.put_new("role", "assistant")
          |> with_tool_calls(msg["tool_calls"])

        %{"index" => c["index"] || 0, "delta" => delta, "finish_reason" => nil}
      end

    finals =
      for c <- choices,
          is_map(c),
          do: %{"index" => c["index"] || 0, "delta" => %{}, "finish_reason" => c["finish_reason"]}

    usage = if is_map(m["usage"]), do: [chunk.([], %{"usage" => m["usage"]})], else: []
    [chunk.(deltas, %{}), chunk.(finals, %{})] ++ usage ++ ["data: [DONE]\n\n"]
  end

  defp events(:an_msg, m) do
    usage = if is_map(m["usage"]), do: m["usage"], else: %{}
    blocks = List.wrap(m["content"])

    start =
      json_frame("message_start", %{
        "type" => "message_start",
        "message" =>
          m
          |> Map.merge(%{"content" => [], "stop_reason" => nil, "stop_sequence" => nil})
          |> Map.put("usage", Map.put(usage, "output_tokens", 0))
      })

    content =
      for {b, i} <- Enum.with_index(blocks), is_map(b) do
        {empty, delta} = an_block(b)

        [
          json_frame("content_block_start", %{
            "type" => "content_block_start",
            "index" => i,
            "content_block" => empty
          }),
          if(delta,
            do:
              json_frame("content_block_delta", %{
                "type" => "content_block_delta",
                "index" => i,
                "delta" => delta
              }),
            else: []
          ),
          json_frame("content_block_stop", %{"type" => "content_block_stop", "index" => i})
        ]
      end

    [
      start,
      content,
      json_frame("message_delta", %{
        "type" => "message_delta",
        "delta" => %{"stop_reason" => m["stop_reason"], "stop_sequence" => m["stop_sequence"]},
        "usage" => %{"output_tokens" => usage["output_tokens"] || 0}
      }),
      json_frame("message_stop", %{"type" => "message_stop"})
    ]
  end

  # Gemini streams are a sequence of whole GenerateContentResponse objects: one is a valid stream
  defp events(:gm_gen, m), do: [json_frame(nil, m)]

  defp events(:oa_resp, m) do
    items = List.wrap(m["output"])

    created =
      json_frame("response.created", %{
        "type" => "response.created",
        "response" => Map.merge(m, %{"status" => "in_progress", "output" => []})
      })

    body =
      for {item, i} <- Enum.with_index(items), is_map(item) do
        texts =
          for {part, j} <- Enum.with_index(List.wrap(item["content"])),
              is_map(part) and part["type"] == "output_text" and is_binary(part["text"]),
              do:
                json_frame("response.output_text.delta", %{
                  "type" => "response.output_text.delta",
                  "item_id" => item["id"],
                  "output_index" => i,
                  "content_index" => j,
                  "delta" => part["text"]
                })

        [
          json_frame("response.output_item.added", %{
            "type" => "response.output_item.added",
            "output_index" => i,
            "item" =>
              Map.merge(item, if(item["type"] == "message", do: %{"content" => []}, else: %{}))
          }),
          texts,
          json_frame("response.output_item.done", %{
            "type" => "response.output_item.done",
            "output_index" => i,
            "item" => item
          })
        ]
      end

    [
      created,
      body,
      json_frame("response.completed", %{"type" => "response.completed", "response" => m})
    ]
  end

  defp with_tool_calls(delta, [_ | _] = calls),
    do:
      Map.put(
        delta,
        "tool_calls",
        calls |> Enum.with_index() |> Enum.map(fn {t, i} -> Map.put(t, "index", i) end)
      )

  defp with_tool_calls(delta, _), do: delta

  defp an_block(%{"type" => "text"} = b),
    do: {%{"type" => "text", "text" => ""}, %{"type" => "text_delta", "text" => b["text"] || ""}}

  defp an_block(%{"type" => "thinking"} = b),
    do:
      {%{"type" => "thinking", "thinking" => ""},
       %{"type" => "thinking_delta", "thinking" => b["thinking"] || ""}}

  defp an_block(%{"type" => t} = b) when t in ["tool_use", "server_tool_use"],
    do:
      {Map.put(b, "input", %{}),
       %{"type" => "input_json_delta", "partial_json" => Jason.encode!(b["input"] || %{})}}

  defp an_block(b), do: {b, nil}

  defp json_frame(ev, m), do: sse_frame(ev, Jason.encode!(m))

  # --- dry run (ai_providers.simulate_convert) ----------------------------------------------------------------------

  @doc """
  The dry run of 04 §4.4: runs the provider's conversion hooks on sample bodies on the sandbox pool
  (`Ket.Scripts.Replay`, `dryRun`, mocked bridge) without calling the provider. `target` is the project scope with
  `env_id`; `input`: `body` (the client request), `client_format` (default `openai.chat`), `model` (upstream model,
  default the body's), `stream`, `headers`, and optionally `upstream` (`{status, headers, body}`: convertResponse,
  or convertError when status ≥ 400), `upstream_events` (+ `state`, `final`: convertStream), `version_id`,
  `mocks`, `deadline_ms`. The produced request keeps `{{apiKey}}` placeholders.
  """
  @spec simulate(map(), String.t(), map()) :: {:ok, map()} | {:error, Error.t()}
  def simulate(%{env_id: env_id} = target, provider_id, input) when is_binary(env_id) do
    with {:ok, %{row: row}} <- Providers.get(target, provider_id),
         :ok <- custom_row(row),
         {:ok, script} <- Store.get_script(row.project_id, row.script_id),
         {:ok, format} <- sim_format(input[:client_format] || "openai.chat") do
      p = %Provider{
        id: row.id,
        org_id: row.org_id,
        project_id: row.project_id,
        owner: :project,
        slug: row.slug,
        name: row.name,
        base_url: row.base_url,
        api_type: :custom,
        script_id: row.script_id,
        headers: row.headers || %{},
        settings: row.settings || %{}
      }

      body = input[:body]
      stream = input[:stream] == true

      a = %Attempt{
        format: format,
        upstream_model: input[:model] || upstream_model(body, row.slug),
        stream: stream,
        client_headers:
          Enum.map(input[:headers] || %{}, fn {k, v} -> {to_string(k), to_string(v)} end)
      }

      base = ctx(p, a, nil, env_id) |> put_in(["request", "body"], stringify(body))
      sim = %{target: target, p: p, script: script.slug, input: input, steps: []}

      sim
      |> sim_request(base, stream)
      |> sim_upstream(base, input[:upstream])
      |> sim_stream(base, input[:upstream_events])
      |> then(fn s ->
        {:ok,
         %{
           request: s[:request],
           response: s[:response],
           verdict: s[:verdict],
           stream: s[:stream],
           steps: Enum.reverse(s.steps)
         }}
      end)
    end
  end

  def simulate(_target, _id, _input),
    do:
      {:error,
       Error.new(
         :invalid_input,
         "env_id is required: the script runs as deployed in that environment"
       )}

  defp custom_row(%{api_type: :custom}), do: :ok

  defp custom_row(_),
    do: {:error, Error.new(:invalid_input, "simulate_convert is for custom providers")}

  defp sim_format(name) do
    case format_of(name) do
      {:ok, f} ->
        {:ok, f}

      :error ->
        {:error,
         Error.new(
           :invalid_input,
           "client_format must be one of #{Enum.join(Map.values(@client_formats), ", ")}"
         )}
    end
  end

  defp upstream_model(%{"model" => m}, slug) when is_binary(m),
    do: String.replace_prefix(m, slug <> "/", "")

  defp upstream_model(%{model: m}, slug) when is_binary(m),
    do: upstream_model(%{"model" => m}, slug)

  defp upstream_model(_body, _slug), do: ""

  defp sim_request(sim, base, stream) do
    case replay(sim, "convertRequest", base) do
      {:ok, r, sim} ->
        case to_request(sim.p, r, stream, :keep) do
          {:ok, req} -> Map.put(sim, :request, view(req))
          {:error, e} -> fail_step(sim, e.message)
        end

      {:error, sim} ->
        sim
    end
  end

  defp sim_upstream(sim, _base, nil), do: sim

  defp sim_upstream(sim, base, up) do
    up = stringify(up)
    status = if is_integer(up["status"]), do: up["status"], else: 200
    headers = Enum.map(up["headers"] || %{}, fn {k, v} -> {String.downcase(k), to_string(v)} end)
    body = if is_binary(up["body"]), do: up["body"], else: Jason.encode!(up["body"])
    ctx = with_upstream(base, %{status: status, headers: headers, body: body})

    if status >= 400,
      do: sim_error(sim, ctx, status, headers, body),
      else: sim_response(sim, ctx)
  end

  defp sim_error(sim, ctx, status, headers, body) do
    {v, sim} =
      case replay(sim, "convertError", ctx) do
        {:ok, %{} = v, sim} -> {v, sim}
        {:ok, _, sim} -> {%{}, sim}
        {:error, sim} -> {%{}, sim}
      end

    {action, e, ms} = verdict(sim.p, status, v, Adapter.classify(status, headers, body))

    Map.put(sim, :verdict, %{
      action: Atom.to_string(action),
      code: Atom.to_string(e.code),
      status: e.status,
      message: e.message,
      retry_after_ms: ms
    })
  end

  defp sim_response(sim, ctx) do
    case replay(sim, "convertResponse", ctx) do
      {:ok, r, sim} -> response_view(sim, to_response(r))
      {:error, sim} -> sim
    end
  end

  defp response_view(sim, {:ok, out}) do
    ctype = out.headers |> List.keyfind("content-type", 0) |> header_val()

    Map.put(sim, :response, %{
      status: out.status,
      headers: Map.new(out.headers),
      body: payload_in(out.body, ctype),
      usage: out.usage
    })
  end

  defp response_view(sim, {:error, msg}), do: fail_step(sim, msg)

  defp header_val({_, v}), do: v
  defp header_val(nil), do: nil

  defp sim_stream(sim, _base, nil), do: sim

  defp sim_stream(sim, base, events) when is_list(events) do
    ctx =
      Map.merge(base, %{
        "events" => stringify(events),
        "state" => stringify(sim.input[:state]),
        "final" => Map.get(sim.input, :final, true) != false
      })

    case replay(sim, "convertStream", ctx) do
      {:ok, r, sim} ->
        case to_stream(r) do
          {:ok, out} ->
            text = IO.iodata_to_binary(out.frames)

            Map.put(sim, :stream, %{
              emit: r["emit"] || [],
              framed: if(String.valid?(text), do: text, else: Base.encode64(text)),
              state: out.state,
              usage: out.usage
            })

          {:error, msg} ->
            fail_step(sim, msg)
        end

      {:error, sim} ->
        sim
    end
  end

  defp sim_stream(sim, _base, _), do: fail_step(sim, "upstream_events must be a list")

  defp replay(sim, name, ctx) do
    input =
      Map.merge(
        %{hook: hook(sim.p, name), fixture: ctx, script: sim.script, bridge: "mock", mocks: %{}},
        Map.take(sim.input, [:version_id, :deadline_ms, :mocks])
      )

    case Replay.run(sim.target, input) do
      {:ok, out} ->
        step = %{
          hook: input.hook,
          status: out.status,
          error: error_message(out.error),
          logs: out.logs,
          wall_us: out.wall_us
        }

        replayed(%{sim | steps: [step | sim.steps]}, name, out)

      {:error, %Error{} = e} ->
        step = %{hook: input.hook, status: "error", error: e.message, logs: [], wall_us: 0}
        {:error, %{sim | steps: [step | sim.steps]}}
    end
  end

  defp replayed(sim, _name, %{status: "ok", result: r}) when r != nil, do: {:ok, r, sim}

  defp replayed(sim, name, %{status: "ok"}),
    do: {:error, fail_step(sim, "#{name} returned nothing")}

  defp replayed(sim, _name, _out), do: {:error, sim}

  defp error_message(nil), do: nil
  defp error_message(%{message: m}), do: m
  defp error_message(%{"message" => m}), do: m
  defp error_message(_), do: nil

  # marks the last step failed with `msg` (an invalid result)
  defp fail_step(%{steps: [s | rest]} = sim, msg),
    do: %{sim | steps: [%{s | status: "invalid_result", error: msg} | rest]}

  defp fail_step(sim, msg),
    do: %{sim | steps: [%{hook: nil, status: "invalid_result", error: msg, logs: [], wall_us: 0}]}

  defp view(req) do
    ctype = req.headers |> List.keyfind("content-type", 0) |> header_val()
    body = IO.iodata_to_binary(req.body)

    %{
      method: req.method,
      url: req.url,
      headers: Map.new(req.headers),
      body: if(body == "", do: nil, else: payload_in(body, ctype))
    }
  end

  defp stringify(nil), do: nil
  defp stringify(v), do: v |> Jason.encode!() |> Jason.decode!()

  # --- deploy validation -------------------------------------------------------------------------------------------

  @doc """
  Deploy check (04 §4.4 "Both directions are mandatory"): a version of `script_id` deployed to `target` (`env_id`,
  `project_id`) must register `convertRequest` and `convertResponse` for every custom provider of the project the
  script is attached to (serving that environment), and `convertStream` where the provider sets `supports_stream`.
  """
  @spec check_deploy(map(), String.t(), [String.t()]) :: :ok | {:error, Error.t()}
  def check_deploy(%{project_id: pid, env_id: env_id}, script_id, hook_ids) do
    have = MapSet.new(hook_ids)

    missing =
      from(r in ProviderRow,
        where:
          r.project_id == ^pid and r.script_id == ^script_id and r.api_type == :custom and
            is_nil(r.deleted_at) and (is_nil(r.env_id) or r.env_id == ^env_id),
        select: {r.slug, r.settings}
      )
      |> Repo.all()
      |> Enum.flat_map(fn {slug, settings} ->
        for n <- required(settings), id = hook(slug, n), not MapSet.member?(have, id), do: id
      end)

    case missing do
      [] ->
        :ok

      _ ->
        {:error,
         Error.new(
           :invalid_input,
           "this script converts for custom providers but does not register #{Enum.join(missing, ", ")}",
           %{missing_hooks: missing}
         )}
    end
  end

  def check_deploy(_target, _script_id, _hook_ids), do: :ok

  defp required(%{"supports_stream" => true}),
    do: ["convertRequest", "convertResponse", "convertStream"]

  defp required(_settings), do: ["convertRequest", "convertResponse"]
end
