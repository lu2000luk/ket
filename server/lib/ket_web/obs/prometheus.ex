defmodule KetWeb.Obs.Prometheus do
  @moduledoc """
  The Prometheus HTTP API over Ket's metrics (21 §5.3.4), base `/obs/v1/prometheus`, as Grafana's Prometheus data
  source and Prometheus clients call it: `GET|POST /api/v1/query`, `/api/v1/query_range`, `/api/v1/series`,
  `/api/v1/labels`, `/api/v1/label/{name}/values`, `/api/v1/metadata`, `/api/v1/status/buildinfo`, `/-/ready`,
  `/-/healthy`, `/api/v1/query_exemplars` (always empty) and `/api/v1/format_query` (26 §15.4), and
  `POST /api/v1/read` (remote read: a snappy protobuf `ReadRequest`, answered as `SAMPLES` or,
  when the client accepts it, `STREAMED_XOR_CHUNKS`). Form bodies (`application/x-www-form-urlencoded`) count like
  query parameters; times are unix seconds or RFC 3339, durations seconds or `15s`/`1m`. Answers are
  `{"status":"success","data":…}` (with `warnings` when the result was cut), errors
  `{"status":"error","errorType","error"}`.
  """

  import Plug.Conn

  alias Ket.Error
  alias Ket.Obs.PromQL.Num
  alias Ket.Obs.RemoteRead
  alias KetWeb.Obs
  alias Plug.Conn.Query

  # a Prometheus version Grafana treats as a full Prometheus (metadata, series and label APIs, POST queries)
  @version "2.53.0"
  @max_form 1_000_000
  @max_read 4_000_000

  @doc false
  def error(conn, %Error{} = e) do
    conn
    |> Obs.retry_after(e)
    |> Obs.json(e.status, %{status: "error", errorType: error_type(e), error: e.message})
  end

  defp error_type(%Error{details: %{type: t}}) when is_binary(t), do: t
  defp error_type(%Error{status: 400}), do: "bad_data"
  defp error_type(%Error{status: 401}), do: "unauthorized"
  defp error_type(%Error{status: 403}), do: "forbidden"
  defp error_type(%Error{status: 404}), do: "not_found"
  defp error_type(%Error{status: 422}), do: "execution"
  defp error_type(%Error{status: 429}), do: "too_many_requests"
  defp error_type(%Error{status: 503}), do: "unavailable"
  defp error_type(%Error{status: 504}), do: "timeout"
  defp error_type(%Error{status: s}) when s >= 500, do: "internal"
  defp error_type(_e), do: "bad_data"

  @doc false
  def handle(conn, "POST", ["api", "v1", "read"], ctx), do: remote_read(conn, ctx)

  def handle(conn, method, path, ctx) when method in ["GET", "HEAD", "POST"] do
    case params(conn) do
      {:ok, conn, params} -> route(conn, path, params, ctx)
      {:error, e} -> error(conn, e)
    end
  end

  def handle(conn, _method, _path, _ctx),
    do: error(conn, Error.new(:method_not_allowed, "method not allowed"))

  defp params(%{method: "POST"} = conn) do
    form? =
      conn
      |> get_req_header("content-type")
      |> Enum.any?(&String.starts_with?(&1, "application/x-www-form-urlencoded"))

    if form? do
      case read_body(conn, length: @max_form) do
        {:ok, body, conn} ->
          {:ok, conn, Map.merge(conn.query_params, Query.decode(body))}

        _ ->
          {:error, Error.new(:payload_too_large, "the form is larger than 1 MB")}
      end
    else
      {:ok, conn, conn.query_params}
    end
  end

  defp params(conn), do: {:ok, conn, conn.query_params}

  defp route(conn, ["-", s], _params, _ctx) when s in ["ready", "healthy"], do: ok_text(conn)

  defp route(conn, ["api", "v1", "status", "buildinfo"], _params, _ctx) do
    success(conn, %{
      version: @version,
      revision: "ket-" <> to_string(Application.spec(:ket, :vsn)),
      branch: "ket",
      buildUser: "ket",
      buildDate: "",
      goVersion: "ket"
    })
  end

  defp route(conn, ["api", "v1", "query"], p, ctx) do
    with {:ok, input} <- times(p, ["time"]),
         {:ok, input} <- lookback(input, p),
         {:ok, res} <-
           Obs.promql(conn, ctx, Map.merge(input, %{"kind" => "query", "query" => p["query"]})) do
      result(conn, res)
    else
      {:error, e} -> error(conn, e)
    end
  end

  defp route(conn, ["api", "v1", "query_range"], p, ctx) do
    with :ok <- required(p, ["query", "start", "end", "step"]),
         {:ok, input} <- times(p, ["start", "end"]),
         {:ok, step} <- duration(p["step"], "step"),
         {:ok, input} <- lookback(input, p),
         {:ok, res} <-
           Obs.promql(
             conn,
             ctx,
             Map.merge(input, %{"kind" => "query_range", "query" => p["query"], "step_s" => step})
           ) do
      result(conn, res)
    else
      {:error, e} -> error(conn, e)
    end
  end

  defp route(conn, ["api", "v1", "series"], p, ctx) do
    with {:ok, input} <- times(p, ["start", "end"]),
         {:ok, res} <-
           Obs.promql(conn, ctx, Map.merge(input, %{"kind" => "series", "match" => matches(p)})) do
      success(conn, res.series)
    else
      {:error, e} -> error(conn, e)
    end
  end

  defp route(conn, ["api", "v1", "labels"], p, ctx) do
    with {:ok, input} <- times(p, ["start", "end"]),
         {:ok, res} <-
           Obs.promql(conn, ctx, Map.merge(input, %{"kind" => "labels", "match" => matches(p)})) do
      success(conn, res.data)
    else
      {:error, e} -> error(conn, e)
    end
  end

  defp route(conn, ["api", "v1", "label", name, "values"], p, ctx) do
    with {:ok, input} <- times(p, ["start", "end"]),
         {:ok, res} <-
           Obs.promql(
             conn,
             ctx,
             Map.merge(input, %{"kind" => "label_values", "label" => name, "match" => matches(p)})
           ) do
      success(conn, res.data)
    else
      {:error, e} -> error(conn, e)
    end
  end

  defp route(conn, ["api", "v1", "metadata"], p, ctx) do
    input =
      %{"kind" => "metadata"}
      |> put_metric(single(p["metric"]))
      |> put_limit(p["limit"])

    case Obs.promql(conn, ctx, input) do
      {:ok, res} -> success(conn, res.metadata)
      {:error, e} -> error(conn, e)
    end
  end

  defp route(conn, ["api", "v1", "query_exemplars"], p, ctx) do
    with :ok <- required(p, ["query"]),
         {:ok, input} <- times(p, ["start", "end"]),
         {:ok, res} <-
           Obs.promql(
             conn,
             ctx,
             Map.merge(input, %{"kind" => "exemplars", "query" => single(p["query"])})
           ) do
      success(conn, res.exemplars)
    else
      {:error, e} -> error(conn, e)
    end
  end

  defp route(conn, ["api", "v1", "format_query"], p, ctx) do
    with :ok <- required(p, ["query"]),
         {:ok, res} <-
           Obs.promql(conn, ctx, %{"kind" => "format_query", "query" => single(p["query"])}) do
      success(conn, res.formatted)
    else
      {:error, e} -> error(conn, e)
    end
  end

  defp route(conn, _path, _params, _ctx),
    do: error(conn, Error.new(:not_found, "404 page not found"))

  defp ok_text(conn),
    do: conn |> put_resp_content_type("text/plain") |> send_resp(200, "Prometheus is Ready.\n")

  defp put_metric(input, m) when is_binary(m) and m != "", do: Map.put(input, "metric", m)
  defp put_metric(input, _m), do: input

  defp put_limit(input, l) do
    case Obs.int(l, 1, 10_000) do
      n when is_integer(n) -> Map.put(input, "limit", n)
      _ -> input
    end
  end

  # ---- parameters ----

  defp matches(p) do
    case p["match"] do
      nil -> []
      l when is_list(l) -> l
      s when is_binary(s) -> [s]
      _ -> []
    end
  end

  defp required(p, names) do
    case Enum.find(names, &(p[&1] in [nil, ""])) do
      nil -> :ok
      name -> {:error, Error.new(:invalid_input, "missing #{name} parameter")}
    end
  end

  defp times(p, names) do
    Enum.reduce_while(names, {:ok, %{}}, fn name, {:ok, acc} ->
      case Obs.time(single(p[name])) do
        :error -> {:halt, {:error, Error.new(:invalid_input, "invalid parameter \"#{name}\"")}}
        nil -> {:cont, {:ok, acc}}
        %DateTime{} = t -> {:cont, {:ok, Map.put(acc, name, DateTime.to_iso8601(t))}}
      end
    end)
  end

  defp single([v | _]), do: v
  defp single(v), do: v

  defp lookback(input, p) do
    case p["lookback_delta"] do
      v when v in [nil, ""] ->
        {:ok, input}

      v ->
        with {:ok, s} <- duration(v, "lookback_delta"), do: {:ok, Map.put(input, "lookback_s", s)}
    end
  end

  @units %{
    "ms" => 0.001,
    "s" => 1,
    "m" => 60,
    "h" => 3600,
    "d" => 86_400,
    "w" => 604_800,
    "y" => 31_536_000
  }

  # seconds (a float) or a Prometheus duration
  defp duration(v, name) when is_binary(v) do
    case Float.parse(v) do
      {f, ""} when f > 0 ->
        {:ok, f}

      _ ->
        parts = Regex.scan(~r/(\d+)(ms|s|m|h|d|w|y)/, v)

        if parts != [] and Enum.map_join(parts, &hd/1) == v,
          do:
            {:ok,
             Enum.reduce(parts, 0, fn [_, n, u], acc -> acc + String.to_integer(n) * @units[u] end)},
          else:
            {:error,
             Error.new(
               :invalid_input,
               "invalid parameter \"#{name}\": cannot parse #{inspect(v)} to a duration"
             )}
    end
  end

  defp duration(_v, name),
    do: {:error, Error.new(:invalid_input, "invalid parameter \"#{name}\"")}

  # ---- answers ----

  defp result(conn, res) do
    data = %{resultType: res.result_type, result: res.result}
    body = %{status: "success", data: data}
    body = if res.warnings in [nil, []], do: body, else: Map.put(body, :warnings, res.warnings)
    Obs.json(conn, 200, body)
  end

  defp success(conn, data), do: Obs.json(conn, 200, %{status: "success", data: data})

  # ---- remote read ----

  defp remote_read(conn, ctx) do
    with {:ok, body, conn} <- read_all(conn),
         {:ok, req} <- decode(body),
         {:ok, res} <-
           Obs.promql(conn, ctx, %{"kind" => "read", "queries" => queries(req.queries)}) do
      results = Enum.map(res.results, fn r -> Enum.map(r.series, &wire_series/1) end)

      if RemoteRead.streamed() in req.accepted,
        do: streamed(conn, results),
        else: samples(conn, results)
    else
      {:error, %Error{} = e} -> error(conn, e)
    end
  end

  defp wire_series(s) do
    %{
      labels: s.labels |> Enum.map(fn {k, v} -> {to_string(k), v} end) |> Enum.sort(),
      samples: Enum.map(s.samples, fn [t, v] -> {t, Num.parse(v)} end)
    }
  end

  defp read_all(conn) do
    case read_body(conn, length: @max_read) do
      {:ok, body, conn} -> {:ok, body, conn}
      _ -> {:error, Error.new(:payload_too_large, "the read request is larger than 4 MB")}
    end
  end

  defp decode(body) do
    case RemoteRead.decode_request(body) do
      {:ok, req} -> {:ok, req}
      {:error, reason} -> {:error, Error.new(:invalid_input, "remote read: " <> reason)}
    end
  end

  defp queries(queries) do
    Enum.map(queries, fn q ->
      %{
        "start_ms" => q.start_ms,
        "end_ms" => q.end_ms,
        "matchers" =>
          Enum.map(q.matchers, fn {n, op, v} -> %{"name" => n, "op" => op, "value" => v} end)
      }
    end)
  end

  defp samples(conn, results) do
    conn
    |> put_resp_header("content-type", "application/x-protobuf")
    |> put_resp_header("content-encoding", "snappy")
    |> send_resp(200, RemoteRead.read_response(results))
  end

  defp streamed(conn, results) do
    conn
    |> put_resp_header(
      "content-type",
      "application/x-streamed-protobuf; proto=prometheus.ChunkedReadResponse"
    )
    |> send_resp(200, RemoteRead.frames(results))
  end
end
