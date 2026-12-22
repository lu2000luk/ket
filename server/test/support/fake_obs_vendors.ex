defmodule Ket.Test.FakeObsVendors do
  @moduledoc """
  The read APIs of the open-source observability kinds (21 §3.4, #398) for `Ket.Test.FakeObs`, over its store of
  normalized items, in the shapes the vendors document:

    * `:openobserve`: `POST /api/default/_search` (the kind's SQL: `WHERE` conditions, `ORDER BY`, `from`/`size`),
      `/api/default/streams`, `/schema`, `/_values`, Prometheus under `/api/default/prometheus`. Basic auth.
    * `:signoz`: `POST /api/v5/query_range` (raw builder queries with `limit`/`offset`, PromQL),
      `/api/v1/fields/keys`, `/api/v1/fields/values`, `/api/v2/metrics`. `SigNoz-Api-Key`.
    * `:uptrace`: `/api/v1/tracing/1/spans` (unordered, `hasMore`), Tempo and Prometheus under `/api/tempo/1` and
      `/api/prometheus/1`. Bearer auth.
    * `:clickhouse`: passes the statement on to the dev-deps ClickHouse, so its SQL runs for real. Basic auth.
    * `:elastic`: `/_pit`, `/_search` with `search_after`, the aggregations the kind sends, `/_field_caps`; every
      second document is in the OpenTelemetry shape. `Authorization: ApiKey`.

  A condition, filter or path it does not know answers 400 or 404, so a changed request fails its test.
  """
  use Boundary, check: [in: false, out: false]
  import Plug.Conn

  alias Ket.Test.{ConnectorsFixture, FakeObs}

  def authorized?(vendor, conn, key) when vendor in [:openobserve, :clickhouse],
    do: get_req_header(conn, "authorization") == ["Basic " <> Base.encode64("ket:" <> key)]

  def authorized?(:signoz, conn, key), do: get_req_header(conn, "signoz-api-key") == [key]

  def authorized?(:uptrace, conn, key),
    do: get_req_header(conn, "authorization") == ["Bearer " <> key]

  def authorized?(:elastic, conn, key),
    do: get_req_header(conn, "authorization") == ["ApiKey " <> key]

  # --- openobserve ---

  def reply(:openobserve, %{path_info: ["api", "default" | path]} = conn, asked, st),
    do: openobserve(path, conn.query_params, asked, st)

  # --- signoz ---

  def reply(:signoz, %{path_info: ["api", "v5", "query_range"]}, asked, st) do
    %{"start" => from, "end" => to, "requestType" => type, "schemaVersion" => "v1"} = asked
    %{"compositeQuery" => %{"queries" => [%{"type" => kind, "spec" => spec}]}} = asked

    case {type, kind} do
      {"raw", "builder_query"} -> signoz_raw(spec, from, to, st)
      {"time_series", "promql"} -> signoz_series(spec, from, to, st)
    end
  end

  def reply(:signoz, %{path_info: ["api", "v1", "fields", "keys"]} = conn, _asked, _st) do
    name = if conn.query_params["signal"] == "metrics", do: "code", else: "service.name"
    signoz(%{"complete" => true, "keys" => %{name => [%{"name" => name}]}})
  end

  def reply(:signoz, %{path_info: ["api", "v1", "fields", "values"]} = conn, _asked, st) do
    items = if conn.query_params["signal"] == "logs", do: st.logs, else: st.spans
    values = if conn.query_params["name"] == "service.name", do: services(items), else: []
    signoz(%{"complete" => true, "values" => %{"stringValues" => values, "numberValues" => nil}})
  end

  def reply(:signoz, %{path_info: ["api", "v2", "metrics"]}, _asked, st) do
    names = st.samples |> Enum.map(& &1["name"]) |> Enum.uniq()
    signoz(%{"metrics" => Enum.map(names, &%{"metricName" => &1, "type" => "sum"})})
  end

  # --- uptrace ---

  def reply(:uptrace, %{path_info: ["api", api, "1" | path]} = conn, _asked, st)
      when api in ["tempo", "prometheus"],
      do: FakeObs.compatible(path, conn.query_params, st)

  def reply(:uptrace, %{path_info: ["api", "v1", "tracing", "1", "spans"]} = conn, _asked, st) do
    q = conn.query_params
    from = iso_ns(q["time_gte"])
    to = iso_ns(q["time_lt"])
    limit = String.to_integer(q["limit"] || "100")

    rows =
      (Enum.map(st.logs, &{&1["time_ns"], &1["trace_id"], uptrace_log(&1)}) ++
         Enum.map(st.spans, &{&1["start_ns"], &1["trace_id"], uptrace_span(&1)}))
      |> Enum.filter(fn {t, id, _} -> t >= from and t < to and q["trace_id"] in [nil, id] end)
      |> Enum.take(limit)

    {:ok, %{"spans" => Enum.map(rows, &elem(&1, 2)), "hasMore" => length(rows) == limit}}
  end

  # --- clickhouse ---

  # database `busy`: too many simultaneous queries
  def reply(:clickhouse, %{method: "GET"} = conn, _asked, _st) do
    if conn.query_params["query"] =~ "`busy`" do
      {:raw, 500, [{"x-clickhouse-exception-code", "202"}],
       "Code: 202. Too many simultaneous queries"}
    else
      url = "http://#{ConnectorsFixture.pg_host()}:18123/?" <> conn.query_string
      auth = {"authorization", "Basic " <> Base.encode64("ket:ket")}

      opts = [
        allow_private: true,
        allow_hosts: [ConnectorsFixture.pg_host()],
        max_body: 16_000_000
      ]

      {:ok, %{status: status} = r} = Ket.Egress.request("GET", url, [auth], "", opts)

      {:raw, status, Enum.filter(r.headers, &match?({"x-clickhouse-exception-code", _}, &1)),
       r.body}
    end
  end

  # --- elastic ---

  def reply(:elastic, %{method: "POST", path_info: [index, "_pit"]} = conn, _asked, _st) do
    %{"keep_alive" => _} = conn.query_params
    {:ok, %{"id" => "pit-" <> signal(index)}}
  end

  def reply(:elastic, %{method: "DELETE", path_info: ["_pit"]}, %{"id" => "pit-" <> _}, _st),
    do: {:ok, %{"succeeded" => true}}

  def reply(:elastic, %{method: "POST", path_info: ["_search"]}, body, st) do
    %{"pit" => %{"id" => "pit-" <> signal}, "size" => size} = body
    %{"sort" => [sort, _], "query" => query} = body
    [{field, %{"order" => order}}] = Map.to_list(sort)
    by = &if(field == "@timestamp", do: &1.ns, else: &1.fields[field])

    if size > 10_000 do
      {:error, 400, "Result window is too large"}
    else
      # both orders as one ascending key
      sign = if order == "asc", do: 1, else: -1
      key = &[sign * by.(&1), &1.i]
      last = body["search_after"] && List.update_at(body["search_after"], 0, &(sign * &1))

      hits =
        signal
        |> docs(st)
        |> Enum.filter(&(hit?(&1.fields, query) and (last == nil or key.(&1) > last)))
        |> Enum.sort_by(key)
        |> Enum.take(size)
        |> Enum.map(&%{"_source" => &1.source, "sort" => [by.(&1), &1.i]})

      {:ok, %{"pit_id" => "pit-" <> signal, "hits" => %{"hits" => hits}}}
    end
  end

  def reply(:elastic, %{method: "POST", path_info: [index, "_search"]}, body, st) do
    query = body["query"] || %{"bool" => %{"filter" => []}}
    docs = index |> signal() |> docs(st) |> Enum.filter(&hit?(&1.fields, query))
    aggs = Map.new(body["aggs"] || %{}, fn {k, agg} -> {k, aggregate(agg, docs)} end)
    {:ok, %{"hits" => %{"hits" => []}, "aggregations" => aggs}}
  end

  def reply(:elastic, %{path_info: [index, "_field_caps"]} = conn, _asked, st) do
    numeric? = conn.query_params["types"] =~ "double"

    fields =
      for d <- index |> signal() |> docs(st),
          {k, v} <- d.fields,
          is_number(v) == numeric?,
          into: %{} do
        {k, %{}}
      end

    {:ok, %{"fields" => Map.put(fields, "_id", %{})}}
  end

  def reply(_vendor, _conn, _asked, _st), do: :not_found

  # --- openobserve rows ---

  defp openobserve(["prometheus" | path], q, _asked, st), do: FakeObs.compatible(path, q, st)

  defp openobserve(["streams"], _q, _asked, _st),
    do: {:ok, %{"list" => [%{"name" => "default", "stream_type" => "traces"}]}}

  defp openobserve(["streams", "default", "schema"], q, _asked, st) do
    names = q["type"] |> openobserve_rows(st) |> Enum.flat_map(&Map.keys/1) |> Enum.uniq()
    {:ok, %{"schema" => Enum.map(names, &%{"name" => &1, "type" => "Utf8"})}}
  end

  defp openobserve(["default", "_values"], q, _asked, st) do
    values = q["type"] |> openobserve_rows(st) |> Enum.map(& &1[q["fields"]]) |> Enum.uniq()

    {:ok,
     %{
       "hits" => [
         %{
           "field" => q["fields"],
           "values" => Enum.map(values, &%{"zo_sql_key" => &1, "zo_sql_num" => 1})
         }
       ]
     }}
  end

  defp openobserve(["_search"], q, %{"query" => query}, st) do
    %{"sql" => sql, "start_time" => from, "end_time" => to, "from" => offset, "size" => size} =
      query

    # one Bandit process per connection: read by literals/1
    Process.put(:standard_sql, true)

    [_, where, key, dir] =
      Regex.run(
        ~r/\ASELECT \* FROM "default"(?: WHERE (.*))? ORDER BY (_timestamp|duration) (ASC|DESC)(?:, span_id)?\z/s,
        sql
      )

    # rows no key tells apart come in another order for every request
    tie = if sql =~ ", span_id", do: & &1["span_id"], else: &:erlang.phash2({&1, query})

    rows =
      q["type"]
      |> openobserve_rows(st)
      |> Enum.filter(&(&1["_timestamp"] in from..(to - 1)//1 and conditions?(&1, where)))
      |> Enum.sort_by(&{&1[key], tie.(&1)}, if(dir == "ASC", do: :asc, else: :desc))

    hits = rows |> Enum.drop(offset) |> Enum.take(size)

    {:ok,
     %{"took" => 1, "hits" => hits, "total" => length(rows), "from" => offset, "size" => size}}
  end

  defp openobserve(_path, _q, _asked, _st), do: :not_found

  defp openobserve_rows("traces", st) do
    for s <- st.spans do
      Map.merge(columns(s["attributes"]), %{
        "_timestamp" => div(s["start_ns"], 1000),
        "trace_id" => s["trace_id"],
        "span_id" => s["span_id"],
        "reference_parent_span_id" => s["parent_span_id"],
        "reference_parent_trace_id" => s["parent_span_id"] && s["trace_id"],
        "operation_name" => s["name"],
        "service_name" => s["service"],
        "service_deployment_environment" => "prod",
        "span_kind" => to_string(s["kind"]),
        "span_status" => Enum.at(~w(UNSET OK ERROR), s["status_code"]),
        "status_code" => s["status_code"],
        "status_message" => s["status_message"],
        "start_time" => s["start_ns"],
        "end_time" => s["end_ns"],
        "duration" => div(s["end_ns"] - s["start_ns"], 1000),
        "events" => ~s([{"name":"retry","_timestamp":#{s["start_ns"]},"attempt":2}]),
        "links" => "[]"
      })
    end
  end

  defp openobserve_rows("logs", st) do
    for l <- st.logs do
      Map.merge(columns(l["attributes"]), %{
        "_timestamp" => div(l["time_ns"], 1000),
        "service_name" => l["service"],
        "severity" => l["severity_text"],
        "severity_number" => l["severity_number"],
        "body" => l["body"],
        "trace_id" => l["trace_id"]
      })
    end
  end

  defp columns(attributes),
    do: Map.new(attributes, fn {k, v} -> {String.replace(k, ".", "_"), v} end)

  # --- signoz rows ---

  defp signoz(data), do: {:ok, %{"status" => "success", "data" => data}}

  defp signoz_raw(
         %{"signal" => signal, "limit" => limit, "offset" => offset} = spec,
         from,
         to,
         st
       ) do
    [%{"key" => %{"name" => key}, "direction" => dir}, _tie] = spec["order"]

    rows =
      signal
      |> signoz_rows(st)
      |> Enum.filter(fn {t, fields, _} ->
        t >= from * 1_000_000 and t < to * 1_000_000 and
          conditions?(fields, spec["filter"]["expression"])
      end)
      |> Enum.sort_by(
        fn {t, f, _} ->
          {if(key == "timestamp", do: t, else: Map.fetch!(f, key)), f["span_id"]}
        end,
        String.to_existing_atom(dir)
      )
      |> Enum.drop(offset)
      |> Enum.take(limit)
      |> Enum.map(fn {t, _, data} -> %{"timestamp" => rfc3339(t), "data" => data} end)

    signoz(%{"type" => "raw", "data" => %{"results" => [%{"queryName" => "A", "rows" => rows}]}})
  end

  defp signoz_rows("traces", st) do
    for s <- st.spans do
      data = %{
        "trace_id" => s["trace_id"],
        "span_id" => s["span_id"],
        "parent_span_id" => s["parent_span_id"] || "",
        "name" => s["name"],
        "kind" => s["kind"],
        "kind_string" => "Server",
        "duration_nano" => s["end_ns"] - s["start_ns"],
        "status_code" => s["status_code"],
        "status_message" => s["status_message"],
        "has_error" => s["status_code"] == 2,
        "attributes" => s["attributes"],
        "resource" => %{"service.name" => s["service"], "deployment.environment" => "prod"},
        "events" => [
          %{
            "name" => "retry",
            "timeUnixNano" => s["start_ns"],
            "attributeMap" => %{"attempt" => "2"}
          }
        ],
        "links" =>
          if(s["parent_span_id"],
            do: [
              %{
                "traceId" => s["trace_id"],
                "spanId" => s["parent_span_id"],
                "refType" => "CHILD_OF"
              }
            ],
            else: []
          )
      }

      {s["start_ns"], data |> Map.merge(s["attributes"]) |> Map.put("service.name", s["service"]),
       data}
    end
  end

  # the map-per-type shape of the log columns
  defp signoz_rows("logs", st) do
    for l <- st.logs do
      data = %{
        "id" => "log-#{l["time_ns"]}",
        "trace_id" => l["trace_id"],
        "span_id" => "",
        "severity_text" => l["severity_text"],
        "severity_number" => l["severity_number"],
        "body" => l["body"],
        "attributes_string" => l["attributes"],
        "attributes_number" => %{},
        "resources_string" => %{"service.name" => l["service"]}
      }

      {l["time_ns"], data |> Map.merge(l["attributes"]) |> Map.put("service.name", l["service"]),
       data}
    end
  end

  defp signoz_series(%{"query" => query, "step" => step}, from, to, st) do
    series =
      for s <- FakeObs.matrix(st, query, from, to, step * 1000) do
        %{
          "labels" => for({k, v} <- s["metric"], do: %{"key" => %{"name" => k}, "value" => v}),
          "values" =>
            for(
              [t, v] <- s["values"],
              do: %{"timestamp" => round(t * 1000), "value" => String.to_integer(v)}
            )
        }
      end

    result = %{"queryName" => "A", "aggregations" => [%{"index" => 0, "series" => series}]}
    signoz(%{"type" => "time_series", "data" => %{"results" => [result]}})
  end

  # --- uptrace rows ---

  defp uptrace_span(s),
    do: %{
      "id" => s["span_id"],
      "parentId" => s["parent_span_id"] || "0000000000000000",
      "traceId" => s["trace_id"],
      "type" => "httpserver",
      "system" => "httpserver:" <> s["service"],
      "kind" => "server",
      "name" => s["name"],
      "displayName" => s["name"],
      "time" => rfc3339(s["start_ns"]),
      "duration" => div(s["end_ns"] - s["start_ns"], 1000),
      "statusCode" => Enum.at(~w(unset ok error), s["status_code"]),
      "attrs" => Map.put(columns(s["attributes"]), "service_name", s["service"]),
      "events" => [
        %{"name" => "retry", "time" => rfc3339(s["start_ns"]), "attrs" => %{"attempt" => 2}}
      ],
      "links" => nil
    }

  defp uptrace_log(l),
    do: %{
      "id" => "00000000000000ff",
      "parentId" => "0000000000000000",
      "traceId" => l["trace_id"],
      "type" => "log",
      "system" => "log:" <> l["severity_text"],
      "kind" => "internal",
      "name" => "log",
      "eventName" => "log",
      "displayName" => l["body"],
      "time" => rfc3339(l["time_ns"]),
      "duration" => 0,
      "statusCode" => "unset",
      "attrs" =>
        Map.merge(columns(l["attributes"]), %{
          "service_name" => l["service"],
          "log_severity" => String.upcase(l["severity_text"]),
          "log_message" => l["body"]
        })
    }

  # --- elastic documents ---

  defp signal(index) do
    case URI.decode(index) do
      "traces-apm*,traces-*.otel-*" -> "traces"
      "logs-*" -> "logs"
      "metrics-apm*,metrics-*.otel-*" -> "metrics"
    end
  end

  # `fields`: the names a query can use (the mapping's aliases included); `source`: the stored document
  defp docs("traces", st) do
    for {s, i} <- Enum.with_index(st.spans) do
      us = div(s["end_ns"] - s["start_ns"], 1000)
      error? = s["status_code"] == 2

      fields =
        Map.merge(s["attributes"], %{
          "@timestamp" => div(s["start_ns"], 1_000_000),
          "trace.id" => s["trace_id"],
          "service.name" => s["service"],
          "span.name" => s["name"],
          "span.duration.us" => us,
          "event.outcome" => if(error?, do: "failure", else: "success")
        })

      %{i: i, ns: s["start_ns"], fields: fields, source: trace_source(rem(i, 2), s, us, error?)}
    end
  end

  defp docs("logs", st) do
    for {l, i} <- Enum.with_index(st.logs) do
      fields =
        Map.merge(l["attributes"], %{
          "@timestamp" => div(l["time_ns"], 1_000_000),
          "service.name" => l["service"],
          "trace.id" => l["trace_id"],
          "message" => l["body"]
        })

      source =
        if rem(i, 2) == 0,
          do: %{
            "@timestamp" => rfc3339(l["time_ns"]),
            "message" => l["body"],
            "log" => %{"level" => String.upcase(l["severity_text"])},
            "service" => %{"name" => l["service"]},
            "trace.id" => l["trace_id"],
            "labels" => columns(l["attributes"])
          },
          else: %{
            "@timestamp" => epoch(l["time_ns"]),
            "body" => %{"text" => l["body"]},
            "severity_text" => l["severity_text"],
            "severity_number" => l["severity_number"],
            "trace_id" => l["trace_id"],
            "attributes" => l["attributes"],
            "resource" => %{"attributes" => %{"service.name" => l["service"]}}
          }

      %{i: i, ns: l["time_ns"], fields: fields, source: source}
    end
  end

  defp docs("metrics", st) do
    for {m, i} <- Enum.with_index(st.samples) do
      {service, labels} = Map.pop(m["labels"], "job")

      fields =
        Map.merge(labels, %{
          "@timestamp" => m["ts_ms"],
          "service.name" => service,
          m["name"] => m["value"]
        })

      source =
        if rem(i, 2) == 0,
          do: %{
            "@timestamp" => rfc3339(m["ts_ms"] * 1_000_000),
            "service.name" => service,
            "labels" => labels,
            "jvm.threads" => 4,
            m["name"] => m["value"]
          },
          else: %{
            "@timestamp" => epoch(m["ts_ms"] * 1_000_000),
            "metrics" => %{m["name"] => m["value"]},
            "attributes" => labels,
            "resource" => %{"attributes" => %{"service.name" => service}}
          }

      %{i: i, ns: m["ts_ms"] * 1_000_000, fields: fields, source: source}
    end
  end

  # what APM Server writes: a transaction for a root, a span below it, µs beside a millisecond @timestamp
  defp trace_source(0, s, us, error?) do
    item = %{"id" => s["span_id"], "name" => s["name"], "duration" => %{"us" => us}}

    %{
      "@timestamp" => rfc3339(s["start_ns"]),
      "timestamp" => %{"us" => div(s["start_ns"], 1000)},
      "processor" => %{"event" => "transaction"},
      "trace" => %{"id" => s["trace_id"]},
      "parent" => %{"id" => s["parent_span_id"]},
      "event" => %{"outcome" => if(error?, do: "failure", else: "success")},
      "service" => %{"name" => s["service"], "environment" => "prod"},
      "labels" => columns(s["attributes"]),
      if(s["parent_span_id"], do: "span", else: "transaction") => item
    }
  end

  defp trace_source(1, s, us, error?),
    do: %{
      "@timestamp" => epoch(s["start_ns"]),
      "trace_id" => s["trace_id"],
      "span_id" => s["span_id"],
      "parent_span_id" => s["parent_span_id"],
      "name" => s["name"],
      "kind" => "Server",
      "duration" => us * 1000,
      "status" => %{"code" => if(error?, do: "Error", else: "Unset")},
      "attributes" => s["attributes"],
      "resource" => %{
        "attributes" => %{"service.name" => s["service"], "deployment.environment.name" => "prod"}
      }
    }

  defp hit?(f, %{"bool" => b}) do
    Enum.all?(b["filter"] || [], &hit?(f, &1)) and
      not Enum.any?(b["must_not"] || [], &hit?(f, &1)) and
      (b["should"] == nil or Enum.any?(b["should"], &hit?(f, &1)))
  end

  defp hit?(f, %{"term" => t}),
    do: Enum.all?(t, fn {k, v} -> f[k] != nil and to_string(f[k]) == v end)

  defp hit?(f, %{"terms" => t}), do: Enum.all?(t, fn {k, vs} -> f[k] in vs end)
  defp hit?(f, %{"exists" => %{"field" => k}}), do: Map.has_key?(f, k)
  defp hit?(f, %{"match_phrase" => %{"message" => m}}), do: String.contains?(f["message"], m)

  defp hit?(f, %{"range" => r}) do
    [{k, bounds}] = Map.to_list(r)

    f[k] != nil and f[k] >= (bounds["gte"] || f[k]) and
      (bounds["lt"] == nil or f[k] < bounds["lt"])
  end

  defp aggregate(%{"terms" => %{"field" => field}, "aggs" => inner}, docs) do
    buckets =
      for {key, ds} <- Enum.group_by(docs, & &1.fields[field]), key != nil do
        inner |> Map.new(fn {k, agg} -> {k, aggregate(agg, ds)} end) |> Map.put("key", key)
      end

    %{"sum_other_doc_count" => 0, "buckets" => buckets}
  end

  defp aggregate(%{"terms" => %{"field" => _}} = agg, docs),
    do: aggregate(Map.put(agg, "aggs", %{}), docs)

  defp aggregate(%{"date_histogram" => h, "aggs" => %{"value" => value}}, docs) do
    step = 1000 * (h["fixed_interval"] |> String.trim_trailing("s") |> String.to_integer())
    [{op, %{"field" => field}}] = Map.to_list(value)

    buckets =
      for {t, ds} <-
            docs |> Enum.group_by(&(div(&1.fields["@timestamp"], step) * step)) |> Enum.sort() do
        vs = Enum.map(ds, & &1.fields[field])

        v =
          case op do
            "sum" -> Enum.sum(vs)
            "avg" -> Enum.sum(vs) / length(vs)
            "max" -> Enum.max(vs)
            "min" -> Enum.min(vs)
            "value_count" -> length(vs)
          end

        %{"key" => t, "doc_count" => length(ds), "value" => %{"value" => v}}
      end

    %{"buckets" => buckets}
  end

  # --- SQL and filter expressions ---

  defp conditions?(_row, w) when w in [nil, ""], do: true

  defp conditions?(row, where),
    do: where |> String.split(" AND ") |> Enum.all?(&condition?(row, &1))

  defp condition?(row, c) do
    rules = [
      {~r/\A(\S+) (NOT IN|IN) \((.*)\)\z/s,
       fn [k, op, list] -> op == "IN" == to_string(row[k]) in literals(list) end},
      {~r/\ACAST\("(\w+)" AS VARCHAR\) = ('.*')\z/s,
       fn [k, v] -> [to_string(row[k])] == literals(v) end},
      {~r/\Astrpos\((\w+), ('.*')\) > 0\z/s,
       fn [k, v] -> String.contains?(row[k], hd(literals(v))) end},
      {~r/\A(\S+) CONTAINS ('.*')\z/s,
       fn [k, v] ->
         String.contains?(String.downcase(row[k]), String.downcase(hd(literals(v))))
       end},
      {~r/\Are_match\((\w+), ('.*')\)\z/s,
       fn [k, v] -> row[k] =~ Regex.compile!(hd(literals(v))) end},
      {~r/\A(\S+) REGEXP ('.*')\z/s, fn [k, v] -> row[k] =~ Regex.compile!(hd(literals(v))) end},
      {~r/\A(\S+) = ('.*')\z/s, fn [k, v] -> [to_string(row[k])] == literals(v) end},
      {~r/\A(\S+) (>=|<=|=) (\d+)\z/s,
       fn [k, op, n] ->
         op = if op == "=", do: "==", else: op
         apply(Kernel, String.to_existing_atom(op), [row[k], String.to_integer(n)])
       end}
    ]

    result =
      Enum.find_value(rules, fn {re, fun} ->
        with [_ | args] <- Regex.run(re, c), do: {:ok, fun.(args)}
      end)

    case result do
      {:ok, result} -> result
      nil -> raise "the fake does not know the condition #{c}"
    end
  end

  # the text of 'single quoted' literals: \ escapes (signoz), or only '' (openobserve, whose \ is a plain character)
  defp literals(list) do
    if Process.get(:standard_sql),
      do:
        for([_, s] <- Regex.scan(~r/'((?:[^']|'')*)'/s, list), do: String.replace(s, "''", "'")),
      else:
        for(
          [_, s] <- Regex.scan(~r/'((?:[^'\\]|\\.)*)'/s, list),
          do: String.replace(s, ~r/\\(.)/s, "\\1")
        )
  end

  # --- values ---

  defp services(items), do: items |> Enum.map(& &1["service"]) |> Enum.uniq() |> Enum.sort()

  defp rfc3339(ns) do
    frac = ns |> rem(1_000_000_000) |> Integer.to_string() |> String.pad_leading(9, "0")

    (ns
     |> div(1_000_000_000)
     |> DateTime.from_unix!()
     |> DateTime.to_iso8601()
     |> String.trim_trailing("Z")) <>
      "." <> frac <> "Z"
  end

  # an OpenTelemetry stream's @timestamp: epoch milliseconds with the nanoseconds as a fraction
  defp epoch(ns) do
    frac = ns |> rem(1_000_000) |> Integer.to_string() |> String.pad_leading(6, "0")
    "#{div(ns, 1_000_000)}.#{frac}"
  end

  defp iso_ns(s) do
    {:ok, dt, _} = DateTime.from_iso8601(s)
    DateTime.to_unix(dt, :nanosecond)
  end
end
