defmodule Ket.Test.FakeObsSaas do
  @moduledoc """
  The read APIs of the SaaS observability kinds (21 §3.4, #399) for `Ket.Test.FakeObs`, over its store of normalized
  items, in the shapes of the vendors' documented examples:

    * `:datadog`: `/api/v2/spans|logs/events/search` (cursor in `meta.page.after`, at most 1000 a page),
      `/api/v2/spans|logs/analytics/aggregate`, `/api/v2/query/timeseries`, `/api/v2/metrics`, `/all-tags`.
      `DD-API-KEY` and `DD-APPLICATION-KEY`.
    * `:honeycomb`: `/1/auth`, `/1/columns`, `/1/queries`, `/1/query_results` (never complete at first). The query is
      the id. `X-Honeycomb-Team`.
    * `:newrelic`: `/graphql` with an NRQL query; more than 5,000 rows or 366 buckets are refused. `API-Key`.
    * `:axiom`: `/v1/query/_apl` (tabular, by column; an unknown field is a 400), `/v1/query/_mpl`,
      `/v1/query/metrics/info`. Bearer auth.
    * `:grafana_cloud`: `/instances/ket` (Bearer), then Tempo, Loki and Prometheus under `/tempo`, `` and `/api/prom`
      with each store's instance id as the Basic user.
    * `:dynatrace`: Grail's `query:execute` and `query:poll` with DQL (Bearer; the first answer is always RUNNING),
      `/api/v2/metrics/query` (`Api-Token`).
    * `:betterstack`: runs the SQL on the dev-deps ClickHouse, with Better Stack's table functions and `label()` put as
      the plain tables of the database in the source's name (`t1_<database>`). Basic auth.

  A condition or path it does not know answers 400 or 404, or raises, so a changed request fails its test.
  """
  use Boundary, check: [in: false, out: false]
  import Plug.Conn

  alias Ket.Integrations.Obs.{Axiom, Common}
  alias Ket.Test.{ConnectorsFixture, FakeObs}

  @vendors ~w(datadog honeycomb newrelic axiom grafana_cloud dynatrace betterstack)a
  @stores %{"tempo" => "102", "api" => "100", "loki" => "101"}

  def vendor?(v), do: v in @vendors

  def authorized?(:datadog, conn, key),
    do:
      get_req_header(conn, "dd-api-key") == [key] and
        get_req_header(conn, "dd-application-key") == ["app-" <> key]

  def authorized?(:honeycomb, conn, key), do: get_req_header(conn, "x-honeycomb-team") == [key]
  def authorized?(:newrelic, conn, key), do: get_req_header(conn, "api-key") == [key]
  def authorized?(:axiom, conn, key), do: bearer(conn) == ["Bearer " <> key]

  def authorized?(:grafana_cloud, %{path_info: ["instances" | _]} = conn, key),
    do: bearer(conn) == ["Bearer " <> key]

  def authorized?(:grafana_cloud, conn, key),
    do: bearer(conn) == ["Basic " <> Base.encode64("#{@stores[hd(conn.path_info)]}:#{key}")]

  def authorized?(:dynatrace, %{path_info: ["platform" | _]} = conn, key),
    do: bearer(conn) == ["Bearer " <> key]

  def authorized?(:dynatrace, conn, key), do: bearer(conn) == ["Api-Token classic-" <> key]

  def authorized?(:betterstack, conn, key),
    do: bearer(conn) == ["Basic " <> Base.encode64("ket:" <> key)]

  defp bearer(conn), do: get_req_header(conn, "authorization")

  # --- datadog ------------------------------------------------------------------------------------------------------

  def reply(:datadog, %{path_info: ["api", "v2", type, "events", "search"]}, asked, st) do
    asked = unwrap(asked, "search_request")
    %{"filter" => filter, "page" => %{"limit" => limit} = page, "sort" => sort} = asked
    offset = if c = page["cursor"], do: c |> Base.decode64!() |> String.to_integer(), else: 0
    order = if sort == "-timestamp", do: :desc, else: :asc

    rows =
      type |> datadog_rows(filter, st) |> Enum.sort_by(&{&1.ns, &1.i}, order) |> Enum.drop(offset)

    cut? = cut?(st, String.to_integer(filter["to"]) - String.to_integer(filter["from"]))
    rows = if cut?, do: half(rows), else: rows

    meta =
      if length(rows) > limit,
        do: %{"page" => %{"after" => Base.encode64("#{offset + limit}")}},
        else: %{}

    meta = Map.merge(meta, %{"status" => if(cut?, do: "timeout", else: "done"), "warnings" => []})

    if limit > 1000,
      do: {:error, 400, "limit must be at most 1000"},
      else: {:ok, %{"data" => rows |> Enum.take(limit) |> Enum.map(& &1.row), "meta" => meta}}
  end

  def reply(:datadog, %{path_info: ["api", "v2", type, "analytics", "aggregate"]}, asked, st) do
    asked = unwrap(asked, "aggregate_request")
    rows = datadog_rows(type, asked["filter"], st)

    groups =
      case asked["group_by"] do
        [] ->
          [{%{}, rows}]

        [%{"facet" => f}] ->
          rows |> Enum.group_by(& &1.fields[f]) |> Enum.map(fn {v, rs} -> {%{f => v}, rs} end)
      end

    buckets =
      for {by, rs} <- groups do
        computes =
          for {c, i} <- Enum.with_index(asked["compute"]),
              into: %{},
              do: {"c#{i}", computed(c, rs)}

        if type == "spans",
          do: %{"type" => "bucket", "attributes" => %{"by" => by, "compute" => computes}},
          else: %{"by" => by, "computes" => computes}
      end

    {:ok, %{"data" => if(type == "spans", do: buckets, else: %{"buckets" => buckets})}}
  end

  def reply(:datadog, %{path_info: ["api", "v2", "query", "timeseries"]}, asked, st) do
    a = unwrap(asked, "timeseries_request")

    %{
      "from" => from,
      "to" => to,
      "interval" => step,
      "queries" => queries,
      "formulas" => formulas
    } = a

    true = Enum.map(queries, & &1["name"]) == Enum.map(formulas, & &1["formula"])
    times = Enum.to_list(from..to//step)

    series =
      for {%{"data_source" => "metrics", "query" => q}, i} <- Enum.with_index(queries),
          [_, agg, name, scope, by] =
            Regex.run(~r/\A(\w+):([\w.]+)\{([^}]*)\}(?: by \{([^}]*)\})?\z/, q <> "") |> pad(5),
          {labels, points} <-
            buckets(st, name, {from, to + 1, step}, split_list(by), agg, &scoped?(&1, scope)) do
        points = Map.new(points)

        {%{"group_tags" => Enum.map(labels, fn {k, v} -> "#{k}:#{v}" end), "query_index" => i},
         Enum.map(times, &points[&1])}
      end

    {:ok,
     %{
       "data" => %{
         "type" => "timeseries_response",
         "attributes" => %{
           "times" => times,
           "series" => Enum.map(series, &elem(&1, 0)),
           "values" => Enum.map(series, &elem(&1, 1))
         }
       }
     }}
  end

  def reply(:datadog, %{path_info: ["api", "v2", "metrics"]} = conn, _asked, st) do
    %{"window[seconds]" => _} = URI.decode_query(conn.query_string)
    {:ok, %{"data" => Enum.map(metric_names(st), &%{"type" => "metrics", "id" => &1})}}
  end

  def reply(:datadog, %{path_info: ["api", "v2", "metrics", name, "all-tags"]}, _asked, st) do
    tags =
      for s <- st.samples,
          s["name"] == name,
          {k, v} <- labels(s, "service"),
          uniq: true,
          do: "#{k}:#{v}"

    {:ok, %{"data" => %{"type" => "metrics", "id" => name, "attributes" => %{"tags" => tags}}}}
  end

  # --- honeycomb ----------------------------------------------------------------------------------------------------

  def reply(:honeycomb, %{path_info: ["1", "auth"]}, _asked, _st),
    do:
      {:ok,
       %{
         "api_key_access" => %{"events" => false, "columns" => true, "queries" => true},
         "environment" => %{"name" => "Production", "slug" => "production"}
       }}

  def reply(:honeycomb, %{path_info: ["1", "columns", "__all__"]}, _asked, st),
    do:
      {:ok,
       for(
         n <- ["service.name", "duration_ms", "code" | metric_names(st)],
         do: %{"key_name" => n, "type" => "string", "hidden" => false}
       )}

  def reply(:honeycomb, %{method: "POST", path_info: ["1", "queries", "__all__"]}, asked, _st) do
    range = asked["end_time"] - asked["start_time"]

    cond do
      asked["granularity"] < range / 1000 ->
        {:error, 422, "granularity is too small"}

      asked["limit"] > 1000 ->
        {:error, 422, "limit must be at most 1000"}

      true ->
        {:ok, Map.put(asked, "id", asked |> Jason.encode!() |> Base.url_encode64(padding: false))}
    end
  end

  def reply(
        :honeycomb,
        %{method: "POST", path_info: ["1", "query_results", "__all__"]},
        asked,
        _st
      ) do
    %{"query_id" => id, "disable_series" => false} = asked
    {:raw, 201, [], Jason.encode!(%{"id" => id, "complete" => false})}
  end

  def reply(:honeycomb, %{path_info: ["1", "query_results", "__all__", id]} = conn, _asked, st) do
    if Enum.any?(st.requests, &(elem(&1, 0) == conn.request_path)) do
      query = id |> Base.url_decode64!(padding: false) |> Jason.decode!()

      {:ok,
       %{
         "id" => id,
         "complete" => true,
         "data" => %{"series" => honeycomb(query, st), "results" => []}
       }}
    else
      {:ok, %{"id" => id, "complete" => false}}
    end
  end

  # --- new relic ----------------------------------------------------------------------------------------------------

  def reply(:newrelic, %{path_info: ["graphql"]}, %{"query" => graphql}, st) do
    [_, "42", query, _timeout] =
      Regex.run(
        ~r/account\(id: (\d+)\) \{ nrql\(query: ("(?:[^"\\]|\\.)*"), timeout: (\d+)\) \{ results/s,
        graphql
      )

    case query |> Jason.decode!() |> nrql(st) do
      {:error, m} -> {:ok, %{"data" => nil, "errors" => [%{"message" => m}]}}
      rows -> {:ok, %{"data" => %{"actor" => %{"account" => %{"nrql" => %{"results" => rows}}}}}}
    end
  end

  # --- axiom --------------------------------------------------------------------------------------------------------

  def reply(
        :axiom,
        %{path_info: ["v1", "query", "_apl"], query_params: %{"format" => "tabular"}},
        asked,
        st
      ) do
    %{"apl" => apl, "startTime" => from, "endTime" => to} = asked
    cut? = cut?(st, div(Common.iso_ns(to) - Common.iso_ns(from), 1_000_000))
    [dataset | stages] = split(apl, " | ")

    rows =
      if dataset == "['traces']",
        do: Enum.map(st.spans, &axiom_span/1),
        else: Enum.map(st.logs, &axiom_log/1)

    case catch_error_message(fn -> Enum.reduce(stages, rows, &apl/2) end) do
      {:error, m} ->
        {:error, 400, m}

      {:ok, rows} ->
        # the schema stays whole, so that filtered reads get to the rows
        cut? = cut? and not String.contains?(apl, "getschema")
        rows = if cut?, do: half(rows), else: rows
        names = rows |> Enum.flat_map(&Map.keys/1) |> Enum.uniq()

        table = %{
          "name" => "0",
          "fields" => Enum.map(names, &%{"name" => &1, "type" => "string"}),
          "columns" => for(n <- names, do: Enum.map(rows, & &1[n]))
        }

        {:ok, %{"format" => "tabular", "status" => %{"isPartial" => cut?}, "tables" => [table]}}
    end
  end

  def reply(
        :axiom,
        %{path_info: ["v1", "query", "_mpl"], query_params: %{"format" => "metrics-v2"}},
        asked,
        st
      ) do
    %{"mpl" => mpl, "startTime" => from, "endTime" => to} = asked
    [source | stages] = split(mpl, " | ")
    [_, name] = Regex.run(~r/\A`metrics`:`([^`]+)`\z/, source)
    {wheres, [align | group]} = Enum.split_while(stages, &String.starts_with?(&1, "where "))
    [_, s, inner] = Regex.run(~r/\Aalign to (\d+)s using (\w+)\z/, align)
    step = String.to_integer(s) * 1000
    window = {div(Common.iso_ns(from), 1_000_000), div(Common.iso_ns(to), 1_000_000), step}

    pred = fn labels ->
      Enum.all?(wheres, fn "where " <> w ->
        eval(w, {" or ", " and ", "not "}, &mpl?(&1, labels))
      end)
    end

    {by, agg} =
      case group do
        [] ->
          {:all, inner}

        [g] ->
          [_, by, outer] = Regex.run(~r/\Agroup (?:by (.*) )?using (\w+)\z/, g)

          {split_list(String.replace(by, "`", "")),
           if(inner == "count", do: "count", else: outer)}
      end

    {from, to, _} = window

    series =
      for {labels, points} <- buckets(st, name, window, by, agg, pred) do
        points = Map.new(points)
        start = div(from + step - 1, step) * step

        %{
          "metric" => name,
          "tags" => labels,
          "start" => start,
          "resolution" => step,
          "data" => Enum.map(start..(to - 1)//step, &points[&1])
        }
      end

    {:ok, %{"series" => series, "trace_id" => "x"}}
  end

  def reply(
        :axiom,
        %{path_info: ["v1", "query", "metrics", "info", "datasets", "metrics" | path]} = conn,
        _,
        st
      ) do
    %{"start" => _, "end" => _} = conn.query_params

    case path do
      ["metrics"] -> {:ok, metric_names(st)}
      ["tags"] -> {:ok, ["code", "service.name"]}
      ["tags", tag, "values"] -> {:ok, st.samples |> Enum.map(&labels(&1)[tag]) |> Enum.uniq()}
    end
  end

  # --- grafana cloud ------------------------------------------------------------------------------------------------

  def reply(:grafana_cloud, %{path_info: ["instances", "ket"]} = conn, _asked, _st) do
    url = url(conn)

    {:ok,
     %{
       "id" => 999,
       "slug" => "ket",
       "clusterSlug" => "prod-eu-west-2",
       "htInstanceId" => 102,
       "htInstanceUrl" => url,
       "hlInstanceId" => 101,
       "hlInstanceUrl" => url,
       "hmInstancePromId" => 100,
       "hmInstancePromUrl" => url
     }}
  end

  def reply(
        :grafana_cloud,
        %{path_info: ["instances", "ket", "connections"]} = conn,
        _asked,
        _st
      ),
      do: {:ok, %{"otlpHttpUrl" => url(conn)}}

  def reply(:grafana_cloud, %{path_info: ["tempo" | path]} = conn, _asked, st),
    do: FakeObs.compatible(path, conn.query_params, st)

  def reply(:grafana_cloud, %{path_info: ["api", "prom" | path]} = conn, _asked, st),
    do: FakeObs.compatible(path, conn.query_params, st)

  def reply(:grafana_cloud, %{path_info: ["loki" | _] = path} = conn, _asked, st),
    do: FakeObs.compatible(path, conn.query_params, st)

  # --- dynatrace ----------------------------------------------------------------------------------------------------

  def reply(
        :dynatrace,
        %{path_info: ["platform", "storage", "query", "v1", "query:execute"]},
        asked,
        _st
      ) do
    %{"query" => _, "maxResultRecords" => _, "defaultScanLimitGbytes" => 500} = asked

    {:ok,
     %{
       "state" => "RUNNING",
       "requestToken" => asked |> Jason.encode!() |> Base.encode64(),
       "ttlSeconds" => 399
     }}
  end

  def reply(
        :dynatrace,
        %{path_info: ["platform", "storage", "query", "v1", "query:poll"]} = conn,
        _asked,
        st
      ) do
    asked = conn.query_params["request-token"] |> Base.decode64!() |> Jason.decode!()

    window =
      {Common.iso_ns(asked["defaultTimeframeStart"]), Common.iso_ns(asked["defaultTimeframeEnd"])}

    records =
      asked["query"] |> split(" | ") |> dql(window, st) |> Enum.take(asked["maxResultRecords"])

    # one that means nothing for the result, and one that does
    limit = %{
      "severity" => "INFO",
      "notificationType" => "LIMIT_ADDED",
      "message" => "Your result has been limited to 1000."
    }

    scanned = %{
      "severity" => "WARN",
      "notificationType" => "SCAN_LIMIT_GBYTES",
      "message" => "Your execution was stopped after 500 gigabytes of data were scanned."
    }

    {from, to} = window

    {records, notes} =
      if cut?(st, div(to - from, 1_000_000)),
        do: {half(records), [limit, scanned]},
        else: {records, [limit]}

    {:ok,
     %{
       "state" => "SUCCEEDED",
       "progress" => 100,
       "result" => %{
         "records" => records,
         "metadata" => %{"grail" => %{"notifications" => notes}}
       }
     }}
  end

  def reply(:dynatrace, %{path_info: ["api", "v2", "metrics", "query"]} = conn, _asked, st) do
    %{"metricSelector" => selector, "resolution" => "1m", "from" => from, "to" => to} =
      conn.query_params

    [_, name, filter, by, agg] =
      Regex.run(~r/\A([\w.]+)(?::filter\(and\((.*)\)\))?:splitBy\((.*?)\):(\w+)\z/, selector)

    pred = fn labels ->
      ~r/(eq|ne)\("([^"]*)","([^"]*)"\)/
      |> Regex.scan(filter)
      |> Enum.all?(fn [_, op, k, v] -> op == "eq" == (labels[k] == v) end)
    end

    window = {String.to_integer(from), String.to_integer(to), 60_000}

    data =
      for {labels, points} <-
            buckets(st, name, window, by |> String.replace("\"", "") |> split_list(), agg, pred) do
        %{
          "dimensionMap" => labels,
          "dimensions" => Map.values(labels),
          # the end of each slot
          "timestamps" => Enum.map(points, &(elem(&1, 0) + 60_000)),
          "values" => Enum.map(points, &elem(&1, 1))
        }
      end

    {:ok,
     %{
       "resolution" => "1m",
       "totalCount" => 1,
       "result" => [%{"metricId" => selector, "data" => data}]
     }}
  end

  def reply(:dynatrace, %{path_info: ["api", "v2", "metrics"]}, _asked, st),
    do: {:ok, %{"metrics" => Enum.map(metric_names(st), &%{"metricId" => &1})}}

  # --- better stack -------------------------------------------------------------------------------------------------

  def reply(:betterstack, %{method: "POST", path_info: []}, sql, _st) when is_binary(sql) do
    # the source is t1_<the test's database>
    sql =
      sql
      |> String.replace(~r/remote\(t1_(\w+?)_(logs|spans|metrics)\)/, "\\1.\\2")
      |> String.replace(~r/s3Cluster\(primary, t1_(\w+?)_s3\)/, "\\1.s3")
      |> String.replace(~r/label\(('(?:[^'\\]|\\.)*')\)/, "tags[\\1]")

    if sql =~ "busy" do
      {:raw, 500, [{"x-clickhouse-exception-code", "202"}],
       "Code: 202. Too many simultaneous queries"}
    else
      auth = {"authorization", "Basic " <> Base.encode64("ket:ket")}
      host = ConnectorsFixture.pg_host()
      opts = [allow_private: true, allow_hosts: [host], max_body: 16_000_000]
      {:ok, r} = Ket.Egress.request("POST", "http://#{host}:18123/", [auth], sql, opts)

      {:raw, r.status, Enum.filter(r.headers, &match?({"x-clickhouse-exception-code", _}, &1)),
       r.body}
    end
  end

  def reply(_vendor, _conn, _asked, _st), do: :not_found

  # `Ket.Test.FakeObs.cut/2`
  defp cut?(st, ms), do: st.cut != nil and ms > st.cut
  defp half(rows), do: Enum.take(rows, div(length(rows) + 1, 2))

  # --- datadog rows ---

  # the span endpoints take JSON:API documents, the log ones plain objects
  defp unwrap(%{"data" => %{"type" => type, "attributes" => a}}, type), do: a
  defp unwrap(%{"filter" => _} = a, _type), do: a

  defp datadog_rows(type, %{"query" => query, "from" => from, "to" => to}, st) do
    {from, to} = {String.to_integer(from), String.to_integer(to)}

    rows =
      if type == "spans",
        do: Enum.map(st.spans, &datadog_span/1),
        else: Enum.map(st.logs, &datadog_log/1)

    terms = datadog_terms(query)

    for {r, i} <- Enum.with_index(rows),
        ms = div(r.ns, 1_000_000),
        ms >= from and ms <= to,
        Enum.all?(terms, &datadog?(&1, r.fields)),
        do: Map.put(r, :i, i)
  end

  @term ~r/(-?)([@\w.]+):(\((?:[^()"]|"(?:[^"\\]|\\.)*")*\)|"(?:[^"\\]|\\.)*"|>\d+)|("(?:[^"\\]|\\.)*")/s

  defp datadog_terms("*"), do: []

  defp datadog_terms(query) do
    "" = @term |> Regex.replace(query, "") |> String.trim()
    @term |> Regex.scan(query) |> Enum.map(&pad(&1, 5))
  end

  # full-text search: whole words, any case
  defp datadog?([_, _, "", _, phrase], f) do
    words = fn s -> s |> String.downcase() |> String.split(~r/[^\p{L}\p{N}]+/u, trim: true) end
    asked = phrase |> unquoted() |> words.()
    message = words.(f["message"])

    Enum.any?(
      0..length(message),
      &(message |> Enum.drop(&1) |> Enum.take(length(asked)) == asked)
    )
  end

  defp datadog?([_, "", field, ">" <> n, _], f), do: f[field] > String.to_integer(n)

  defp datadog?([_, minus, field, values, _], f) do
    asked =
      ~r/"(?:[^"\\]|\\.)*"|[^\s()"]+/s
      |> Regex.scan(values)
      |> List.flatten()
      |> Kernel.--(["OR"])
      |> Enum.map(&unquoted/1)

    has = f |> Map.get(field) |> List.wrap() |> Enum.map(&to_string/1)
    minus == "" == Enum.any?(has, &(&1 in asked))
  end

  # traces with an odd number are 64-bit ones, which Datadog writes in decimal
  defp datadog_span(s) do
    decimal = s["trace_id"] |> String.slice(-16, 16) |> String.to_integer(16)
    took = s["end_ns"] - s["start_ns"]
    status = if s["status_code"] == 2, do: "error", else: "ok"

    custom = %{
      "duration" => took,
      "span" => %{"kind" => "server"},
      "http" => %{"route" => s["attributes"]["http.route"]},
      "error" => if(status == "error", do: %{"message" => s["status_message"]}, else: nil),
      "events" =>
        Jason.encode!([
          %{
            "name" => "retry",
            "time_unix_nano" => s["start_ns"],
            "attributes" => %{"attempt" => 2}
          }
        ])
    }

    row = %{
      "id" => "AAAA" <> s["span_id"],
      "type" => "spans",
      "attributes" => %{
        "custom" => custom,
        "start_timestamp" => Common.ns_iso(s["start_ns"]),
        "end_timestamp" => s["end_ns"] |> div(1_000_000) |> Common.iso(),
        "env" => "prod",
        "host" => "host-1",
        "service" => s["service"],
        "resource_name" => s["name"],
        "operation_name" => "server.request",
        "status" => status,
        "span_id" => s["span_id"] |> String.to_integer(16) |> to_string(),
        "parent_id" => (s["parent_span_id"] || "0") |> String.to_integer(16) |> to_string(),
        "trace_id" => if(rem(decimal, 2) == 1, do: to_string(decimal), else: s["trace_id"]),
        "tags" => ["env:prod", "version:1.2"]
      }
    }

    fields = %{
      "service" => s["service"],
      "resource_name" => s["name"],
      "status" => status,
      "@http.route" => s["attributes"]["http.route"],
      "@duration" => took,
      "trace_id" => [s["trace_id"], decimal]
    }

    %{ns: s["start_ns"], row: row, fields: fields}
  end

  defp datadog_log(l) do
    decimal = l["trace_id"] |> String.slice(-16, 16) |> String.to_integer(16)

    attributes =
      if rem(decimal, 2) == 1,
        do: %{"dd" => %{"trace_id" => to_string(decimal)}, "http" => %{"route" => "/items"}},
        else: %{
          "otel" => %{
            "trace_id" => l["trace_id"],
            "severity_number" => to_string(l["severity_number"])
          },
          "http.route" => "/items"
        }

    row = %{
      "id" => "AAAA",
      "type" => "log",
      "attributes" => %{
        "attributes" => attributes,
        "host" => "host-1",
        "message" => l["body"],
        "service" => l["service"],
        "status" => l["severity_text"],
        "tags" => ["env:prod"],
        "timestamp" => l["time_ns"] |> div(1_000_000) |> Common.iso()
      }
    }

    fields = %{
      "service" => l["service"],
      "status" => l["severity_text"],
      "message" => l["body"],
      "@http.route" => "/items",
      "trace_id" => [l["trace_id"], decimal]
    }

    %{ns: l["time_ns"], row: row, fields: fields}
  end

  defp computed(%{"aggregation" => "count"}, rows), do: length(rows)

  defp computed(%{"aggregation" => "pc" <> p, "metric" => "@duration"}, rows) do
    sorted = rows |> Enum.map(& &1.fields["@duration"]) |> Enum.sort()
    if sorted != [], do: Enum.at(sorted, div(length(sorted) * String.to_integer(p), 100))
  end

  defp scoped?(_labels, "*"), do: true

  defp scoped?(labels, scope) do
    scope
    |> String.split(",")
    |> Enum.all?(fn
      "!" <> t -> not tagged?(labels, t)
      t -> tagged?(labels, t)
    end)
  end

  defp tagged?(labels, tag) do
    [k, v] = String.split(tag, ":", parts: 2)
    labels[if(k == "service", do: "service.name", else: k)] == v
  end

  # --- honeycomb events ---

  defp honeycomb(q, st) do
    samples =
      for s <- st.samples,
          do: {s["ts_ms"], s |> labels() |> Map.put(s["name"], s["value"])}

    spans =
      for s <- st.spans,
          do:
            {div(s["start_ns"], 1_000_000),
             %{
               "service.name" => s["service"],
               "duration_ms" => (s["end_ns"] - s["start_ns"]) / 1_000_000
             }}

    # ranges are cut to the minute
    from = div(q["start_time"], 60) * 60_000
    to = div(q["end_time"], 60) * 60_000
    step = q["granularity"] * 1000

    (samples ++ spans)
    |> Enum.filter(fn {t, e} ->
      t >= from and t < to and Enum.all?(q["filters"], &honeycomb?(&1, e))
    end)
    |> Enum.group_by(
      fn {t, e} -> {from + div(t - from, step) * step, Map.take(e, q["breakdowns"])} end,
      &elem(&1, 1)
    )
    |> Enum.map(fn {{t, by}, events} ->
      data =
        for c <- q["calculations"], into: by, do: calculation(c, events)

      %{"time" => Common.iso(t), "data" => data}
    end)
  end

  defp calculation(%{"op" => "COUNT"}, events), do: {"COUNT", length(events)}

  defp calculation(%{"op" => op, "column" => c}, events),
    do: {"#{op}(#{c})", honeycomb_op(op, for(e <- events, v = e[c], is_number(v), do: v))}

  defp honeycomb?(%{"op" => "exists", "column" => c}, e), do: Map.has_key?(e, c)
  defp honeycomb?(%{"op" => "=", "column" => c, "value" => v}, e), do: e[c] == v
  defp honeycomb?(%{"op" => "!=", "column" => c, "value" => v}, e), do: e[c] != v

  defp honeycomb_op(_op, []), do: nil
  defp honeycomb_op("P95", vs), do: vs |> Enum.sort() |> Enum.at(div(length(vs) * 95, 100))
  defp honeycomb_op(op, vs), do: aggregate(String.downcase(op), vs)

  # --- NRQL ---

  @nrql ~r/\ASELECT (.+?) FROM (Span|SpanEvent|Log|Metric)(?: WHERE (.+?))?(?: FACET (.+?))?(?: TIMESERIES (\d+) seconds)? SINCE (\d+) UNTIL (\d+)(?: ORDER BY (\S+) (ASC|DESC))?(?: LIMIT (\d+|MAX))?\z/s

  defp nrql(query, st) do
    [_, select, table, where, facet, step, from, to, order, dir, limit] =
      @nrql |> Regex.run(query) |> pad(11)

    {from, to} = {String.to_integer(from), String.to_integer(to)}
    limit = if limit in ["", "MAX"], do: 5000, else: String.to_integer(limit)

    rows =
      for r <- nrql_rows(table, st),
          r["timestamp"] >= from and r["timestamp"] < to,
          where == "" or eval(where, {" OR ", " AND ", "NOT "}, &nrql?(&1, r)),
          do: r

    cond do
      limit > 5000 ->
        {:error, "NRQL Syntax Error: LIMIT may not be larger than 5000"}

      step != "" ->
        nrql_series(select, rows, split_list(facet), {from, to, String.to_integer(step) * 1000})

      true ->
        nrql_select(select, rows, {order, dir, limit})
    end
  end

  defp nrql_select("*", rows, {order, dir, limit}) do
    key = String.replace(order, "`", "")
    rows |> Enum.sort_by(& &1[key], if(dir == "ASC", do: :asc, else: :desc)) |> Enum.take(limit)
  end

  defp nrql_select("count(*) AS 'spans'", rows, _), do: [%{"spans" => length(rows)}]

  defp nrql_select("keyset()", rows, _),
    do:
      rows
      |> Enum.flat_map(&Map.keys/1)
      |> Enum.uniq()
      |> Enum.map(&%{"key" => &1, "type" => "string"})

  defp nrql_select("uniques(" <> rest, rows, _) do
    [_, k] = Regex.run(~r/\A`([^`]+)`, 1000\) AS 'values'\z/, rest)
    [%{"values" => rows |> Enum.map(& &1[k]) |> Enum.reject(&is_nil/1) |> Enum.uniq()}]
  end

  defp nrql_series(select, rows, facets, {from, to, step}) do
    [_, function, name] = Regex.run(~r/\A(\w+)\(`([^`]+)`\) AS 'value'\z/, select)
    keys = Enum.map(facets, &String.replace(&1, "`", ""))
    groups = Enum.group_by(rows, &Enum.map(keys, fn k -> &1[k] end))
    starts = Enum.to_list(from..(to - 1)//step)

    if length(starts) > 366 do
      {:error, "NRQL Syntax Error: TIMESERIES exceeds 366 buckets"}
    else
      for {by, rs} <- groups,
          t <- starts,
          do: nrql_bucket(function, name, by, rs, {t, t + step})
    end
  end

  defp nrql_bucket(function, name, by, rows, {from, to}) do
    values = for r <- rows, r["timestamp"] >= from and r["timestamp"] < to, do: r[name]

    %{
      "beginTimeSeconds" => div(from, 1000),
      "endTimeSeconds" => div(to, 1000),
      "facet" => if(length(by) == 1, do: hd(by), else: by),
      "value" => if(values != [], do: aggregate(function, values))
    }
  end

  defp nrql_rows("Span", st) do
    for s <- st.spans do
      %{
        "timestamp" => div(s["start_ns"], 1_000_000),
        "trace.id" => s["trace_id"],
        "id" => s["span_id"],
        "guid" => s["span_id"],
        "parent.id" => s["parent_span_id"],
        "name" => s["name"],
        "span.kind" => "server",
        "duration.ms" => (s["end_ns"] - s["start_ns"]) / 1_000_000,
        "service.name" => s["service"],
        "otel.status_code" => Enum.at([nil, "OK", "ERROR"], s["status_code"]),
        "otel.status_description" => s["status_message"],
        "http.route" => s["attributes"]["http.route"],
        "deployment.environment" => "prod",
        "nr.spanEventCount" => 1
      }
    end
  end

  defp nrql_rows("SpanEvent", st) do
    for s <- st.spans,
        do: %{
          "timestamp" => div(s["start_ns"], 1_000_000),
          "trace.id" => s["trace_id"],
          "span.id" => s["span_id"],
          "name" => "retry",
          "attempt" => 2
        }
  end

  # half of the logs come from a shipper that knows level names only
  defp nrql_rows("Log", st) do
    for {l, i} <- Enum.with_index(st.logs) do
      level =
        if rem(i, 2) == 0,
          do: %{"level" => String.upcase(l["severity_text"])},
          else: %{
            "severity.text" => l["severity_text"],
            "severity.number" => l["severity_number"]
          }

      Map.merge(level, %{
        "timestamp" => div(l["time_ns"], 1_000_000),
        "message" => l["body"],
        "service.name" => l["service"],
        "trace.id" => l["trace_id"],
        "http.route" => "/items"
      })
    end
  end

  defp nrql_rows("Metric", st) do
    for s <- st.samples,
        do:
          s
          |> labels()
          |> Map.merge(%{
            "timestamp" => s["ts_ms"],
            "metricName" => s["name"],
            s["name"] => s["value"]
          })
  end

  @literal "'(?:[^'\\\\]|\\\\.)*'"

  defp nrql?(c, r) do
    rule(c, [
      {~r/\A`([^`]+)` (NOT IN|IN) \((.*)\)\z/s,
       fn [k, op, list] -> r[k] != nil and op == "IN" == r[k] in sql_literals(list) end},
      {~r/\Alower\(`([^`]+)`\) IN \((.*)\)\z/s,
       fn [k, list] -> r[k] != nil and String.downcase(r[k]) in sql_literals(list) end},
      {~r/\A`([^`]+)` IS NULL\z/, fn [k] -> r[k] == nil end},
      {~r/\A(?:string\()?`([^`]+)`\)? (!?=) (#{@literal})\z/s,
       fn [k, op, v] -> r[k] != nil and op == "=" == ([to_string(r[k])] == sql_literals(v)) end},
      {~r/\A`([^`]+)` (>=|<=) (\d+)\z/, fn [k, op, n] -> compare(r[k], op, n) end},
      {~r/\Amessage LIKE '(.*)'\z/s,
       fn [p] ->
         re = p |> String.split("%") |> Enum.map_join(".*", &Regex.escape/1)
         r["message"] =~ Regex.compile!("\\A(?:#{re})\\z", "s")
       end},
      {~r/\A(\S+) RLIKE r'([^']*)'\z/s,
       fn [k, p] ->
         to_string(r[String.replace(k, "`", "")]) =~ Regex.compile!("\\A(?:#{p})\\z")
       end}
    ])
  end

  # --- APL ---

  defp axiom_span(s) do
    %{
      "_time" => Common.ns_iso(s["start_ns"]),
      "trace_id" => s["trace_id"],
      "span_id" => s["span_id"],
      "parent_span_id" => s["parent_span_id"],
      "name" => s["name"],
      "kind" => "server",
      # Go's text for one half, nanoseconds for the other
      "duration" => axiom_duration(s["end_ns"] - s["start_ns"], s["service"]),
      "error" => s["status_code"] == 2,
      "status.code" => Enum.at([nil, "OK", "ERROR"], s["status_code"]),
      "status.message" => s["status_message"],
      "service.name" => s["service"],
      "attributes.http.route" => s["attributes"]["http.route"],
      "attributes.custom" => %{"tier" => "gold"},
      "resource.deployment.environment" => "prod",
      "events" => [
        %{
          "name" => "retry",
          "timestamp" => Common.ns_iso(s["start_ns"]),
          "attributes" => %{"attempt" => 2}
        }
      ]
    }
  end

  defp axiom_duration(ns, "api"), do: ns
  defp axiom_duration(ns, _), do: "#{:erlang.float_to_binary(ns / 1_000_000, decimals: 6)}ms"

  defp axiom_log(l),
    do: %{
      "_time" => Common.ns_iso(l["time_ns"]),
      "body" => l["body"],
      "severity_text" => l["severity_text"],
      "severity_number" => l["severity_number"],
      "service.name" => l["service"],
      "trace_id" => l["trace_id"],
      "attributes.custom" => %{"http.route" => "/items"}
    }

  defp apl("where " <> cond, rows) do
    fields = known_fields(rows)
    Enum.filter(rows, &eval(cond, {" or ", " and ", "not"}, fn c -> apl?(c, &1, fields) end))
  end

  defp apl("sort by " <> by, rows) do
    [field, dir] = String.split(by, " ")

    value =
      if field == "duration",
        do: &Axiom.duration_ns(&1[field]),
        else: & &1[field]

    Enum.sort_by(rows, value, String.to_existing_atom(dir))
  end

  defp apl("limit " <> n, rows), do: Enum.take(rows, String.to_integer(n))

  defp apl("getschema", rows),
    do:
      for(
        {n, i} <- Enum.with_index(known_fields(rows)),
        do: %{
          "ColumnName" => n,
          "ColumnOrdinal" => i,
          "ColumnType" => "string",
          "DataType" => "string"
        }
      )

  defp apl("summarize n = count() by v = tostring(" <> ref, rows) do
    fields = known_fields(rows)

    rows
    |> Enum.group_by(&to_string(apl_value(String.trim_trailing(ref, ")"), &1, fields)))
    |> Enum.map(fn {v, rs} -> %{"v" => v, "n" => length(rs)} end)
  end

  defp known_fields(rows), do: rows |> Enum.flat_map(&Map.keys/1) |> Enum.uniq()

  defp apl_value(ref, row, fields) do
    path =
      case Regex.scan(~r/\['((?:[^'\\]|\\.)*)'\]|\["((?:[^"\\]|\\.)*)"\]/, ref) do
        [] -> [ref]
        parts -> Enum.map(parts, &List.last/1)
      end

    if fields != [] and hd(path) not in fields, do: raise("invalid field #{hd(path)}")
    Enum.reduce(path, row, &(&2 && &2[&1]))
  end

  defp apl?(c, row, fields) do
    v = &apl_value(&1, row, fields)
    ref = "(\\w+|(?:\\[(?:'(?:[^'\\\\]|\\\\.)*'|\"(?:[^\"\\\\]|\\\\.)*\")\\])+)"

    rule(c, [
      {~r/\A1 == 0\z/, fn [] -> false end},
      {~r/\A_time (>=|<) datetime\("(.*)"\)\z/,
       fn [op, t] ->
         {a, b} = {Common.iso_ns(row["_time"]), Common.iso_ns(t)}
         if op == "<", do: a < b, else: a >= b
       end},
      {~r/\Aisnull\(#{ref}\)\z/, fn [k] -> v.(k) == nil end},
      {~r/\A#{ref} (==|!=) true\z/, fn [k, op] -> op == "==" == (v.(k) == true) end},
      {~r/\A(?:tostring\()?#{ref}\)? == (".*")\z/s,
       fn [k, s] -> to_string(v.(k)) == unquoted(s) end},
      {~r/\Atolower\(#{ref}\) (==|!=) (".*")\z/s,
       fn [k, op, s] -> v.(k) != nil and op == "==" == (String.downcase(v.(k)) == unquoted(s)) end},
      {~r/\Atolower\(tostring\(#{ref}\)\) in \((.*)\)\z/s,
       fn [k, list] -> String.downcase(to_string(v.(k))) in Jason.decode!("[#{list}]") end},
      {~r/\A#{ref} in \((.*)\)\z/s, fn [k, list] -> v.(k) in Jason.decode!("[#{list}]") end},
      {~r/\A#{ref} contains_cs (".*")\z/s, fn [k, s] -> String.contains?(v.(k), unquoted(s)) end},
      {~r/\A#{ref} matches regex (".*")\z/s,
       fn [k, s] -> v.(k) =~ Regex.compile!(unquoted(s)) end},
      {~r/\A(\w+) (>=|<=) (\d+)\z/, fn [k, op, n] -> compare(v.(k), op, n) end}
    ])
  end

  defp mpl?(c, labels) do
    rule(c, [
      {~r/\A`([^`]+)` == (".*")\z/s, fn [k, s] -> labels[k] == unquoted(s) end},
      # every tag of the store is a string
      {~r/\A`([^`]+)` == ([\w.-]+)\z/, fn _ -> false end},
      {~r{\A`([^`]+)` (==|!=) #/(.*)/\z}s,
       fn [k, op, re] -> op == "==" == (to_string(labels[k]) =~ Regex.compile!(re)) end}
    ])
  end

  # --- DQL ---

  defp dql(["fetch " <> table | stages], {from, to}, st) do
    {rows, time} =
      if table == "logs",
        do: {Enum.map(st.logs, &dynatrace_log/1), "timestamp"},
        else: {Enum.map(st.spans, &dynatrace_span/1), "start_time"}

    rows = Enum.filter(rows, &(Common.iso_ns(&1[time]) >= from and Common.iso_ns(&1[time]) < to))
    Enum.reduce(stages, rows, &dql_stage/2)
  end

  defp dql(["metrics", "fields metric.key", "dedup metric.key", "limit 1000"], _window, st),
    do: Enum.map(metric_names(st), &%{"metric.key" => &1})

  defp dql(["timeseries " <> rest, "limit 1000"], {from, to}, st) do
    [_, function, name, by, filter, secs] =
      Regex.run(
        ~r/\Av = (\w+)\(`([^`]+)`\)(?:, by: \{(.*?)\})?(?:, filter: \{(.*)\})?, interval: (\d+)s\z/s,
        rest
      )

    {from, to, step} = {div(from, 1_000_000), div(to, 1_000_000), String.to_integer(secs) * 1000}
    pred = &(filter == "" or eval(filter, {" or ", " and ", "not "}, fn c -> dql?(c, &1) end))

    for {labels, points} <-
          buckets(
            st,
            name,
            {from, to, step},
            split_list(String.replace(by, "`", "")),
            function,
            pred
          ) do
      points = Map.new(points)
      start = div(from, step) * step

      Map.merge(labels, %{
        "timeframe" => %{"start" => Common.iso(start), "end" => Common.iso(to)},
        "interval" => to_string(step * 1_000_000),
        "v" => Enum.map(start..(to - 1)//step, &points[&1])
      })
    end
  end

  defp dql_stage("filter " <> c, rows),
    do: Enum.filter(rows, &eval(c, {" or ", " and ", "not "}, fn c -> dql?(c, &1) end))

  defp dql_stage("limit " <> n, rows), do: Enum.take(rows, String.to_integer(n))
  defp dql_stage("fields span.id", rows), do: Enum.map(rows, &Map.take(&1, ["span.id"]))

  defp dql_stage("sort n desc", rows), do: Enum.sort_by(rows, &String.to_integer(&1["n"]), :desc)

  defp dql_stage("sort duration desc", rows),
    do: Enum.sort_by(rows, &String.to_integer(&1["duration"]), :desc)

  defp dql_stage("sort " <> by, rows) do
    [field, dir] = String.split(by, " ")
    Enum.sort_by(rows, & &1[field], String.to_existing_atom(dir))
  end

  defp dql_stage("summarize n = count(), by: {v = toString(`" <> rest, rows) do
    k = String.replace_suffix(rest, "`)}", "")

    rows
    |> Enum.group_by(& &1[k])
    |> Enum.map(fn {v, rs} -> %{"v" => to_string(v), "n" => to_string(length(rs))} end)
  end

  defp dql?(c, r) do
    k = &String.replace(&1, "`", "")
    ref = "(`[^`]+`|[\\w.]+)"
    same? = fn a, b -> a != nil and to_string(a) == b end

    rule(c, [
      {~r/\AisNull\(#{ref}\)\z/, fn [f] -> r[k.(f)] == nil end},
      {~r/\AisNotNull\(#{ref}\)\z/, fn [f] -> r[k.(f)] != nil end},
      # an id is no text in Grail
      {~r/\Atrace\.id == toUid\((".*")\)\z/, fn [v] -> r["trace.id"] == unquoted(v) end},
      {~r/\Ain\(trace\.id, \{(.*)\}\)\z/,
       fn [list] ->
         r["trace.id"] in (~r/toUid\("(\w+)"\)/ |> Regex.scan(list) |> Enum.map(&List.last/1))
       end},
      {~r/\Ain\(lower\(coalesce\(loglevel, status\)\), \{(.*)\}\)\z/s,
       fn [list] ->
         String.downcase(r["loglevel"] || r["status"]) in Jason.decode!("[#{list}]")
       end},
      {~r/\Ain\(#{ref}, \{(.*)\}\)\z/s,
       fn [f, list] -> r[k.(f)] in Jason.decode!("[#{list}]") end},
      {~r/\Acontains\(content, (".*")\)\z/s,
       fn [v] -> String.contains?(r["content"], unquoted(v)) end},
      {~r/\A(?:toString\()?#{ref}\)? (==|!=) (".*")\z/s,
       fn [f, op, v] -> r[k.(f)] != nil and op == "==" == same?.(r[k.(f)], unquoted(v)) end},
      {~r/\A(\w+) (>=|<=) (\d+)\z/, fn [f, op, n] -> compare(r[f], op, n) end}
    ])
  end

  defp dynatrace_span(s) do
    %{
      "start_time" => Common.ns_iso(s["start_ns"]),
      "end_time" => Common.ns_iso(s["end_ns"]),
      "duration" => to_string(s["end_ns"] - s["start_ns"]),
      "trace.id" => s["trace_id"],
      "span.id" => s["span_id"],
      "span.parent_id" => s["parent_span_id"],
      "span.name" => s["name"],
      "span.kind" => "server",
      "span.status_code" => Enum.at([nil, "ok", "error"], s["status_code"]),
      "span.status_message" => s["status_message"],
      "service.name" => s["service"],
      "http.route" => s["attributes"]["http.route"],
      "deployment.environment" => "prod",
      "span.events" => [
        %{
          "span_event.name" => "retry",
          "timestamp" => Common.ns_iso(s["start_ns"]),
          "attempt" => 2
        }
      ]
    }
  end

  defp dynatrace_log(l),
    do: %{
      "timestamp" => Common.ns_iso(l["time_ns"]),
      "content" => l["body"],
      "loglevel" => String.upcase(l["severity_text"]),
      "status" => String.upcase(l["severity_text"]),
      "service.name" => l["service"],
      "trace_id" => l["trace_id"],
      "http.route" => "/items"
    }

  # --- expressions ---

  # a boolean expression over `leaf.(condition)`; `words` are the vendor's or, and, not
  defp eval(expr, words, leaf),
    do: holds?(memo({expr, words}, fn -> parse(expr, words) end), leaf)

  # a condition is parsed once per request, not once per row
  defp memo(key, fun) do
    case Process.get(key) do
      nil -> fun.() |> tap(&Process.put(key, &1))
      known -> known
    end
  end

  defp holds?({:or, parts}, leaf), do: Enum.any?(parts, &holds?(&1, leaf))
  defp holds?({:and, parts}, leaf), do: Enum.all?(parts, &holds?(&1, leaf))
  defp holds?({:not, part}, leaf), do: not holds?(part, leaf)
  defp holds?({:leaf, c}, leaf), do: leaf.(c)

  defp parse(expr, {bor, band, bnot} = words) do
    expr = String.trim(expr)
    ors = split(expr, bor)
    ands = split(expr, band)

    cond do
      length(ors) > 1 ->
        {:or, Enum.map(ors, &parse(&1, words))}

      length(ands) > 1 ->
        {:and, Enum.map(ands, &parse(&1, words))}

      String.starts_with?(expr, bnot) ->
        {:not, parse(String.replace_prefix(expr, bnot, ""), words)}

      wrapped?(expr) ->
        parse(String.slice(expr, 1..-2//1), words)

      true ->
        {:leaf, expr}
    end
  end

  # whether the first parenthesis closes at the end: without the pair, the rest still balances
  defp wrapped?("(" <> _ = expr),
    do: String.ends_with?(expr, ")") and balanced?(String.slice(expr, 1..-2//1))

  defp wrapped?(_), do: false

  defp balanced?(s) do
    plain = Regex.replace(~r/"(?:[^"\\]|\\.)*"|'(?:[^'\\]|\\.)*'|`[^`]*`/s, s, "")

    plain
    |> String.graphemes()
    |> Enum.reduce_while(0, fn
      "(", n -> {:cont, n + 1}
      ")", 0 -> {:halt, -1}
      ")", n -> {:cont, n - 1}
      _, n -> {:cont, n}
    end) == 0
  end

  # `s` at each `sep` outside quotes and brackets
  defp split(s, sep), do: split(s, sep, "", 0, [])

  defp split("", _sep, part, _depth, acc), do: Enum.reverse([part | acc])

  defp split(s, sep, part, depth, acc) do
    quoted = Regex.run(~r/\A(?:"(?:[^"\\]|\\.)*"|r'[^']*'|'(?:[^'\\]|\\.)*'|`[^`]*`)/s, s)

    cond do
      quoted ->
        [q] = quoted

        split(
          binary_part(s, byte_size(q), byte_size(s) - byte_size(q)),
          sep,
          part <> q,
          depth,
          acc
        )

      depth == 0 and String.starts_with?(s, sep) ->
        split(String.replace_prefix(s, sep, ""), sep, "", 0, [part | acc])

      true ->
        <<c::utf8, rest::binary>> = s
        depth = depth + (if(c in ~c"([{", do: 1, else: 0) - if(c in ~c")]}", do: 1, else: 0))
        split(rest, sep, part <> <<c::utf8>>, depth, acc)
    end
  end

  defp rule(c, rules) do
    {i, args} =
      memo({:rule, c}, fn -> rules |> Enum.with_index() |> Enum.find_value(&args(&1, c)) end) ||
        raise "the fake does not know the condition #{c}"

    {_, fun} = Enum.at(rules, i)
    fun.(args)
  end

  defp args({{re, _fun}, i}, c), do: with([_ | args] <- Regex.run(re, c), do: {i, args})

  defp catch_error_message(fun) do
    {:ok, fun.()}
  rescue
    e in RuntimeError -> {:error, e.message}
  end

  defp compare(nil, _op, _n), do: false
  defp compare(v, ">=", n), do: v >= String.to_integer(n)
  defp compare(v, "<=", n), do: v <= String.to_integer(n)

  defp unquoted(~s(") <> _ = s), do: Jason.decode!(s)
  defp unquoted(s), do: s

  defp sql_literals(list) do
    memo({:literals, list}, fn ->
      for [_, s] <- Regex.scan(~r/'((?:[^'\\]|\\.)*)'/s, list),
          do: String.replace(s, ~r/\\(.)/s, "\\1")
    end)
  end

  defp pad(list, n), do: list ++ List.duplicate("", n - length(list))
  defp split_list(""), do: []
  defp split_list(s), do: s |> String.split(",") |> Enum.map(&String.trim/1)

  # --- metrics ---

  defp metric_names(st), do: st.samples |> Enum.map(& &1["name"]) |> Enum.uniq() |> Enum.sort()

  # OpenTelemetry's name of the service label
  defp labels(sample, service \\ "service.name") do
    {job, rest} = Map.pop(sample["labels"], "job")
    Map.put(rest, service, job)
  end

  # [{labels, [{bucket start, value}]}]; `by` is `:all` for every series on its own
  defp buckets(st, name, {from, to, step}, by, agg, pred) do
    for(
      {s, l} <- Enum.map(st.samples, &{&1, labels(&1)}),
      s["name"] == name,
      s["ts_ms"] >= from and s["ts_ms"] < to,
      pred.(l),
      do: {l, s}
    )
    |> Enum.group_by(fn {l, _} -> split_by(l, by) end, &elem(&1, 1))
    |> Enum.map(fn {l, samples} ->
      points =
        samples
        |> Enum.group_by(&(div(&1["ts_ms"], step) * step), & &1["value"])
        |> Enum.map(fn {t, vs} -> {t, aggregate(agg, vs)} end)
        |> Enum.sort()

      {l, points}
    end)
  end

  defp split_by(labels, :all), do: labels

  # Datadog's own name for the service tag
  defp split_by(labels, by),
    do:
      for(
        k <- by,
        v = labels[if(k == "service", do: "service.name", else: k)],
        into: %{},
        do: {k, v}
      )

  defp aggregate("sum", vs), do: Enum.sum(vs)
  defp aggregate("min", vs), do: Enum.min(vs)
  defp aggregate("max", vs), do: Enum.max(vs)
  defp aggregate("count", vs), do: length(vs)
  defp aggregate(avg, vs) when avg in ["avg", "average"], do: Enum.sum(vs) / length(vs)

  defp url(conn), do: "http://127.0.0.1:#{conn.port}"
end
