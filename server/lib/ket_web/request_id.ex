defmodule KetWeb.RequestId do
  @moduledoc """
  Request ids and the request trace of the public listener (13 §12, 01 §9.4).

  `start/1` (`KetWeb.PathDispatch`, before routing) gives every request a `req_` id (UUIDv7) and sets, so every
  answer carries them (success, error, 503, streamed):

    * `ket-request-id: req_…` (`/ai/` answers `air_…`, the same 128-bit value, `ai_id/1`)
    * `x-request-id`: the client's own value when valid (1 to 128 characters of `A-Za-z0-9._:-`), else the `req_` id
    * `traceresponse: 00-<trace-id>-<root-span-id>-<flags>` (W3C Trace Context Level 2), flag `01` while recorded

  A valid incoming `traceparent` (version `00`) is adopted: its trace id is the request's and its parent id the
  root span's parent; `tracestate` (≤ 512 bytes) is kept. Invalid values are ignored. Without one the trace id is
  the `req_` id's 16 bytes. The `req_` id is the logger's `request_id`, the actor's (audit, ClickHouse
  `log_comment`) and the problem+json `request_id`.

  The trace (`Ket.Trace`) starts here unless `KET_TRACES=off`; `finish/1` completes its variables from the conn
  (13 §16.2), adds the edge and node facts (`Ket.Trace.Edge`, 27 §9) and runs the decision
  (`Ket.Traces.finish/2`). `ket-trace: force` asks to keep the request; it counts
  only for a caller authenticated with an `sk`, `pat` or `sat` key or a member session (13 §12.2).

  `put/1` is what the routers call: the `req_` id when the request passed `start/1`, else (a router called directly)
  the old `x-request-id` rule.
  """
  import Plug.Conn

  require Logger

  alias Ket.Ingest.Geo
  alias Ket.Trace.Edge
  alias Ket.Traces.Vars
  alias KetWeb.Plugs.ClientIP

  @valid ~r/\A[A-Za-z0-9._:-]{1,128}\z/
  @max_tracestate 512
  @sent :ket_response_started

  @doc "Starts the request: ids, response headers, logger metadata and the trace."
  @spec start(Plug.Conn.t()) :: Plug.Conn.t()
  def start(conn) do
    Process.delete(@sent)
    bytes = Ket.ID.uuid7()
    rid = Ket.ID.encode("req", bytes)
    client = client_id(conn)
    {trace_id, parent} = traceparent(conn) || {bytes, nil}
    root = :crypto.strong_rand_bytes(8)
    recording? = Ket.Traces.enabled?()

    if recording? do
      Ket.Trace.start(
        trace_id: trace_id,
        root_span_id: root,
        parent_span_id: parent,
        tracestate: if(parent, do: tracestate(conn)),
        request_id: rid,
        name: conn.method <> " " <> conn.request_path,
        on_env: &Ket.Traces.head/2,
        vars: %{
          "trace.id" => trace_id,
          "request.id" => rid,
          "request.type" => type(conn.path_info),
          "request.method" => conn.method,
          "request.listener" => "public",
          # 21 §6.5: whether the caller sent its own trace, and that trace's sampled flag
          "trace.client_traced" => parent != nil,
          "trace.client_sampled" => parent != nil and client_sampled?(conn)
        }
      )

      # 13 §15.5 `customer_trace`: the caller's own distributed trace, where Ket's spans show next to theirs
      if parent, do: Ket.Trace.link("customer_trace", Base.encode16(trace_id, case: :lower))
    end

    Logger.metadata(request_id: rid)
    otel_attribute(rid)

    conn
    |> put_private(:ket_request_id, rid)
    |> put_private(:ket_request_bytes, bytes)
    |> put_private(:ket_request_start, System.monotonic_time(:nanosecond))
    |> put_resp_header("ket-request-id", rid)
    |> put_resp_header("x-request-id", client || rid)
    |> put_resp_header("traceresponse", traceresponse(trace_id, root, recording?))
    |> register_before_send(&before_send/1)
  end

  # 13 §13.1: Ket's own head-sampled OpenTelemetry span (#125), when there is one, names the request
  defp otel_attribute(rid) do
    case :otel_tracer.current_span_ctx() do
      :undefined -> :ok
      ctx -> :otel_span.set_attribute(ctx, :"ket.request_id", rid)
    end
  rescue
    _ -> :ok
  end

  defp before_send(conn) do
    Process.put(@sent, true)
    Ket.Trace.first_byte()
    conn
  end

  @doc "True once this request's response started (status line sent or being sent)."
  @spec response_started?() :: boolean()
  def response_started?, do: Process.get(@sent) == true

  @doc """
  The request id for the actor: the `req_` id once `start/1` ran, else the client's valid `x-request-id` or a new
  one (set on the response).
  """
  @spec put(Plug.Conn.t()) :: {Plug.Conn.t(), String.t()}
  def put(%Plug.Conn{private: %{ket_request_id: rid}} = conn), do: {conn, rid}

  def put(conn) do
    id = client_id(conn) || Base.url_encode64(:crypto.strong_rand_bytes(15))
    {put_resp_header(conn, "x-request-id", id), id}
  end

  @doc "The `air_` id of an `/ai/` request: the `req_` id's value with the `air` prefix (a new one without it)."
  @spec ai_id(Plug.Conn.t()) :: String.t()
  def ai_id(%Plug.Conn{private: %{ket_request_bytes: bytes}}), do: Ket.ID.encode("air", bytes)
  def ai_id(_conn), do: Ket.ID.generate("air")

  @doc "The `req_` id of `conn`, or nil."
  @spec id(Plug.Conn.t()) :: String.t() | nil
  def id(%Plug.Conn{private: %{ket_request_id: rid}}), do: rid
  def id(_conn), do: nil

  defp client_id(conn) do
    case get_req_header(conn, "x-request-id") do
      [id | _] -> if Regex.match?(@valid, id), do: id
      [] -> nil
    end
  end

  @doc """
  Parses a W3C `traceparent` header: `{trace_id, parent_span_id}` (raw bytes) for a valid version `00` value with
  a non-zero trace and parent id in lowercase hex, else nil.
  """
  @spec traceparent(Plug.Conn.t() | String.t()) :: {<<_::128>>, <<_::64>>} | nil
  def traceparent(%Plug.Conn{} = conn) do
    case get_req_header(conn, "traceparent") do
      [v | _] -> traceparent(v)
      [] -> nil
    end
  end

  def traceparent(<<"00-", trace::binary-32, "-", parent::binary-16, "-", flags::binary-2>>) do
    with {:ok, t} <- hex(trace),
         {:ok, p} <- hex(parent),
         {:ok, _} <- hex(flags),
         false <- t == <<0::128>> or p == <<0::64>> do
      {t, p}
    else
      _ -> nil
    end
  end

  def traceparent(_), do: nil

  # the trace-flags byte of a valid traceparent (bit 0: sampled)
  defp client_sampled?(conn) do
    case get_req_header(conn, "traceparent") do
      [<<_::binary-53, f::binary-2>> | _] ->
        match?({:ok, <<b>>} when Bitwise.band(b, 1) == 1, hex(f))

      _ ->
        false
    end
  end

  # lowercase only (the spec's form); Base.decode16 rejects other characters
  defp hex(s), do: Base.decode16(s, case: :lower)

  defp tracestate(conn) do
    case get_req_header(conn, "tracestate") do
      [v | _] when byte_size(v) <= @max_tracestate -> v
      _ -> nil
    end
  end

  defp traceresponse(trace_id, root, recording?) do
    flags = if recording?, do: "01", else: "00"

    "00-" <>
      Base.encode16(trace_id, case: :lower) <>
      "-" <> Base.encode16(root, case: :lower) <> "-" <> flags
  end

  @doc "The 13 §16.2 `request.type` of a public path."
  @spec type([String.t()]) :: String.t()
  def type(["i", "v1", "hooks" | _]), do: "webhook"
  def type(["i" | _]), do: "ingest"
  def type(["f" | _]), do: "flags"
  def type(["ofrep" | _]), do: "ofrep"
  def type(["c" | _]), do: "computed"
  def type(["ai" | _]), do: "ai"
  def type(["mcp" | _]), do: "mcp"
  def type(["api", "v1", o | _]) when o in ["objects", "uploads", "icons"], do: "objects"
  def type(["api", "v1", "oauth" | _]), do: "oauth"
  def type(["oauth" | _]), do: "oauth"
  def type([".well-known" | _]), do: "oauth"
  def type(["api" | _]), do: "api"

  def type([_org, repo | _])
      when byte_size(repo) > 4 and binary_part(repo, byte_size(repo) - 4, 4) == ".git",
      do: "git"

  def type(_), do: "other"

  @doc """
  Ends the request's trace: completes the 13 §16.2 variables from the answered conn and runs the decision
  (`Ket.Traces.finish/2`). Returns `conn`.
  """
  @spec finish(Plug.Conn.t()) :: Plug.Conn.t()
  def finish(conn) do
    case Ket.Trace.finish() do
      nil ->
        conn

      trace ->
        # 27 §9: the edge's headers, trusted only from the peers of the preset that owns them
        edge = Edge.read(ClientIP.result(conn).presets, conn.req_headers, trace.start_unix_ns)

        # the client's own x-request-id: a lookup key of the stored trace (13 §17.2)
        trace =
          %{trace | vars: Map.merge(vars(conn, trace), Edge.vars(edge))}
          |> root(conn, Edge.attrs(edge))
          |> Map.merge(%{client_request_id: client_id(conn), edge: edge})
          |> worker_link(Edge.caller_ray(conn.req_headers))

        Ket.Traces.finish(trace, force: force?(conn), geo: fn -> geoip(conn) end)
        conn
    end
  rescue
    # the answer is out: a failing decision must not turn it into a crash
    e ->
      Logger.warning("request trace not decided: #{Exception.message(e)}")
      conn
  end

  # 28 §13.3: the Worker request that called Ket. In the trace's links only: a span holds one link, and the root's
  # may be the caller's own trace
  defp worker_link(trace, nil), do: trace

  defp worker_link(trace, ray),
    do: %{trace | links: Enum.take(["cloudflare_ray:" <> ray | trace.links], 32)}

  defp force?(conn) do
    case get_req_header(conn, "ket-trace") do
      [v | _] -> String.downcase(String.trim(v)) == "force"
      [] -> false
    end
  end

  defp vars(conn, trace) do
    ms = &if(&1, do: div(&1, 1_000_000))
    end_ns = trace.response_end_ns || trace.duration_ns
    wall_ms = div(trace.start_unix_ns, 1_000_000)
    dt = DateTime.from_unix!(wall_ms, :millisecond)

    base = %{
      "request.route" => route(conn),
      "request.op" => "",
      "request.time" => wall_ms,
      "request.hour" => dt.hour,
      "request.weekday" => Date.day_of_week(dt),
      "request.ip" => ClientIP.ip(conn),
      "request.user_agent" => header(conn, "user-agent") || "",
      "request.bytes_in" => int(header(conn, "content-length")) || 0,
      "request.sdk" => header(conn, "ket-client") || "",
      "response.error_code" => "",
      "response.client_aborted" => false,
      "auth.kind" => "none",
      "auth.key_id" => "",
      "auth.member_id" => ""
    }

    answer = %{
      "response.status" => conn.status || 0,
      "response.duration_ms" => ms.(end_ns),
      "response.ttfb_ms" => ms.(trace.ttfb_ns),
      "response.post_ms" =>
        if(trace.response_end_ns, do: ms.(trace.duration_ns - trace.response_end_ns), else: 0),
      "response.bytes_out" => bytes_out(conn),
      "response.streamed" => conn.state in [:chunked, :upgraded]
    }

    vars =
      base
      |> Map.merge(edge_geo(conn))
      |> Map.merge(trace.vars)
      |> Map.merge(answer)

    Map.put(vars, "request.source", Vars.source(vars))
  end

  # the matched route template where the router keeps it (`Plug.Router`), else what a handler set, else the path
  defp route(%Plug.Conn{private: %{plug_route: {route, _}}}) when is_binary(route), do: route
  defp route(conn), do: conn.request_path

  defp bytes_out(%Plug.Conn{resp_body: body}) when is_binary(body) or is_list(body),
    do: IO.iodata_length(body)

  defp bytes_out(conn), do: int(conn |> get_resp_header("content-length") |> List.first()) || 0

  defp edge_geo(conn) do
    case ClientIP.geo(conn) do
      %{} = g ->
        %{
          "geo.country" => g[:country_code],
          "geo.region" => g[:region],
          "geo.city" => g[:city],
          "geo.continent" => g[:continent]
        }
        |> Map.reject(fn {_, v} -> is_nil(v) end)

      _ ->
        %{}
    end
  end

  # GeoIP fills what the CDN headers did not say, only when the expression reads geo (`Ket.Traces.finish/2`)
  defp geoip(conn) do
    g = Geo.lookup(conn.remote_ip)

    %{"geo.country" => g.country_code, "geo.region" => g.region, "geo.city" => g.city}
    |> Map.reject(fn {_, v} -> is_nil(v) end)
  end

  # the root span: `<method> <route>`, the HTTP semantic-convention attributes, failed on a 5xx
  defp root(%{spans: [root | rest]} = trace, conn, edge_attrs) do
    v = trace.vars
    status = v["response.status"]

    attrs = %{
      "http.request.method" => conn.method,
      "http.route" => v["request.route"],
      "http.response.status_code" => status,
      "url.path" => conn.request_path,
      "user_agent.original" => v["request.user_agent"],
      "ket.request_id" => trace.request_id,
      "ket.request.type" => v["request.type"]
    }

    root = %{
      root
      | name: conn.method <> " " <> v["request.route"],
        attrs: root.attrs |> Map.merge(attrs) |> Map.merge(edge_attrs)
    }

    root =
      if is_integer(status) and status >= 500,
        do: %{root | status: :error, message: root.message || v["response.error_code"]},
        else: root

    %{trace | spans: [root | rest]}
  end

  defp root(trace, _conn, _edge_attrs), do: trace

  defp header(conn, name), do: conn |> get_req_header(name) |> List.first()

  defp int(nil), do: nil

  defp int(s) do
    case Integer.parse(s) do
      {n, ""} when n >= 0 -> n
      _ -> nil
    end
  end
end
