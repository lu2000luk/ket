defmodule KetWeb.Obs.Loki do
  @moduledoc """
  The Loki HTTP API over Ket's logs (21 §5.3.3), base `/obs/v1/loki`, as Grafana's Loki data source and LogCLI call
  it: `GET|POST /loki/api/v1/query` and `/query_range` (`query`, `start`, `end`, `since`, `time`, `step`,
  `limit`, `direction`), `/labels`, `/label/{name}/values`, `/series` (`match[]`), `/index/stats`,
  `/status/buildinfo`, `/ready` and `/loki/api/v1/tail` (a WebSocket, `KetWeb.Obs.LokiTail`). Each query is one
  `obs.logql` Op call. Errors are plain text, as Loki answers them.
  """

  import Plug.Conn

  alias Ket.Error
  alias Ket.Obs.LogQL.Parser
  alias KetWeb.Obs
  alias KetWeb.Obs.LokiTail
  alias KetWeb.Plugs.ClientIP
  alias Plug.Conn.Query

  # a Loki version Grafana's data source treats as current
  @version "3.3.0"

  @doc false
  def error(conn, e), do: Obs.text_error(conn, e)

  @doc false
  def handle(conn, method, path, ctx) when method in ["GET", "HEAD", "POST"] do
    case form(conn) do
      {:ok, conn} -> route(conn, path, ctx)
      {:error, e} -> error(conn, e)
    end
  end

  def handle(conn, _method, _path, _ctx),
    do: error(conn, Error.new(:method_not_allowed, "method not allowed"))

  # POST forms carry the parameters in the body
  defp form(%{method: "POST"} = conn) do
    case read_body(conn, length: 1_000_000) do
      {:ok, body, conn} -> decode_form(conn, body)
      _ -> {:error, Error.new(:payload_too_large, "the request body is too large")}
    end
  end

  defp form(conn), do: {:ok, conn}

  defp decode_form(conn, body) do
    {:ok, %{conn | query_params: Map.merge(conn.query_params, Query.decode(body))}}
  rescue
    Plug.Conn.InvalidQueryError ->
      {:error, Error.new(:invalid_input, "the form body is malformed")}
  end

  defp route(conn, ["ready"], _ctx), do: text(conn, "ready")
  defp route(conn, ["loki", "api", "v1", "ready"], _ctx), do: text(conn, "ready")
  defp route(conn, ["loki", "api", "v1", "status", "buildinfo"], _ctx), do: buildinfo(conn)
  defp route(conn, ["loki", "api", "v1", "query_range"], ctx), do: query(conn, "query_range", ctx)
  defp route(conn, ["loki", "api", "v1", "query"], ctx), do: query(conn, "query", ctx)
  defp route(conn, ["loki", "api", "v1", "labels"], ctx), do: labels(conn, ctx)
  defp route(conn, ["loki", "api", "v1", "label"], ctx), do: labels(conn, ctx)

  defp route(conn, ["loki", "api", "v1", "label", name, "values"], ctx),
    do: values(conn, name, ctx)

  defp route(conn, ["loki", "api", "v1", "series"], ctx), do: series(conn, ctx)
  defp route(conn, ["loki", "api", "v1", "index", "stats"], ctx), do: stats(conn, ctx)
  defp route(conn, ["loki", "api", "v1", "tail"], ctx), do: tail(conn, ctx)
  defp route(conn, _path, _ctx), do: error(conn, Error.new(:not_found, "404 page not found"))

  defp text(conn, body), do: conn |> put_resp_content_type("text/plain") |> send_resp(200, body)

  defp buildinfo(conn) do
    Obs.json(conn, 200, %{
      version: @version,
      revision: "ket-" <> to_string(Application.spec(:ket, :vsn)),
      branch: "ket",
      buildUser: "ket",
      buildDate: "",
      goVersion: "ket"
    })
  end

  # ---- queries ----

  defp query(conn, kind, ctx) do
    q = conn.query_params

    with {:ok, input} <- query_input(q, kind),
         {:ok, res} <- Obs.op(conn, ctx, "obs.logql", input) do
      Obs.json(conn, 200, result(res))
    else
      {:error, e} -> error(conn, e)
    end
  end

  defp query_input(q, kind) do
    with {:ok, query} <- required(q["query"], "query"),
         {:ok, w} <- window(q),
         {:ok, time} <- instant(q["time"]),
         {:ok, step} <- step(q["step"] || q["interval"]),
         {:ok, limit} <- limit(q["limit"]),
         {:ok, dir} <- direction(q["direction"]) do
      {:ok,
       w
       |> Map.merge(%{"kind" => kind, "query" => query, "direction" => dir})
       |> put("time", time)
       |> put("step_s", step)
       |> put("limit", limit)}
    end
  end

  defp put(m, _k, nil), do: m
  defp put(m, k, v), do: Map.put(m, k, v)

  defp required(v, _name) when is_binary(v) and v != "", do: {:ok, v}
  defp required(_v, name), do: {:error, Error.new(:invalid_input, "#{name} is required")}

  # `start`/`end` (unix ns, seconds or RFC 3339); `since` a duration before end
  defp window(q) do
    with {:ok, w} <- Obs.window(q["start"], q["end"]) do
      case {w, q["since"]} do
        {%{"start" => _}, _} -> {:ok, w}
        {_, nil} -> {:ok, w}
        {_, since} -> since_window(w, since)
      end
    end
  end

  defp since_window(w, since) do
    case Parser.duration_seconds(since) do
      {:ok, secs} ->
        to =
          if w["end"],
            do: w["end"] |> DateTime.from_iso8601() |> elem(1),
            else: DateTime.utc_now()

        start = to |> DateTime.add(-round(secs * 1000), :millisecond) |> DateTime.to_iso8601()
        {:ok, Map.merge(w, %{"start" => start, "end" => DateTime.to_iso8601(to)})}

      :error ->
        {:error, Error.new(:invalid_input, "invalid since")}
    end
  end

  defp instant(nil), do: {:ok, nil}
  defp instant(""), do: {:ok, nil}

  defp instant(t) do
    case Obs.time(t) do
      %DateTime{} = at -> {:ok, DateTime.to_iso8601(at)}
      _ -> {:error, Error.new(:invalid_input, "invalid time")}
    end
  end

  defp step(nil), do: {:ok, nil}
  defp step(""), do: {:ok, nil}

  defp step(s) do
    case {Float.parse(s), Parser.duration_seconds(s)} do
      {{n, ""}, _} when n > 0 -> {:ok, n}
      {_, {:ok, secs}} when secs > 0 -> {:ok, secs}
      _ -> {:error, Error.new(:invalid_input, "invalid step")}
    end
  end

  defp limit(nil), do: {:ok, nil}

  defp limit(l) do
    case Obs.int(l, 1, 5000) do
      n when is_integer(n) -> {:ok, n}
      nil -> {:ok, nil}
      :error -> {:error, Error.new(:invalid_input, "limit must be 1..5000")}
    end
  end

  defp direction(d) when d in [nil, "", "backward", "BACKWARD"], do: {:ok, "backward"}
  defp direction(d) when d in ["forward", "FORWARD"], do: {:ok, "forward"}
  defp direction(_d), do: {:error, Error.new(:invalid_input, "direction is forward or backward")}

  @doc false
  # the Loki response of an obs.logql result
  def result(%{result_type: "streams"} = res) do
    entries = Enum.reduce(res.streams, 0, &(length(&1.values) + &2))

    body(
      "streams",
      Enum.map(res.streams, fn s -> %{stream: s.labels, values: s.values} end),
      entries,
      res.warnings
    )
  end

  def result(%{result_type: type} = res) do
    result =
      Enum.map(res.series, fn s ->
        case type do
          "matrix" -> %{metric: s.labels, values: Enum.map(s.points, &sample/1)}
          "vector" -> %{metric: s.labels, value: sample(List.last(s.points))}
        end
      end)

    body(type, result, 0, res.warnings)
  end

  defp body(type, result, entries, warnings) do
    out = %{
      status: "success",
      data: %{
        resultType: type,
        result: result,
        stats: %{summary: %{totalEntriesReturned: entries, totalLinesProcessed: entries}}
      }
    }

    if warnings in [nil, []], do: out, else: Map.put(out, :warnings, warnings)
  end

  defp sample([t, v]), do: [t / 1000, fmt(v)]

  @doc false
  # a sample value as Prometheus prints it
  def fmt(v) when is_integer(v), do: Integer.to_string(v)

  def fmt(v) when is_float(v) do
    if v == Float.round(v) and abs(v) < 1.0e15,
      do: Integer.to_string(trunc(v)),
      else: Float.to_string(v)
  end

  # ---- labels, series, stats ----

  defp labels(conn, ctx) do
    q = conn.query_params

    with {:ok, w} <- window(q),
         {:ok, %{labels: labels}} <-
           Obs.op(
             conn,
             ctx,
             "obs.logql",
             w |> Map.put("kind", "labels") |> put("query", blank(q["query"]))
           ) do
      Obs.json(conn, 200, %{status: "success", data: labels})
    else
      {:error, e} -> error(conn, e)
    end
  end

  defp values(conn, name, ctx) do
    q = conn.query_params

    with {:ok, w} <- window(q),
         {:ok, %{values: values}} <-
           Obs.op(
             conn,
             ctx,
             "obs.logql",
             w
             |> Map.merge(%{"kind" => "label_values", "label" => name})
             |> put("query", blank(q["query"]))
           ) do
      Obs.json(conn, 200, %{status: "success", data: values})
    else
      {:error, e} -> error(conn, e)
    end
  end

  defp blank(v) when v in [nil, "", "{}"], do: nil
  defp blank(v), do: v

  defp series(conn, ctx) do
    q = conn.query_params
    match = List.wrap(q["match"] || q["match[]"])

    with {:ok, w} <- window(q),
         {:ok, %{label_sets: sets}} <-
           Obs.op(conn, ctx, "obs.logql", Map.merge(w, %{"kind" => "series", "match" => match})) do
      Obs.json(conn, 200, %{status: "success", data: sets})
    else
      {:error, e} -> error(conn, e)
    end
  end

  defp stats(conn, ctx) do
    q = conn.query_params

    with {:ok, w} <- window(q),
         {:ok, query} <- required(q["query"], "query"),
         {:ok, %{stats: s}} <-
           Obs.op(conn, ctx, "obs.logql", Map.merge(w, %{"kind" => "stats", "query" => query})) do
      Obs.json(conn, 200, s)
    else
      {:error, e} -> error(conn, e)
    end
  end

  # ---- tail ----

  defp tail(conn, ctx) do
    q = conn.query_params

    with {:ok, query} <- required(q["query"], "query"),
         {:ok, limit} <- limit(q["limit"]),
         {:ok, delay} <- delay(q["delay_for"]),
         {:ok, start} <- tail_start(q["start"]) do
      LokiTail.upgrade(conn, %{
        actor: ctx.actor,
        settings: ctx.settings,
        env_id: ctx.env.id,
        query: query,
        limit: limit || 100,
        delay_s: delay,
        start_ms: start,
        ip: ClientIP.ip(conn),
        user_agent: conn |> get_req_header("user-agent") |> List.first(),
        query_opts: Keyword.get(Application.get_env(:ket, Ket.Obs, []), :query_opts, [])
      })
    else
      {:error, e} -> error(conn, e)
    end
  end

  defp delay(nil), do: {:ok, 0}

  defp delay(d) do
    case Obs.int(d, 0, 5) do
      n when is_integer(n) -> {:ok, n}
      _ -> {:error, Error.new(:invalid_input, "delay_for must be 0..5")}
    end
  end

  defp tail_start(nil), do: {:ok, System.os_time(:millisecond) - 3_600_000}

  defp tail_start(s) do
    case Obs.time(s) do
      %DateTime{} = at -> {:ok, DateTime.to_unix(at, :millisecond)}
      _ -> {:error, Error.new(:invalid_input, "invalid start")}
    end
  end
end
