defmodule Ket.Otel do
  @moduledoc """
  The OTLP/HTTP receiver for customer telemetry (12 §6.2, #235). `POST /otlp/v1/traces | logs | metrics` on the
  public listener (`KetWeb.Edge.Otlp`) hands the request here:

      key (Authorization: Bearer / x-ket-key / ?k=, before the body; a pk only for traces and logs, from the key's
      allowed origins, 1 MiB) → env settings `otel` (`Ket.Otel.Settings`) → Content-Encoding (gzip, deflate, zstd;
      10 MiB decompressed) → decode (application/x-protobuf or application/json) and normalize in a heap-capped
      process (`Ket.Otel.Decode`, `Ket.Otel.Normalize`: limits, user/session linking, the env's PII policy, DSR
      suppression) → the auth's `route` (a `ket_krm_` token: `Ket.Krm.Otlp`) → the pk rate limiter by item count →
      metric series caps (`Ket.Otel.Series`) → WAL pressure (503 + Retry-After) → `Ket.Ingest.WAL.append/2` of
      `{:otel_span | :otel_log | :otel_metric, columns}` → 200

  The `Ket.Ingest.Batcher`s of `otel_spans`, `otel_logs` and `otel_metrics` write the WAL records (same durability,
  backpressure and analytics-outage behaviour as events); `otel_traces` is their rollup. The answer has the
  request's content type: an empty `Export*ServiceResponse` when everything was accepted, else `partial_success`
  with `rejected_spans | rejected_log_records | rejected_data_points` and `error_message`.

  Collector forwarding (21 §5.2, #402, `Ket.Otel.Forward`): while the environment has enabled forward rules the
  entries carry the forwarders' mark (`fwd`), which they read from the same WAL. With the `otel` setting `store:
  forward_only` the entries are appended as `{:otel_forward, entry}`, which no batcher stores; those no forwarder
  takes (a loop, a signal without a rule) are answered 200 and counted as dropped (`Ket.Otel.Forward.refused/4`).

  Protobuf messages are the ones `opentelemetry_exporter` generates with gpb from opentelemetry-proto (already a
  dependency of #125): `#{inspect(Ket.Otel.Decode)}` names them.
  """
  use Boundary,
    deps: [
      Ket.Analytics,
      Ket.Cluster,
      Ket.Compliance,
      Ket.Error,
      Ket.Flags,
      Ket.ID,
      Ket.Ingest,
      Ket.Integrations,
      Ket.Keys,
      Ket.Live,
      Ket.Repo,
      Ket.Tenancy,
      Ket.Trace,
      Ket.Types.JSON
    ],
    exports: [
      Decode,
      Export,
      Forward,
      Forward.Item,
      Forward.Preview,
      Forward.Rule,
      Forward.Stats,
      Import,
      Metrics,
      Normalize,
      Read,
      Series,
      Settings,
      Stats,
      Tracing
    ]

  alias Ket.Error
  alias Ket.Ingest
  alias Ket.Ingest.{Decompress, EnvConfig, RateLimit, WAL, Warnings}
  alias Ket.Otel.{Decode, Forward, Normalize, Series, Settings}

  @signals ~w(traces logs metrics)a
  @max_bytes 10 * 1024 * 1024
  @pk_max_bytes 1024 * 1024
  @retry_after_wal 5
  @retry_after_pressure 30
  # decode + normalize: a deep or wide request is killed, not grown without bound. 512 MiB for a secret key's
  # ≤ 10 MiB body, 64 MiB (64× its 1 MiB body) for a browser-reachable publishable key, so concurrent pk posts
  # cannot each grow to 512 MiB
  @max_heap_words 64_000_000
  @pk_max_heap_words 8_000_000

  @type signal :: :traces | :logs | :metrics

  @typedoc """
  `signal`, `auth` (`authenticate/3`), `ip`, `content_type`, `encoding` (Content-Encoding), `body` (as read),
  `origin` (the browser's `Origin`, for a pk's allowed origins) and `via` (the `x-ket-forwarded` header: the
  environments this telemetry was already forwarded by).

  An `auth` made by another context may carry hooks: `prepare` (`fun/1` over the decoded message, run in the
  heap-capped process before it is normalized), `route` (`fun/1` over the normalized result: `{:ok, result}` or an
  error), `accepted` (`fun/1` over the result the WAL acknowledged) and `unstored` (`fun/1` over a routed result the
  WAL did not take). `Ket.Krm.Otlp` and `Ket.Cloudflare.Otel` use them.
  """
  @type request :: %{
          required(:signal) => signal(),
          required(:auth) => map(),
          required(:ip) => String.t(),
          required(:content_type) => String.t() | nil,
          required(:encoding) => String.t() | nil,
          required(:body) => binary(),
          optional(:origin) => String.t() | nil,
          optional(:via) => String.t() | nil
        }

  @doc "The signals, in path order."
  @spec signals() :: [signal()]
  def signals, do: @signals

  @doc "The largest body (compressed or not) a request may send: 10 MiB, 1 MiB for a publishable key."
  @spec max_bytes(map() | nil) :: pos_integer()
  def max_bytes(%{kind: :pk}), do: @pk_max_bytes
  def max_bytes(_auth), do: @max_bytes

  @doc """
  Checks the key before the body is read: `{:ok, auth}` (`Ket.Keys.authenticate_public/2`), 401 without a valid
  one, 403 for a publishable key on `metrics` (traces and logs only, 12 §6.2).
  """
  @spec authenticate(String.t() | nil, signal(), String.t() | nil) ::
          {:ok, map()} | {:error, Error.t()}
  def authenticate(token, signal, ip) do
    case token && Ket.Keys.authenticate_public(token, ip) do
      {:ok, %{kind: :pk}} when signal == :metrics ->
        {:error, Error.new(:forbidden, "OTLP metrics need a secret key")}

      {:ok, auth} ->
        {:ok, auth}

      _ ->
        {:error, Error.new(:unauthenticated, "missing or invalid key")}
    end
  end

  @doc """
  Runs an authenticated request: `{:ok, response_body, content_type}` (the encoded `Export*ServiceResponse`) or
  `{:error, %Ket.Error{}}` (`details.retry_after` on 429 and 503).
  """
  @spec export(request()) :: {:ok, iodata(), String.t()} | {:error, Error.t()}
  def export(%{auth: auth, signal: signal} = req) do
    with {:ok, format} <- format(req.content_type),
         {:ok, cfg} <- EnvConfig.fetch(auth.env_id),
         settings = Settings.effective(cfg.otel),
         :ok <- enabled(settings, auth),
         :ok <- origin(auth, cfg, req[:origin]),
         {:ok, data} <- decompress(req, max_bytes(auth)),
         {forward, refused} = forward(auth, cfg, signal, req),
         ctx = auth |> ctx(cfg, settings, format) |> Map.put(:forward, forward),
         {:ok, result} <- decode(auth, signal, format, data, ctx),
         {:ok, result} <- route(auth, result),
         :ok <- rate(auth, req.ip, result.items),
         result = series(auth.env_id, result, settings),
         stored? = store?(auth, settings),
         :ok <- append_result(auth, result, stored?) do
      warn(auth.env_id, signal, result)

      if refused,
        do: Forward.refused(auth.env_id, signal, refused, {length(result.entries), stored?})

      accepted(auth, result)
      {:ok, Decode.response(signal, format, result.rejected, message(result)), mime(format)}
    end
  end

  @doc "The answer of a request whose data is already stored: a full success, in the format of its `content_type`."
  @spec empty_response(signal(), String.t() | nil) ::
          {:ok, iodata(), String.t()} | {:error, Error.t()}
  def empty_response(signal, content_type) do
    with {:ok, format} <- format(content_type),
         do: {:ok, Decode.response(signal, format, 0, ""), mime(format)}
  end

  @doc "`store/3` of a metrics request (product metrics, 21 §5.4)."
  @spec store_metrics(String.t(), map()) :: :ok | {:error, Error.t()}
  def store_metrics(env_id, req), do: store(env_id, :metrics, req)

  @doc """
  Stores an OTLP/JSON request Ket made itself (product metrics, forwarding health) for `env_id`: decoded and
  normalized like a pushed one (the env's PII policy, retention) and appended to the WAL, without a key, rate limit
  or series caps (the caller bounds its series). Never forwarded, stored whatever `otel.store` says. `:ok` or
  `{:error, %Ket.Error{}}`.
  """
  @spec store(String.t(), signal(), map()) :: :ok | {:error, Error.t()}
  def store(env_id, signal, req) do
    with {:ok, cfg} <- EnvConfig.fetch(env_id),
         {:ok, msg} <- Decode.decode(signal, :json, Jason.encode!(req)) do
      ctx =
        %{env_id: env_id, kind: :sk}
        |> ctx(cfg, Settings.effective(cfg.otel), :json)
        |> Map.put(:own, true)

      append(env_id, Normalize.run(signal, msg, ctx).entries, true)
    else
      {:error, %Error{} = e} ->
        {:error, e}

      {:error, reason} ->
        {:error, Error.new(:invalid_input, "#{signal} not stored: #{inspect(reason)}")}
    end
  end

  # what the normalizer keeps for the forwarders (nil: nothing is forwarded), and why not. Telemetry this environment
  # already forwarded comes back when a destination is Ket itself or a chain of peers: it is not forwarded again
  defp forward(%{kind: :krm}, _cfg, _signal, _req), do: {nil, nil}

  defp forward(auth, %{forward: f}, signal, req) do
    via = Forward.via(req[:via])

    cond do
      Atom.to_string(signal) not in f.signals -> {nil, "unmatched"}
      Forward.loop?(via, auth.env_id) -> {nil, "loop"}
      true -> {%{raw: f.raw, via: via}, nil}
    end
  end

  defp store?(%{kind: :krm}, _settings), do: true
  defp store?(_auth, settings), do: settings["store"] != "forward_only"

  defp format("application/x-protobuf" <> _), do: {:ok, :proto}
  defp format("application/protobuf" <> _), do: {:ok, :proto}
  defp format("application/json" <> _), do: {:ok, :json}

  defp format(_),
    do:
      {:error,
       Error.new(
         :unsupported_codec,
         "content-type must be application/x-protobuf or application/json"
       )}

  defp mime(:proto), do: "application/x-protobuf"
  defp mime(:json), do: "application/json"

  # a KRM agent's OTLP mode (`Ket.Krm.Otlp`) is the resource monitor's transport, not the env's OTLP receiver
  defp enabled(_settings, %{kind: :krm}), do: :ok

  defp enabled(%{"enabled" => false}, _auth),
    do: {:error, Error.new(:forbidden, "the OTLP receiver is off for this environment")}

  defp enabled(%{"accept_publishable_keys" => false}, %{kind: :pk}),
    do: {:error, Error.new(:forbidden, "this environment accepts OTLP from secret keys only")}

  defp enabled(_settings, _auth), do: :ok

  # 02 §6.2: a publishable key's browser origins; no `Origin` (a server-side exporter) passes
  defp origin(%{kind: :pk, key_id: key_id}, cfg, origin) when is_binary(origin) do
    case get_in(cfg.keys, [key_id, :allowed_origins]) do
      nil ->
        :ok

      allowed ->
        if Ingest.origin_allowed?(allowed, origin),
          do: :ok,
          else: {:error, Error.new(:forbidden, "this origin is not allowed for this key")}
    end
  end

  defp origin(_auth, _cfg, _origin), do: :ok

  defp decompress(req, limit) do
    case Decompress.run(req.encoding, req.body, limit) do
      {:ok, data} ->
        {:ok, data}

      {:error, :payload_too_large} ->
        {:error, Error.new(:payload_too_large, "the request is larger than #{limit} bytes")}

      {:error, :unsupported_codec} ->
        {:error, Error.new(:unsupported_codec, "unsupported content-encoding")}

      {:error, _} ->
        {:error, Error.new(:invalid_frame, "the body does not decompress")}
    end
  end

  @doc "The `Ket.Otel.Normalize` context of a request of `auth` (`env_id`, `kind`); `Ket.Otel.Import` uses it too."
  def ctx(auth, cfg, settings, format) do
    %{
      env_id: auth.env_id,
      format: format,
      verified: if(auth.kind in [:sk, :krm], do: 1, else: 0),
      policy: cfg.pii_policy,
      settings: settings,
      retention: %{
        otel: retention(cfg, "otel", 14),
        otel_metrics: retention(cfg, "otel_metrics", 90)
      },
      now_ms: System.os_time(:millisecond)
    }
  end

  defp retention(cfg, kind, default) do
    case cfg.retention[kind] do
      d when is_integer(d) and d > 0 -> min(d, 0xFFFF)
      _ -> default
    end
  end

  defp heap(%{kind: :pk}), do: @pk_max_heap_words
  defp heap(_auth), do: @max_heap_words

  # in a heap-capped process: a request that would need more is refused, the node is not
  defp decode(auth, signal, format, data, ctx) do
    parent = self()
    ref = make_ref()

    {pid, mon} =
      spawn_monitor_capped(heap(auth), fn ->
        result =
          with {:ok, msg} <- Decode.decode(signal, format, data),
               do: {:ok, Normalize.run(signal, prepare(auth, msg), ctx)}

        send(parent, {ref, result})
      end)

    receive do
      {^ref, result} ->
        Process.demonitor(mon, [:flush])
        decoded(result)

      {:DOWN, ^mon, _, ^pid, _} ->
        {:error, Error.new(:payload_too_large, "the request is too large or too deeply nested")}
    end
  end

  defp spawn_monitor_capped(heap, fun),
    do:
      :erlang.spawn_opt(fun, [
        :monitor,
        {:max_heap_size, %{size: heap, kill: true, error_logger: false}}
      ])

  defp decoded({:ok, result}), do: {:ok, result}

  defp decoded({:error, reason}),
    do: {:error, Error.new(:invalid_frame, "the body is not a valid OTLP request: #{reason}")}

  # an auth's own routing of the normalized request (a KRM token: `Ket.Krm.Otlp` into the KRM tables)
  defp route(%{route: fun}, result) when is_function(fun, 1), do: fun.(result)
  defp route(_auth, result), do: {:ok, result}

  defp prepare(%{prepare: fun}, msg) when is_function(fun, 1), do: fun.(msg)
  defp prepare(_auth, msg), do: msg

  defp accepted(%{accepted: fun}, result) when is_function(fun, 1), do: fun.(result)
  defp accepted(_auth, _result), do: :ok

  defp rate(%{kind: :pk} = auth, ip, items) do
    case RateLimit.check(auth, ip, items) do
      :ok ->
        :ok

      {:error, secs} ->
        {:error, Error.new(:rate_limited, "rate limit exceeded", %{retry_after: secs})}
    end
  end

  defp rate(_auth, _ip, _items), do: :ok

  @doc "12 §6.2: a new series past the per-metric cap is rejected (ingestion warning `otel_series_limit`)."
  def series(env_id, %{entries: entries} = result, settings) do
    cap = settings["max_series_per_metric"]

    {kept, over} =
      Enum.split_with(entries, fn
        {:otel_metric, c} -> Series.admit(env_id, c.name, c.series_hash, cap)
        _ -> true
      end)

    case over do
      [] ->
        result

      _ ->
        names = over |> Enum.map(fn {_, c} -> c.name end) |> Enum.frequencies()

        %{
          result
          | entries: kept,
            rejected: result.rejected + length(over),
            reasons: Map.put(result.reasons, :series_limit, names)
        }
    end
  end

  defp append_result(auth, result, stored?) do
    with {:error, _} = error <- append(auth.env_id, result.entries, stored?) do
      unstored(auth, result)
      error
    end
  end

  defp unstored(%{unstored: fun}, result) when is_function(fun, 1), do: fun.(result)
  defp unstored(_auth, _result), do: :ok

  defp append(_env_id, [], _store?), do: :ok

  defp append(env_id, entries, store?) do
    cond do
      WAL.pressure() == :high ->
        {:error,
         Error.new(:unavailable, "ingest is shedding load", %{retry_after: @retry_after_pressure})}

      WAL.append(env_id, if(store?, do: entries, else: Enum.map(entries, &{:otel_forward, &1}))) ==
          :ok ->
        # live boards (26 §16.1): metric points, also OTLP-mode KRM samples
        Ket.Live.publish(env_id, entries)

      true ->
        {:error,
         Error.new(:unavailable, "ingest is unavailable", %{retry_after: @retry_after_wal})}
    end
  end

  @doc "Records the ingestion warnings of a normalized result."
  def warn(env_id, signal, %{reasons: reasons}) do
    for {name, n} <- Map.get(reasons, :series_limit, %{}),
        do: Warnings.record(env_id, "otel_series_limit", name, n)

    for {code, n} <- reasons,
        code != :series_limit,
        is_integer(n),
        do: Warnings.record(env_id, "otel_#{code}", Atom.to_string(signal), n)

    :ok
  end

  defp message(%{rejected: 0}), do: ""

  defp message(%{reasons: reasons}) do
    reasons
    |> Enum.map(fn
      {:series_limit, names} -> "#{Enum.sum(Map.values(names))} series over the per-metric limit"
      {code, n} -> "#{n} #{Normalize.reason(code)}"
    end)
    |> Enum.sort()
    |> Enum.join("; ")
  end
end
