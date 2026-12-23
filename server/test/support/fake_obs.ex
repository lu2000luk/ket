defmodule Ket.Test.FakeObs do
  @moduledoc """
  A fake of the five first observability backends (21 §3–§4, #397), Bandit on port 0, over one in-memory store of
  normalized items (`Ket.Integrations.Obs.Otlp` shapes): spans, log records and Prometheus samples
  (`%{"name", "labels", "ts_ms", "value"}`). It answers the read APIs the kinds use:

    * Jaeger: `/api/services`, `/api/traces` (`service`, `start`/`end` µs, `limit`, `operation`),
      `/api/traces/:id`
    * Zipkin: `/api/v2/services`, `/api/v2/spans`, `/api/v2/traces` (`endTs`, `lookback` ms, `limit`,
      `serviceName`, `spanName`), `/api/v2/trace/:id`, `/api/v2/autocompleteValues`
    * Tempo: `/api/search` (`start`/`end` s, `limit`; traces by root start), `/api/v2/traces/:id` (OTLP JSON
      under `trace`), `/api/v2/search/tags`, `/api/v2/search/tag/:name/values`
    * Loki: `/loki/api/v1/query_range` (`start`/`end` ns, `limit`, `direction`, a `|= "text"` filter),
      `/loki/api/v1/labels`, `/loki/api/v1/label/:name/values`
    * Prometheus: `/api/v1/query_range` (the first metric name of the query, evaluated on the step grid with a
      5 min lookback), `/api/v1/labels`, `/api/v1/label/:name/values`

  and records every POST (`posts/1`: the path, headers and raw body), so export goldens check the wire. Checks
  `Authorization: Bearer <key>` when started with a key. `rate_limit(f, n)` makes the next `n` GETs answer 429
  with `Retry-After: 0`; `requests(f)` lists `{path, query}` of the GETs.

  `start(data, key, vendor)` answers as one of the vendors of `Ket.Test.FakeObsVendors` (#398) or
  `Ket.Test.FakeObsSaas` (#399) instead: its paths, its
  auth headers, reads by POST (listed in `requests/1` as `{path, body}`); OTLP export paths are still `posts/1`.
  """
  use Boundary, check: [in: false, out: false]
  import Plug.Conn

  alias Ket.Integrations.Obs.{Otlp, Wire}
  alias Ket.Test.{FakeObsSaas, FakeObsVendors}

  def start(data \\ %{}, key \\ nil, vendor \\ nil) do
    st = %{
      vendor: vendor,
      retry_after: 0,
      cut: nil,
      spans: data[:spans] || [],
      logs: data[:logs] || [],
      samples: data[:samples] || [],
      key: key,
      limited: 0,
      requests: [],
      posts: []
    }

    {:ok, agent} = Agent.start(fn -> st end)

    {:ok, bandit} =
      Bandit.start_link(plug: {__MODULE__, agent}, port: 0, ip: :loopback, startup_log: false)

    Process.unlink(bandit)
    {:ok, {_, port}} = ThousandIsland.listener_info(bandit)
    %{agent: agent, bandit: bandit, url: "http://127.0.0.1:#{port}"}
  end

  def stop(%{agent: agent, bandit: bandit}) do
    if Process.alive?(bandit), do: Supervisor.stop(bandit)
    if Process.alive?(agent), do: Agent.stop(agent)
    :ok
  end

  @doc "Adds items (`:spans`, `:logs`, `:samples`)."
  def add(%{agent: a}, data) do
    Agent.update(a, fn st ->
      %{
        st
        | spans: st.spans ++ (data[:spans] || []),
          logs: st.logs ++ (data[:logs] || []),
          samples: st.samples ++ (data[:samples] || [])
      }
    end)
  end

  def rate_limit(%{agent: a}, n, retry_after \\ 0),
    do: Agent.update(a, &%{&1 | limited: n, retry_after: retry_after})

  @doc "Reads of traces, logs and Grail metrics over more than `ms` answer half of their rows, marked as partial (#399)."
  def cut(%{agent: a}, ms), do: Agent.update(a, &%{&1 | cut: ms})

  def requests(%{agent: a}), do: Agent.get(a, &Enum.reverse(&1.requests))
  def posts(%{agent: a}), do: Agent.get(a, &Enum.reverse(&1.posts))

  def init(agent), do: agent

  def call(conn, agent) do
    conn = fetch_query_params(conn)
    {:ok, body, conn} = read_body(conn, length: 16_000_000)
    st = Agent.get(agent, & &1)

    cond do
      export?(conn, st) ->
        post = %{path: conn.request_path, headers: Map.new(conn.req_headers), body: body}
        Agent.update(agent, &%{&1 | posts: [post | &1.posts]})
        send_resp(conn, 204, "")

      st.key && not authorized?(conn, st) ->
        json(conn, 401, %{"error" => "unauthorized"})

      st.limited > 0 ->
        Agent.update(agent, &%{&1 | limited: &1.limited - 1})

        conn
        |> put_resp_header("retry-after", to_string(st.retry_after))
        |> json(429, %{"error" => "too many requests"})

      true ->
        answer(conn, body, st, agent)
    end
  end

  defp answer(conn, body, st, agent) do
    asked = asked(body, conn)
    Agent.update(agent, &%{&1 | requests: [{conn.request_path, asked} | &1.requests]})
    answer = if st.vendor, do: vendor(st).reply(st.vendor, conn, asked, st), else: :pass

    case if(answer == :pass, do: reply(conn.path_info, conn.query_params, st), else: answer) do
      {:ok, body} ->
        json(conn, 200, body)

      {:raw, status, headers, body} ->
        conn |> merge_resp_headers(headers) |> send_resp(status, body)

      {:error, status, message} ->
        json(conn, status, %{"message" => message})

      :not_found ->
        json(conn, 404, %{"error" => "not found"})
    end
  end

  # a POST's JSON, or its text (SQL)
  defp asked("", conn), do: conn.query_params

  defp asked(body, _conn) do
    case Jason.decode(body) do
      {:ok, json} -> json
      _ -> body
    end
  end

  defp vendor(st), do: if(FakeObsSaas.vendor?(st.vendor), do: FakeObsSaas, else: FakeObsVendors)

  # an unauthenticated POST of a first kind stays a 401; a vendor's export headers are checked by the goldens
  defp export?(%{method: "POST"} = conn, %{vendor: nil} = st),
    do: st.key == nil or authorized?(conn, st)

  defp export?(conn, _st),
    do:
      conn.method == "POST" and
        conn.request_path =~ ~r{/(v1/(traces|logs|metrics)|api/v2/(logs|series))\z}

  defp authorized?(conn, %{vendor: nil} = st),
    do: get_req_header(conn, "authorization") == ["Bearer " <> st.key]

  defp authorized?(conn, st), do: vendor(st).authorized?(st.vendor, conn, st.key)

  @doc "A Tempo or Prometheus read below a vendor's prefix."
  def compatible(path_info, params, st), do: reply(path_info, params, st)

  @doc "The Prometheus matrix of `query` from the samples (`from` and `to` in ms, `step` in ms)."
  def matrix(st, query, from, to, step) do
    name = metric_name(query)
    grid = if step > 0 and from <= to, do: Enum.to_list(from..to//step), else: []

    st.samples
    |> Enum.filter(&(&1["name"] == name))
    |> Enum.group_by(& &1["labels"])
    |> Enum.map(fn {labels, ss} ->
      values = for t <- grid, s = latest(ss, t), s != nil, do: [t / 1000, to_string(s["value"])]
      %{"metric" => Map.put(labels, "__name__", name), "values" => values}
    end)
    |> Enum.reject(&(&1["values"] == []))
  end

  # --- jaeger ---

  defp reply(["api", "services"], _q, st), do: {:ok, %{"data" => services(st.spans)}}

  defp reply(["api", "traces"], q, st) do
    from = int(q["start"]) * 1000
    to = int(q["end"]) * 1000

    traces =
      st.spans
      |> Enum.filter(
        &(&1["service"] == q["service"] and &1["start_ns"] >= from and &1["start_ns"] <= to and
            (q["operation"] in [nil, ""] or &1["name"] == q["operation"]))
      )
      |> trace_ids_newest()
      |> Enum.take(int(q["limit"] || "20"))
      |> Enum.map(&jaeger(trace(st.spans, &1)))

    {:ok, %{"data" => traces}}
  end

  defp reply(["api", "traces", id], _q, st) do
    case trace(st.spans, id) do
      [] -> :not_found
      spans -> {:ok, %{"data" => [jaeger(spans)]}}
    end
  end

  # --- zipkin ---

  defp reply(["api", "v2", "services"], _q, st), do: {:ok, services(st.spans)}

  defp reply(["api", "v2", "spans"], q, st),
    do:
      {:ok,
       st.spans
       |> Enum.filter(&(&1["service"] == q["serviceName"]))
       |> Enum.map(& &1["name"])
       |> Enum.uniq()}

  defp reply(["api", "v2", "autocompleteValues"], _q, _st), do: {:ok, []}

  defp reply(["api", "v2", "traces"], q, st) do
    to = int(q["endTs"]) * 1_000_000
    from = to - int(q["lookback"]) * 1_000_000

    traces =
      st.spans
      |> Enum.filter(
        &(&1["start_ns"] >= from and &1["start_ns"] <= to and
            (q["serviceName"] in [nil, ""] or &1["service"] == q["serviceName"]) and
            (q["spanName"] in [nil, ""] or &1["name"] == q["spanName"]))
      )
      |> trace_ids_newest()
      |> Enum.take(int(q["limit"] || "10"))
      |> Enum.map(&Wire.zipkin(trace(st.spans, &1)))

    {:ok, traces}
  end

  defp reply(["api", "v2", "trace", id], _q, st) do
    case trace(st.spans, id) do
      [] -> :not_found
      spans -> {:ok, Wire.zipkin(spans)}
    end
  end

  # --- tempo ---

  defp reply(["api", "search"], q, st) do
    from = int(q["start"]) * 1_000_000_000
    to = int(q["end"]) * 1_000_000_000

    traces =
      st.spans
      |> Enum.group_by(& &1["trace_id"])
      |> Enum.map(fn {id, ss} -> {id, root(ss), ss} end)
      |> Enum.filter(fn {_, r, _} -> r["start_ns"] >= from and r["start_ns"] < to end)
      |> Enum.sort_by(fn {_, r, _} -> -r["start_ns"] end)
      |> Enum.take(int(q["limit"] || "20"))
      |> Enum.map(fn {id, r, ss} ->
        %{
          "traceID" => String.trim_leading(id, "0"),
          "rootServiceName" => r["service"],
          "rootTraceName" => r["name"],
          "startTimeUnixNano" => to_string(r["start_ns"]),
          "durationMs" => div(Enum.max(Enum.map(ss, & &1["end_ns"])) - r["start_ns"], 1_000_000),
          "spanSet" => %{"matched" => length(ss)}
        }
      end)

    {:ok, %{"traces" => traces}}
  end

  defp reply(["api", "v2", "traces", id], _q, st) do
    case trace(st.spans, id) do
      [] -> :not_found
      spans -> {:ok, %{"trace" => Otlp.request("traces", spans)}}
    end
  end

  defp reply(["api", "v2", "search", "tags"], _q, _st),
    do:
      {:ok,
       %{
         "scopes" => [
           %{"name" => "resource", "tags" => ["service.name"]},
           %{"name" => "span", "tags" => []}
         ]
       }}

  defp reply(["api", "v2", "search", "tag", "resource.service.name", "values"], _q, st),
    do:
      {:ok, %{"tagValues" => Enum.map(services(st.spans), &%{"type" => "string", "value" => &1})}}

  # --- loki ---

  defp reply(["loki", "api", "v1", "query_range"], q, st) do
    from = int(q["start"])
    to = int(q["end"])

    contains =
      with [_, s] <- Regex.run(~r/\|= "((?:[^"\\]|\\.)*)"/, q["query"] || ""),
           do: Jason.decode!(~s("#{s}"))

    sorted =
      st.logs
      |> Enum.filter(
        &(&1["time_ns"] >= from and &1["time_ns"] <= to and
            (contains == nil or String.contains?(&1["body"], contains)))
      )
      |> Enum.sort_by(& &1["time_ns"], if(q["direction"] == "forward", do: :asc, else: :desc))
      |> Enum.take(int(q["limit"] || "100"))

    streams =
      for {{svc, level}, rs} <- Enum.group_by(sorted, &{&1["service"], &1["severity_text"]}) do
        labels =
          Map.reject(%{"service_name" => svc, "level" => level}, fn {_, v} -> v in [nil, ""] end)

        %{
          "stream" =>
            Map.merge(labels, if(tid = hd(rs)["trace_id"], do: %{"trace_id" => tid}, else: %{})),
          "values" => Enum.map(rs, &[to_string(&1["time_ns"]), &1["body"]])
        }
      end

    {:ok, %{"status" => "success", "data" => %{"resultType" => "streams", "result" => streams}}}
  end

  defp reply(["loki", "api", "v1", "labels"], _q, _st),
    do: {:ok, %{"status" => "success", "data" => ["level", "service_name"]}}

  defp reply(["loki", "api", "v1", "label", "service_name", "values"], _q, st),
    do:
      {:ok,
       %{
         "status" => "success",
         "data" => st.logs |> Enum.map(& &1["service"]) |> Enum.uniq() |> Enum.sort()
       }}

  # --- prometheus ---

  defp reply(["api", "v1", "query_range"], q, st) do
    result = matrix(st, q["query"] || "", ms(q["start"]), ms(q["end"]), int(q["step"]) * 1000)
    {:ok, %{"status" => "success", "data" => %{"resultType" => "matrix", "result" => result}}}
  end

  defp reply(["api", "v1", "query"], _q, _st),
    do:
      {:ok,
       %{
         "status" => "success",
         "data" => %{
           "resultType" => "vector",
           "result" => [%{"metric" => %{}, "value" => [0, "1"]}]
         }
       }}

  defp reply(["api", "v1", "labels"], _q, st),
    do:
      {:ok,
       %{
         "status" => "success",
         "data" =>
           st.samples
           |> Enum.flat_map(&Map.keys(&1["labels"]))
           |> Enum.uniq()
           |> then(&["__name__" | Enum.sort(&1)])
       }}

  defp reply(["api", "v1", "label", "__name__", "values"], _q, st),
    do:
      {:ok,
       %{
         "status" => "success",
         "data" => st.samples |> Enum.map(& &1["name"]) |> Enum.uniq() |> Enum.sort()
       }}

  defp reply(_path, _q, _st), do: :not_found

  # --- helpers ---

  # the newest sample at or before `t` within Prometheus' 5 min lookback
  defp latest(samples, t) do
    samples
    |> Enum.filter(&(&1["ts_ms"] <= t and &1["ts_ms"] > t - 300_000))
    |> Enum.max_by(& &1["ts_ms"], fn -> nil end)
  end

  # the first metric name of a PromQL query: label matchers and `by (...)` removed, aggregation keywords skipped
  defp metric_name(query) do
    query
    |> String.replace(~r/\{[^}]*\}/, "")
    |> String.replace(~r/\b(by|without)\s*\([^)]*\)/, "")
    |> then(&Regex.scan(~r/[a-zA-Z_:][a-zA-Z0-9_:]*/, &1))
    |> List.flatten()
    |> Enum.find(&(&1 not in ~w(sum avg min max count rate)))
  end

  defp services(spans), do: spans |> Enum.map(& &1["service"]) |> Enum.uniq() |> Enum.sort()

  defp trace(spans, id) do
    id = id |> String.downcase() |> String.pad_leading(32, "0")
    Enum.filter(spans, &(&1["trace_id"] == id))
  end

  defp root(ss),
    do: Enum.find(ss, &is_nil(&1["parent_span_id"])) || Enum.min_by(ss, & &1["start_ns"])

  defp trace_ids_newest(spans),
    do: spans |> Enum.sort_by(&(-&1["start_ns"])) |> Enum.map(& &1["trace_id"]) |> Enum.uniq()

  defp jaeger(spans) do
    procs = spans |> Enum.map(& &1["service"]) |> Enum.uniq() |> Enum.with_index(1)
    pid = Map.new(procs, fn {svc, i} -> {svc, "p#{i}"} end)

    %{
      "traceID" => hd(spans)["trace_id"],
      "spans" =>
        for s <- spans do
          tags =
            for(
              {k, v} <- s["attributes"] || %{},
              do: %{"key" => k, "type" => "string", "value" => v}
            ) ++
              if(s["status_code"] == 2,
                do: [%{"key" => "error", "type" => "bool", "value" => true}],
                else: []
              ) ++
              [
                %{
                  "key" => "span.kind",
                  "type" => "string",
                  "value" => Otlp.kinds()[s["kind"] || 0]
                }
              ]

          %{
            "traceID" => s["trace_id"],
            "spanID" => s["span_id"],
            "operationName" => s["name"],
            "references" =>
              if(s["parent_span_id"],
                do: [
                  %{
                    "refType" => "CHILD_OF",
                    "traceID" => s["trace_id"],
                    "spanID" => s["parent_span_id"]
                  }
                ],
                else: []
              ),
            "startTime" => div(s["start_ns"], 1000),
            "duration" => div(s["end_ns"] - s["start_ns"], 1000),
            "tags" => tags,
            "logs" => [],
            "processID" => pid[s["service"]]
          }
        end,
      "processes" =>
        Map.new(procs, fn {svc, i} -> {"p#{i}", %{"serviceName" => svc, "tags" => []}} end)
    }
  end

  defp int(nil), do: 0
  defp int(n) when is_integer(n), do: n

  defp int(s) do
    case Integer.parse(s) do
      {n, _} -> n
      :error -> 0
    end
  end

  defp ms(nil), do: 0

  defp ms(s) do
    case Float.parse(s) do
      {f, _} -> round(f * 1000)
      :error -> 0
    end
  end

  defp json(conn, status, body) do
    conn |> put_resp_content_type("application/json") |> send_resp(status, Jason.encode!(body))
  end
end
