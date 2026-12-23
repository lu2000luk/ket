defmodule KetWeb.Edge.Router do
  @moduledoc """
  The edge router (01 §2.3, 02 §6.1): plain `Plug.Router`, no sessions, CSRF or parsers. Ingest endpoints
  (02 §5.1) read the raw body and hand it to `Ket.Ingest.ingest/1`; `/f/v1` is `KetWeb.Edge.Flags`, `/c/v1`
  `KetWeb.Edge.Computed`, incoming webhooks `KetWeb.Edge.Hooks`, the two `/ofrep/v1` evaluate routes
  `KetWeb.Edge.OFREP`, `/otlp/v1/{traces,logs,metrics}` `KetWeb.Edge.Otlp`, Cloudflare Logpush
  `/logpush/v1/<dataset>` `KetWeb.Edge.Logpush`, the referral and tracked-link redirects `/r/<code>` and
  `/l/<slug>` `KetWeb.Edge.Redirect`, the custom UI files `/u/v1/<key>/<file>` `KetWeb.Edge.UiFiles`.

  Every response carries `ket-request-id`, `x-request-id` and `traceresponse` (`KetWeb.RequestId`, 13 §12.1), and
  CORS exposes them.
  """
  use Plug.Router

  alias Ket.Cluster.Drain
  alias Ket.{Error, Ingest}
  alias Ket.Ingest.{Compat, Inflight}
  alias Ket.Peering.Push

  alias KetWeb.Edge.{
    Computed,
    Envelope,
    Feedback,
    Flags,
    FlagStream,
    Hooks,
    Logpush,
    OFREP,
    Otlp,
    Redirect,
    UiFiles
  }

  alias KetWeb.Plugs.ClientIP

  @max_body Ingest.max_body()
  @read_opts [length: @max_body, read_length: 262_144, read_timeout: 5_000]
  @segment ~w(track identify page screen group alias batch t i p s g a b)

  # 02 §4.8 plus the 02 §2.2 limits and the endpoints, so an SDK can size batches and pick a path without guessing
  @capabilities %{
    kpk_versions: [1],
    codecs: ["none", "deflate-raw", "gzip", "zstd"],
    max_body_bytes: Ingest.max_body(),
    max_inflated_bytes: 4 * 1024 * 1024,
    max_events: 1000,
    dict_ids: [],
    json: true,
    content_encodings: ["gzip", "deflate", "zstd"],
    limits: %{
      name_bytes: 200,
      distinct_id_bytes: 200,
      property_key_bytes: 200,
      string_bytes: 65_536,
      properties: 512,
      depth: 8,
      event_bytes: 262_144,
      future_ms: 3_600_000
    },
    endpoints: %{
      batch: "/i/v1/batch",
      event: "/i/v1/e",
      import: "/i/v1/import",
      envelope: "/i/v1/envelope",
      feedback_config: "/i/v1/feedback/config",
      flags: "/f/v1",
      computed: "/c/v1"
    },
    user_token: %{header: "ket-user-token", kpk_section: "0x81"}
  }

  plug(:match)
  plug(:request_id)
  plug(:cors)
  plug(:dispatch)

  options _ do
    conn |> preflight() |> send_resp(204, "")
  end

  get "/i/v1/capabilities" do
    conn
    |> put_resp_header("cache-control", "public, max-age=86400")
    |> json(200, @capabilities)
  end

  post("/i/v1/batch", do: ingest(conn, :batch))
  post("/i/v1/e", do: ingest(conn, :event))
  post("/i/v1/import", do: ingest(conn, :import))

  post("/i/v1/compat/posthog/e", do: ingest(conn, :posthog))
  post("/i/v1/compat/posthog/batch", do: ingest(conn, :posthog))
  post("/i/v1/compat/posthog/capture", do: ingest(conn, :posthog))
  post("/i/v1/compat/posthog/i/v0/e", do: ingest(conn, :posthog))

  post("/i/v1/compat/segment/v1/:type" when type in @segment,
    do: ingest(conn, {:segment, Compat.segment_type(type)})
  )

  get("/f/v1/stream", do: FlagStream.server(conn))
  post("/f/v1/stream", do: FlagStream.client(conn))
  # crash envelopes and the Sentry DSN routes (06 §2.2): their own body reader (streamed, 25 MiB)
  post("/i/v1/envelope", do: Envelope.call(conn, :ket))
  post("/i/v1/sentry/api/:_project/envelope", do: Envelope.call(conn, :sentry))
  post("/i/v1/sentry/api/:_project/store", do: Envelope.call(conn, :store))
  post("/i/v1/hooks/:id", do: Hooks.call(conn, id))

  # SurveyMonkey checks a webhook URL with HEAD before it accepts it (14 §11.1); every id answers alike (no oracle)
  head("/i/v1/hooks/:_id", do: Plug.Conn.send_resp(conn, 200, ""))
  get("/i/v1/feedback/config", do: Feedback.config(conn))

  # OpenTelemetry OTLP/HTTP (12 §6.2): protobuf or JSON, its own body limits
  post("/otlp/v1/:signal" when signal in ~w(traces logs metrics), do: Otlp.call(conn, signal))

  # Cloudflare Logpush (28 §10): NDJSON, gzipped, its own body limits
  post("/logpush/v1/:dataset", do: Logpush.call(conn, dataset))

  post("/ofrep/v1/evaluate/flags", do: OFREP.call(conn, nil))
  post("/ofrep/v1/evaluate/flags/:key", do: OFREP.call(conn, key))

  # referral share links and tracked links (05 §14.1-§14.2)
  get("/r/:code", do: Redirect.referral(conn, code))
  get("/l/:slug", do: Redirect.link(conn, slug))

  # custom UI files (19 §7.2): immutable, content-addressed, the env named by the publishable key
  get("/u/v1/:pk/:file", do: UiFiles.call(conn, pk, file))

  match("/c/v1/*_path", do: Computed.call(conn))
  match("/f/v1/*_path", do: Flags.call(conn))

  match _ do
    KetWeb.Problem.send(conn, Error.new(:not_found, "no such route"))
  end

  defp cors(conn, _) do
    conn
    |> put_resp_header("access-control-allow-origin", "*")
    |> put_resp_header("access-control-allow-methods", "GET, POST, PUT, PATCH, DELETE, OPTIONS")
    |> put_resp_header(
      "access-control-allow-headers",
      "authorization, content-type, content-encoding, ket-user-token, if-none-match, if-match, last-event-id, " <>
        "x-sentry-auth, sentry-trace, baggage, x-request-id, traceparent, tracestate, ket-trace"
    )
    |> put_resp_header(
      "access-control-expose-headers",
      "etag, retry-after, x-sentry-rate-limits, x-request-id, ket-request-id, traceresponse"
    )
    |> put_resp_header("access-control-max-age", "86400")
  end

  # a preflight carries no key, so it grants what it asks: the actual response decides what a page may read (a
  # script route through its own `cors`, which may allow credentials and custom headers)
  defp preflight(conn) do
    conn =
      case get_req_header(conn, "access-control-request-headers") do
        [h | _] -> put_resp_header(conn, "access-control-allow-headers", h)
        [] -> conn
      end

    case {conn.path_info, get_req_header(conn, "origin")} do
      {["c", "v1", "fn" | _], [origin | _]} ->
        conn
        |> put_resp_header("access-control-allow-origin", origin)
        |> put_resp_header("access-control-allow-credentials", "true")
        |> put_resp_header("vary", "origin")

      _ ->
        conn
    end
  end

  defp request_id(conn, _), do: conn |> KetWeb.RequestId.put() |> elem(0)

  # a header/`?k=` key is checked before a slot is taken or the body read (02 §6.1); the in-flight bound covers the
  # body read and the sync hooks, not OPTIONS, capabilities or the post-ack fan-out (02 §6.3)
  defp ingest(conn, endpoint) do
    token = token(conn)

    # a draining node (SIGTERM, 08 §6) takes no new batches: the SDK retries on another node
    with :ok <- draining(),
         {:ok, auth} <- early_auth(conn, token, endpoint),
         {conn, after_ack} <- Inflight.run(fn -> do_ingest(conn, endpoint, token, auth) end) do
      # the answer is out: identity, the live tail and the rest of the fan-out are post-response work (13 §15.4)
      Ket.Trace.phase(:post_response)
      Ket.Trace.span("ingest.fan_out", after_ack)
      conn
    else
      :full ->
        close(conn, Error.new(:unavailable, "too many requests in flight", %{retry_after: 1}))

      {:error, %Error{} = e} ->
        close(conn, e)
    end
  end

  # another Ket instance pushes events with its share key (21 §9.4)
  defp early_auth(conn, token, endpoint) do
    if endpoint == :batch and Push.token?(token),
      do: Push.authenticate(token, "events", client_ip(conn), header(conn, "ket-peer-instance")),
      else: Ingest.early_auth(token, endpoint, client_ip(conn))
  end

  defp draining do
    if Drain.draining?(),
      do: {:error, Error.new(:unavailable, "this node is shutting down", %{retry_after: 1})},
      else: :ok
  end

  defp close(conn, e),
    do: conn |> put_resp_header("connection", "close") |> KetWeb.Problem.send(e)

  # Bandit's read_timeout is per receive; this bounds the whole body (a content-length body already needs each
  # 256 KiB read within 5 s, so 20 s rejects nothing that would otherwise pass)
  defp do_ingest(conn, endpoint, token, auth) do
    read = fn -> Inflight.deadline(Inflight.body_deadline(), fn -> read(conn) end) end

    case Ket.Trace.span("ingest.read", read) do
      {:ok, body, conn} ->
        Ket.Trace.var("request.bytes_in", byte_size(body))
        conn |> request(endpoint, body, token, auth) |> Ingest.ingest() |> respond(conn)

      {:error, %Error{} = e, conn} ->
        {close(conn, e), fn -> :ok end}
    end
  end

  defp request(conn, endpoint, body, token, auth) do
    ip = ClientIP.ip(conn)

    %{
      endpoint: endpoint,
      token: token,
      auth: auth,
      ip: ip,
      content_type: header(conn, "content-type"),
      encoding: encoding(conn, endpoint),
      body: body,
      user_token: header(conn, "ket-user-token"),
      region: ClientIP.region(conn),
      geo: ClientIP.geo(conn),
      user_agent: header(conn, "user-agent"),
      gpc: header(conn, "sec-gpc") == "1",
      origin: header(conn, "origin"),
      sent_at: query_sent_at(conn, endpoint)
    }
  end

  # posthog-js stamps its send time as `?_=<unix ms>`
  defp query_sent_at(conn, :posthog) do
    case Integer.parse(fetch_query_params(conn).query_params["_"] || "") do
      {ms, ""} when ms > 0 -> ms
      _ -> nil
    end
  end

  defp query_sent_at(_conn, _endpoint), do: nil

  # posthog-js marks a gzipped body with `?compression=gzip-js` instead of a Content-Encoding header
  defp encoding(conn, :posthog) do
    case header(conn, "content-encoding") do
      nil -> if fetch_query_params(conn).query_params["compression"] == "gzip-js", do: "gzip"
      encoding -> String.downcase(encoding)
    end
  end

  defp encoding(conn, _endpoint), do: conn |> header("content-encoding") |> downcase()

  defp downcase(nil), do: nil
  defp downcase(s), do: String.downcase(s)

  defp respond({:ok, response, after_ack}, conn), do: {json(conn, 200, response), after_ack}
  defp respond({:error, %Error{} = e}, conn), do: {KetWeb.Problem.send(conn, e), fn -> :ok end}

  # over the limit: the rest of the body is not read and the connection closes
  defp read(conn) do
    too_large = Error.new(:payload_too_large, "the request body is too large")

    case Integer.parse(header(conn, "content-length") || "0") do
      {n, _} when n > @max_body ->
        {:error, too_large, conn}

      _ ->
        case read_body(conn, @read_opts) do
          {:ok, body, conn} -> {:ok, body, conn}
          {:more, _, conn} -> {:error, too_large, conn}
          {:error, _} -> {:error, Error.new(:request_timeout, "the request body timed out"), conn}
        end
    end
  end

  defp token(conn) do
    case header(conn, "authorization") do
      "Bearer " <> t -> t
      "Basic " <> b64 -> basic_user(b64)
      _ -> conn |> fetch_query_params() |> Map.fetch!(:query_params) |> Map.get("k")
    end
  end

  # Segment write key: the sk is the Basic user
  defp basic_user(b64) do
    with {:ok, decoded} <- Base.decode64(String.trim_trailing(b64, "="), padding: false),
         [user | _] <- String.split(decoded, ":", parts: 2) do
      user
    else
      _ -> nil
    end
  end

  defp header(conn, name), do: conn |> get_req_header(name) |> List.first()

  defp client_ip(conn), do: ClientIP.ip(conn)

  defp json(conn, status, body) do
    conn |> put_resp_content_type("application/json") |> send_resp(status, Jason.encode!(body))
  end
end
