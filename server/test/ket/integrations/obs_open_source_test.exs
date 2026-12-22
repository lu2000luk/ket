defmodule Ket.Integrations.ObsOpenSourceTest do
  # #398 (21 §3.3–§3.4): the #397 kind suite (Ket.Integrations.ObsKindsTest) for the open-source kinds openobserve,
  # signoz, uptrace, hyperdx, otel_clickhouse and elastic_apm, for every signal their matrix claims, against
  # Ket.Test.FakeObs with Ket.Test.FakeObsVendors: test/2 and auth headers, live pull (cursor, overlap, vendor paging,
  # 429), backfill (Retry-After), every normalized query shape, export wire goldens (test/support/golden/wire/obs),
  # push guides. The two ClickHouse kinds run their SQL on the dev-deps ClickHouse, in a database of their own with the
  # exporter's tables. The app env and Oban are node-global: not async.
  use Ket.RepoCase, async: false

  alias Ket.{Integrations, Ops, Repo}
  alias Ket.Integrations.{Integration, Kinds, Obs}
  alias Ket.Integrations.Obs.{Common, ElasticAPM.Docs, Otlp, Prometheus}
  alias Ket.Obs.Query
  alias Ket.Test.{ConnectorsFixture, FakeObs, Golden}

  @min 60_000
  @all ~w(traces logs metrics)
  @ch [hostname: ConnectorsFixture.pg_host(), port: 18_123, username: "ket", password: "ket"]
  @basic %{"username" => "ket", "password" => "tok"}
  @kinds %{
    "openobserve" => {:openobserve, @basic},
    "signoz" => {:signoz, %{"api_key" => "tok"}},
    "uptrace" => {:uptrace, %{"bearer_token" => "tok"}},
    "hyperdx" => {:clickhouse, @basic},
    "otel_clickhouse" => {:clickhouse, @basic},
    "elastic_apm" => {:elastic, %{"api_key" => "tok"}}
  }

  defmodule Sink do
    @moduledoc false
    def write(_inst, _env_id, sig, req, token) do
      items =
        case sig do
          "traces" -> Otlp.spans(req)
          "logs" -> Otlp.logs(req)
          "metrics" -> Otlp.points(req)
        end

      send(self(), {:page, sig, token, items})
      {:ok, %{"read" => length(items), "written" => length(items)}}
    end
  end

  setup do
    c = ConnectorsFixture.tenancy()
    on_exit(ConnectorsFixture.allow_hosts())
    now = div(System.os_time(:millisecond), @min) * @min
    Map.merge(c, %{now: now, target: %{org_id: c.org, project_id: c.project, env_id: c.env}})
  end

  # --- data ---------------------------------------------------------------------------------------------------------

  # 12 traces (web → api, one every 10 min, the newest 30 s old; trace 4 failed and took 2 s), a log line per trace, a
  # counter sample a minute for 3 hours
  defp data(now) do
    spans =
      for t <- 1..12, start = now - 30_000 - (t - 1) * 10 * @min do
        status = if t == 4, do: 2, else: 0
        took = if t == 4, do: 2000, else: 20

        [
          span(t, t * 2, nil, "web", "GET /items", start, {status, took}),
          span(t, t * 2 + 1, t * 2, "api", "SELECT items", start + 5, {0, 10})
        ]
      end

    logs =
      for t <- 1..12 do
        log(
          now - 15_000 - (t - 1) * 10 * @min,
          if(t == 7, do: ~S(it's 100% \ done), else: "served items #{t}"),
          if(t == 4, do: {"error", 17}, else: {"info", 9}),
          hex(t, 32)
        )
      end

    samples =
      for m <- 0..180, code <- ["200", "500"] do
        %{
          "name" => "http_requests_total",
          "labels" => %{"job" => "api", "code" => code},
          "ts_ms" => now - m * @min,
          "value" => (180 - m) * if(code == "200", do: 10, else: 1)
        }
      end

    %{spans: List.flatten(spans), logs: logs, samples: samples}
  end

  # 2500 spans and log lines of service `bulk` within 25 s, two per time
  defp bulk(at) do
    spans =
      for n <- 1..2500,
          do: span(1000 + n, 100_000 + n, nil, "bulk", "tick", at + 20 * div(n, 2), {0, 1})

    logs =
      for n <- 1..2500,
          do: log(at + 20 * div(n, 2), "tick #{n}", {"info", 9}, hex(1000 + n, 32), "bulk")

    %{spans: spans, logs: logs, samples: []}
  end

  defp span(t, s, parent, svc, name, start_ms, {status, took}) do
    %{
      "trace_id" => hex(t, 32),
      "span_id" => hex(s, 16),
      "parent_span_id" => parent && hex(parent, 16),
      "name" => name,
      "kind" => 2,
      "status_code" => status,
      "status_message" => if(status == 2, do: "boom", else: ""),
      "service" => svc,
      "start_ns" => start_ms * 1_000_000 + 123_000,
      "end_ns" => (start_ms + took) * 1_000_000 + 123_000,
      "attributes" => %{"http.route" => "/items"},
      "resource" => %{"deployment.environment" => "prod"},
      "events" => []
    }
  end

  defp log(ms, body, {text, number}, trace_id, service \\ "web"),
    do: %{
      "time_ns" => ms * 1_000_000,
      "service" => service,
      "severity_text" => text,
      "severity_number" => number,
      "body" => body,
      "trace_id" => trace_id,
      "span_id" => nil,
      "attributes" => %{"http.route" => "/items"},
      "resource" => %{}
    }

  defp hex(n, w),
    do: n |> Integer.to_string(16) |> String.downcase() |> String.pad_leading(w, "0")

  # --- installs -----------------------------------------------------------------------------------------------------

  defp install(c, kind, data, config \\ %{}, creds \\ %{}) do
    {vendor, auth} = @kinds[kind]
    f = FakeObs.start(data, "tok", vendor)
    on_exit(fn -> FakeObs.stop(f) end)

    config =
      %{"base_url" => f.url}
      |> Map.merge(settings(kind, data))
      |> Map.merge(if kind == "otel_clickhouse", do: %{}, else: %{"export_endpoint" => f.url})
      |> Map.merge(config)

    attrs = %{kind: kind, name: kind, config: config, credentials: Map.merge(auth, creds)}
    {:ok, i, _} = Integrations.create(c.target, attrs, "test")
    {:ok, inst} = Integrations.resolved(i, c.env)
    {:ok, mod} = Kinds.fetch(kind)
    %{i: i, inst: inst, mod: mod, f: f}
  end

  defp settings("uptrace", _),
    do: %{"project_id" => "1", "metric_selectors" => ["http_requests_total"]}

  defp settings(kind, data) when kind in ["hyperdx", "otel_clickhouse"],
    do: %{"database" => clickhouse(data), "metric_names" => ["http_requests_total"]}

  defp settings(_kind, _), do: %{"metric_selectors" => ["http_requests_total"]}

  # the exporter's tables (the columns Ket reads) in a database of their own, filled with `data`
  defp clickhouse(data) do
    db = "ket_obs_" <> Base.encode16(:crypto.strong_rand_bytes(5), case: :lower)
    {:ok, ch} = Ch.start_link(@ch)
    map = "Map(LowCardinality(String), String)"

    metric = fn table, columns ->
      "CREATE TABLE #{db}.#{table} (ServiceName LowCardinality(String), MetricName LowCardinality(String), " <>
        "MetricUnit String, Attributes #{map}, TimeUnix DateTime, #{columns}) ENGINE = MergeTree " <>
        "ORDER BY (ServiceName, MetricName, TimeUnix)"
    end

    tables = [
      "CREATE DATABASE #{db}",
      """
      CREATE TABLE #{db}.otel_traces (Timestamp DateTime64(9), TraceId String, SpanId String, ParentSpanId String,
        SpanName LowCardinality(String), SpanKind LowCardinality(String), ServiceName LowCardinality(String),
        ResourceAttributes #{map}, SpanAttributes #{map}, Duration UInt64, StatusCode LowCardinality(String),
        StatusMessage String, Events Nested (Timestamp DateTime64(9), Name LowCardinality(String), Attributes #{map}),
        Links Nested (TraceId String, SpanId String, TraceState String, Attributes #{map}))
      ENGINE = MergeTree PARTITION BY toDate(Timestamp) ORDER BY (ServiceName, SpanName, toDateTime(Timestamp))
      """,
      """
      CREATE TABLE #{db}.otel_logs (Timestamp DateTime64(9), TraceId String, SpanId String,
        SeverityText LowCardinality(String), SeverityNumber UInt8, ServiceName LowCardinality(String), Body String,
        ResourceAttributes #{map}, LogAttributes #{map})
      ENGINE = MergeTree PARTITION BY toDate(Timestamp) ORDER BY (ServiceName, Timestamp)
      """,
      metric.("otel_metrics_gauge", "Value Float64"),
      metric.("otel_metrics_sum", "Value Float64"),
      metric.("otel_metrics_histogram", "Count UInt64, Sum Float64"),
      metric.("otel_metrics_exp_histogram", "Count UInt64, Sum Float64"),
      metric.("otel_metrics_exponential_histogram", "Count UInt64, Sum Float64"),
      metric.("otel_metrics_summary", "Count UInt64, Sum Float64")
    ]

    for sql <- tables, do: Ch.query!(ch, sql)
    insert(ch, "#{db}.otel_traces", data[:spans] || [], &span_values/1)
    insert(ch, "#{db}.otel_logs", data[:logs] || [], &log_values/1)
    insert(ch, "#{db}.otel_metrics_sum", data[:samples] || [], &sample_values/1)

    if data[:samples] not in [nil, []] do
      t = "toDateTime(#{div(hd(data.samples)["ts_ms"], 1000)})"

      Ch.query!(
        ch,
        "INSERT INTO #{db}.otel_metrics_histogram VALUES ('api', 'http.duration', 'ms', map('code', '200'), #{t}, 4, 10.5)"
      )
    end

    GenServer.stop(ch)

    on_exit(fn ->
      {:ok, ch} = Ch.start_link(@ch)
      Ch.query!(ch, "DROP DATABASE IF EXISTS #{db}")
      GenServer.stop(ch)
    end)

    db
  end

  defp insert(_ch, _table, [], _values), do: :ok

  defp insert(ch, table, rows, values),
    do: Ch.query!(ch, "INSERT INTO #{table} VALUES " <> Enum.map_join(rows, ", ", values))

  defp span_values(s) do
    status = Enum.at(~w(Unset Ok Error), s["status_code"])
    ns = "fromUnixTimestamp64Nano(#{s["start_ns"]})"

    "(#{ns}, '#{s["trace_id"]}', '#{s["span_id"]}', '#{s["parent_span_id"]}', '#{s["name"]}', 'Server', " <>
      "'#{s["service"]}', map('service.name', '#{s["service"]}', 'deployment.environment', 'prod'), " <>
      "map('http.route', '/items'), #{s["end_ns"] - s["start_ns"]}, '#{status}', '#{s["status_message"]}', " <>
      "[#{ns}], ['retry'], [map('attempt', '2')], [], [], [], [])"
  end

  defp log_values(l) do
    "(fromUnixTimestamp64Nano(#{l["time_ns"]}), '#{l["trace_id"]}', '', '#{l["severity_text"]}', " <>
      "#{l["severity_number"]}, '#{l["service"]}', #{Common.sql_string(l["body"], :backslash)}, map(), " <>
      "map('http.route', '/items'))"
  end

  defp sample_values(m),
    do:
      "('api', '#{m["name"]}', '1', map('code', '#{m["labels"]["code"]}'), " <>
        "toDateTime(#{div(m["ts_ms"], 1000)}), #{m["value"]})"

  defp sync(x, args, now) do
    args = Map.merge(%{kind: :sync, params: %{}, cursor: %{}}, args)
    x.mod.sync(x.inst, args, now: now, sink: Sink, sleep: &send(self(), {:slept, &1}))
  end

  defp pages do
    receive do
      {:page, sig, token, items} -> [{sig, token, items} | pages()]
    after
      0 -> []
    end
  end

  defp only(x, sig), do: put_in(x.inst.config["pull_signals"], [sig])

  # --- the suite ----------------------------------------------------------------------------------------------------

  test "each kind is in the catalog with a matrix for the three signals and nothing left to verify" do
    catalog = Map.new(Integrations.kinds(), &{&1.kind, &1})

    for {kind, _} <- @kinds do
      k = catalog[kind]

      for cap <- ~w(push pull federated backfill),
          do: assert(k.matrix[cap]["signals"] == @all, kind)

      assert k.matrix["verify"] == []
      assert ~w(otel_pull otel_backfill otel_federated) -- k.capabilities == [], kind
      assert "telemetry_sink" in k.capabilities == (kind != "otel_clickhouse"), kind
      assert k.syncs and k.queries

      for {key, prop} <- k.config_schema["properties"],
          do: assert(is_binary(prop["title"]), "#{kind} #{key}")
    end

    assert catalog["signoz"].matrix["export"]["signals"] == @all
    assert catalog["otel_clickhouse"].matrix["export"]["signals"] == []
  end

  test "test/2 and health/2 pass with the key and fail without it", c do
    for {kind, _} <- @kinds do
      x = install(c, kind, %{})
      assert {:ok, _} = x.mod.test(x.inst, []), kind
      assert :ok = x.mod.health(x.inst, []), kind

      bad = Map.new(x.inst.credentials, fn {k, _} -> {k, "nope"} end)
      assert {:error, msg} = x.mod.test(%{x.inst | credentials: bad}, []), kind
      assert msg =~ "401" and msg =~ "credentials", kind
      assert {:error, _} = x.mod.health(%{x.inst | credentials: bad}, []), kind

      # a busy vendor is reachable
      FakeObs.rate_limit(x.f, 2)
      assert {:ok, _} = x.mod.test(x.inst, []), kind
      assert :ok = x.mod.health(x.inst, []), kind
    end
  end

  for {kind, _} <- @kinds do
    describe kind do
      @kind kind

      test "pulls every signal from the cursor minus the overlap", c do
        x = install(c, @kind, data(c.now))
        assert {:ok, st, cursor} = sync(x, %{}, c.now)
        assert st["read"] > 0
        first = pages()

        for sig <- @all do
          assert %{"to" => to, "newest" => newest} = cursor["pull"][sig], sig
          assert to == c.now and newest <= c.now and newest > c.now - 3 * @min, sig
          assert {^sig, token, [_ | _]} = List.keyfind(first, sig, 0), sig
          assert token == Obs.token(x.inst, sig, c.now - 180_000, c.now), sig
        end

        later = c.now + @min
        assert {:ok, _, cursor2} = sync(x, %{cursor: cursor}, later)

        for {sig, token, _} <- pages() do
          assert token == Obs.token(x.inst, sig, c.now - 120_000, later), sig
          assert cursor2["pull"][sig]["to"] == later, sig
        end

        saved = Repo.get!(Integration, x.i.id)
        assert Map.keys(saved.cursor["pull"]) -- @all == []
        assert Obs.freshness(x.mod, %{saved | cursor: cursor2}, later) == :ok

        assert {:degraded, _} =
                 Obs.freshness(x.mod, %{saved | cursor: cursor2}, later + 10 * @min)
      end

      test "normalizes spans, log records and points", c do
        x = install(c, @kind, data(c.now))
        req = &%{signal: &1, from_ms: c.now - 40 * @min, to_ms: c.now, limit: 1000}

        assert {:ok, %{full: false, count: 8, request: spans}} =
                 x.mod.pull(x.inst, req.("traces"), [])

        spans = Map.new(Otlp.spans(spans), &{&1["span_id"], &1})
        failed = spans[hex(8, 16)]
        start = (c.now - 30_000 - 30 * @min) * 1_000_000 + 123_000

        assert %{
                 "name" => "GET /items",
                 "kind" => 2,
                 "status_code" => 2,
                 "service" => "web",
                 "parent_span_id" => nil,
                 "start_ns" => ^start
               } = failed

        assert failed["trace_id"] == hex(4, 32)
        assert failed["end_ns"] - failed["start_ns"] == 2_000_000_000
        assert "/items" in Map.values(failed["attributes"])
        assert "prod" in Map.values(failed["resource"]) or @kind == "uptrace"

        assert %{"parent_span_id" => parent, "service" => "api", "status_code" => 0} =
                 spans[hex(9, 16)]

        assert parent == hex(8, 16)

        # Elastic stores span events as log documents
        if @kind != "elastic_apm",
          do: assert([%{"name" => "retry", "attributes" => %{"attempt" => _}}] = failed["events"])

        assert {:ok, %{count: 4, request: logs}} = x.mod.pull(x.inst, req.("logs"), [])
        [log] = logs |> Otlp.logs() |> Enum.filter(&(&1["severity_number"] == 17))
        assert log["body"] == "served items 4" and log["service"] == "web"
        assert log["trace_id"] == hex(4, 32) and String.downcase(log["severity_text"]) == "error"
        assert log["time_ns"] == (c.now - 15_000 - 30 * @min) * 1_000_000
        assert "/items" in Map.values(log["attributes"])

        assert {:ok, %{count: 80, request: points}} = x.mod.pull(x.inst, req.("metrics"), [])
        points = Otlp.points(points)

        assert Enum.all?(
                 points,
                 &(&1["name"] == "http_requests_total" and &1["service"] == "api")
               )

        assert points |> Enum.map(& &1["labels"]["code"]) |> Enum.uniq() |> Enum.sort() == [
                 "200",
                 "500"
               ]

        at = c.now - 10 * @min
        assert Enum.any?(points, &(&1["ts_ms"] == at and &1["value"] == 1700.0))
      end

      test "a window over the vendor's page size is read whole, and one over the limit is full",
           c do
        at = c.now - 5 * @min
        x = install(c, @kind, bulk(at))

        for {sig, read} <- [{"traces", &Otlp.spans/1}, {"logs", &Otlp.logs/1}] do
          req = %{signal: sig, from_ms: at, to_ms: at + @min, limit: 6000}
          assert {:ok, %{count: 2500, full: false} = page} = x.mod.pull(x.inst, req, []), sig
          key = if sig == "traces", do: "span_id", else: "body"
          assert page.request |> read.() |> Enum.uniq_by(& &1[key]) |> length() == 2500, sig

          # uptrace's rows of both signals share a request
          if @kind != "uptrace",
            do:
              assert(
                {:ok, %{count: 1500, full: true}} = x.mod.pull(x.inst, %{req | limit: 1500}, []),
                sig
              ),
            else: assert({:ok, %{full: true}} = x.mod.pull(x.inst, %{req | limit: 1500}, []), sig)

          for filter <- [%{"services" => ["web"]}, %{"exclude_services" => ["bulk"]}] do
            inst = %{x.inst | config: Map.merge(x.inst.config, filter)}
            assert {:ok, %{count: 0, full: false}} = x.mod.pull(inst, req, []), sig
          end
        end
      end

      test "a 429 stops a pull without moving the cursor", c do
        x = install(c, @kind, data(c.now))

        for sig <- @all do
          FakeObs.rate_limit(x.f, 1)
          assert {:ok, %{"rate_limited" => true}, cursor} = sync(only(x, sig), %{}, c.now)
          assert cursor["pull"][sig] == %{}, sig
          assert pages() == []
        end
      end

      test "a backfill waits Retry-After and reads the whole range", c do
        x = install(c, @kind, data(c.now), %{"page_size" => 100})
        range = %{"from" => Common.iso(c.now - 180 * @min), "to" => Common.iso(c.now + 1000)}

        for {sig, id, n} <- [
              {"traces", "span_id", 24},
              {"logs", "body", 12},
              {"metrics", nil, 362}
            ] do
          FakeObs.rate_limit(x.f, 2, 2)
          params = Map.put(range, "signals", [sig])
          assert {:ok, st, cursor} = sync(x, %{kind: :backfill, params: params}, c.now), sig
          assert st["rate_limit_waits"] == 2, sig
          assert_received {:slept, 2000}
          assert_received {:slept, 2000}
          assert cursor["backfill"]["done"], sig

          items = Enum.flat_map(pages(), &elem(&1, 2))
          key = &if(id, do: &1[id], else: {&1["ts_ms"], &1["labels"]})
          assert items |> Enum.uniq_by(key) |> length() == n, sig
        end
      end

      test "answers trace_get and trace_search", c do
        x = install(c, @kind, data(c.now))
        ask = &x.mod.query(x.inst, elem(Query.new(&1, &2), 1), [])
        window = %{"from_ms" => c.now - 120 * @min, "to_ms" => c.now}

        assert {:ok, %{"spans" => spans}} = ask.("trace_get", %{"trace_id" => hex(4, 32)})
        assert spans |> Enum.map(& &1["span_id"]) |> Enum.sort() == [hex(8, 16), hex(9, 16)]
        assert {:error, "trace not found"} = ask.("trace_get", %{"trace_id" => hex(99, 32)})

        search = &ask.("trace_search", Map.merge(window, &1))
        assert {:ok, %{"traces" => traces}} = search.(%{"service" => "web"})
        assert length(traces) == 12
        assert traces == Enum.sort_by(traces, & &1["start_ms"], :desc)
        assert {:ok, %{"traces" => [_, _]}} = search.(%{"service" => "web", "limit" => 2})

        # the Tempo fake behind uptrace ignores the TraceQL
        unless @kind == "uptrace" do
          for q <- [%{"status" => "error"}, %{"min_duration_ms" => 1000}] do
            assert {:ok, %{"traces" => [t], "partial" => false}} = search.(q)
            assert t["trace_id"] == hex(4, 32) and t["error_count"] == 1 and t["span_count"] == 2
            assert t["root_name"] == "GET /items" and t["duration_ms"] == 2000.0
          end

          assert {:ok, %{"traces" => [_ | _]}} =
                   search.(%{"attributes" => %{"http.route" => "/items"}})

          assert {:ok, %{"traces" => []}} =
                   search.(%{"attributes" => %{"http.route" => "/other"}})

          assert {:ok, %{"traces" => [_ | _]}} = search.(%{"span_name" => "SELECT items"})
          # values are quoted, not pasted
          assert {:ok, %{"traces" => []}} = search.(%{"service" => ~S(web' OR '1'='1)})
          assert {:ok, %{"traces" => []}} = search.(%{"span_name" => ~S(a\' OR 1=1 --)})
        end
      end

      # the Tempo fake behind uptrace ignores the TraceQL
      if kind != "uptrace" do
        test "a search by duration finds long traces without a long span, and the slowest ones",
             c do
          at = c.now - 60 * @min

          # one trace of ten spans of 300 ms one after the other, two with a long span, then 70 short newer ones
          chain =
            for n <- 0..9, do: span(900, 9000 + n, nil, "web", "step", at + n * 300, {0, 300})

          long =
            for {t, took} <- [{901, 4000}, {902, 2000}],
                do: span(t, 9100 + t, nil, "web", "slow", at + t, {0, took})

          short =
            for t <- 1..70, do: span(t, t, nil, "web", "fast", at + 10 * @min + t * 100, {0, 5})

          window = %{"from_ms" => at - @min, "to_ms" => c.now, "service" => "web"}

          search = fn spans, q ->
            x = install(c, @kind, %{spans: spans, logs: [], samples: []})
            # the next install takes the name
            x.i |> Ecto.Changeset.change(name: "old-#{x.i.id}") |> Repo.update!()
            {:ok, q} = Query.new("trace_search", Map.merge(window, q))
            assert {:ok, %{"traces" => ts, "partial" => partial}} = x.mod.query(x.inst, q, [])
            {Enum.map(ts, & &1["trace_id"]), partial}
          end

          [chain_id, a, b] = Enum.map([900, 901, 902], &hex(&1, 32))

          # everything was read: exact
          {ids, false} = search.(chain ++ long ++ short, %{"min_duration_ms" => 1000})
          assert Enum.sort(ids) == [chain_id, a, b]

          assert {[^a, ^chain_id], false} =
                   search.(chain ++ long, %{"order" => "slowest", "limit" => 2})

          # the newest 40 spans are all short: the longest ones lead on, and the answer says it may miss some
          for {q, want} <- [
                {%{"order" => "slowest"}, [a, chain_id]},
                {%{"min_duration_ms" => 1000}, [b, a]}
              ] do
            assert {^want, true} = search.(chain ++ long ++ short, Map.put(q, "limit", 2))
          end
        end
      end

      test "answers log_search", c do
        x = install(c, @kind, data(c.now))
        window = %{"from_ms" => c.now - 180 * @min, "to_ms" => c.now}

        search = fn q ->
          {:ok, q} = Query.new("log_search", Map.merge(window, q))
          assert {:ok, %{"logs" => logs, "partial" => false}} = x.mod.query(x.inst, q, [])
          Enum.map(logs, & &1["body"])
        end

        assert [newest | _] = all = search.(%{})
        assert length(all) == 12 and newest == "served items 1"
        assert search.(%{"direction" => "forward"}) == Enum.reverse(all)
        assert search.(%{"contains" => "items 4", "min_severity" => 17}) == ["served items 4"]
        assert search.(%{"max_severity" => 9, "services" => ["web"]}) == all -- ["served items 4"]
        assert search.(%{"regex" => "items 1[12]$"}) == ["served items 11", "served items 12"]
        assert search.(%{"trace_id" => hex(3, 32)}) == ["served items 3"]
        assert search.(%{"attributes" => %{"http.route" => "/items"}}) == all
        assert search.(%{"attributes" => %{"http.route" => "/x"}}) == []
        assert search.(%{"contains" => ~S(it's 100% \ done)}) == [~S(it's 100% \ done)]
      end

      test "answers metric_range and labels", c do
        x = install(c, @kind, data(c.now))
        ask = &x.mod.query(x.inst, elem(Query.new(&1, &2), 1), [])
        window = %{"from_ms" => c.now - 10 * @min, "to_ms" => c.now}
        range = Map.merge(window, %{"name" => "http_requests_total", "step_s" => 60})

        assert {:ok, %{"series" => series}} =
                 ask.(
                   "metric_range",
                   Map.merge(range, %{"aggregation" => "sum", "by" => ["code"]})
                 )

        assert series |> Enum.map(& &1["labels"]["code"]) |> Enum.sort() == ["200", "500"]
        ok = Enum.find(series, &(&1["labels"]["code"] == "200"))
        assert length(ok["points"]) in 10..11
        assert [t, 1700.0] = Enum.find(ok["points"], fn [_, v] -> v == 1700.0 end)
        assert t == c.now - 10 * @min

        # the Prometheus fake behind openobserve and uptrace ignores aggregations and matchers
        if @kind not in ["openobserve", "uptrace", "signoz"] do
          assert {:ok, %{"series" => [%{"labels" => labels, "points" => [[_, v] | _]}]}} =
                   ask.("metric_range", Map.put(range, "aggregation", "max"))

          assert labels == %{} and v == 1700.0

          only =
            Map.merge(range, %{"aggregation" => "min", "matchers" => [["code", "!=", "200"]]})

          assert {:ok, %{"series" => [%{"points" => [[_, 170.0] | _]}]}} =
                   ask.("metric_range", only)

          assert {:ok, %{"series" => [_ | _]}} = ask.("metric_range", range)
        end

        assert {:ok, %{"values" => names}} =
                 ask.("labels", Map.merge(window, %{"signal" => "metrics", "name" => "__name__"}))

        assert "http_requests_total" in names

        for sig <- @all do
          assert {:ok, %{"names" => [_ | _]}} = ask.("labels", Map.put(window, "signal", sig)),
                 sig
        end

        service = if @kind == "uptrace", do: "resource.service.name", else: "service.name"

        for {sig, name} <- [{"traces", service}, {"logs", "service.name"}] do
          assert {:ok, %{"values" => values}} =
                   ask.("labels", Map.merge(window, %{"signal" => sig, "name" => name}))

          assert "web" in values, sig
        end
      end

      test "a rate limit or a wrong path answers a query with what to do", c do
        x = install(c, @kind, data(c.now))
        {:ok, q} = Query.new("trace_get", %{"trace_id" => hex(4, 32)})
        FakeObs.rate_limit(x.f, 1)
        assert {:error, "rate limited (HTTP 429)" <> _} = x.mod.query(x.inst, q, [])
        assert {:error, m} = x.mod.query(x.inst, %{"op" => "query"}, [])
        assert m =~ "normalized queries"
      end

      test "the push guide renders with placeholders, with an install and without one", c do
        x = install(c, @kind, %{}, %{}, secrets(@kind))

        for input <- [%{integration: @kind}, %{kind: @kind}] do
          assert {:ok, g} = Ops.run("obs.push_guide", c.admin, Map.put(input, :env_id, c.env))
          assert g.kind == @kind and g.signals == @all
          assert g.collector =~ g.vendor_exporter <> ":" and g.collector =~ "otlphttp/ket:"
          assert g.collector =~ "<KET_SECRET_KEY>"
          assert g.alloy =~ ~s(otelcol.exporter.otlphttp "vendor") and g.alloy =~ ".vendor.input"
          assert g.notes != []

          for secret <- Map.values(x.inst.credentials), byte_size(secret) > 3 do
            refute g.collector =~ secret
            refute g.alloy =~ secret
          end
        end
      end
    end
  end

  defp secrets("signoz"), do: %{"ingestion_key" => "ingest-1"}
  defp secrets("uptrace"), do: %{"dsn" => "https://token-1@api.uptrace.dev?grpc=4317"}
  defp secrets("hyperdx"), do: %{"ingestion_key" => "ingest-1"}
  defp secrets("elastic_apm"), do: %{"api_key" => "id1:key1"}
  defp secrets(_), do: %{}

  # --- one kind's own behaviour -------------------------------------------------------------------------------------

  test "ClickHouse: histogram counts and sums, busy servers, and no missing-table surprise", c do
    data = data(c.now)
    x = install(c, "otel_clickhouse", data, %{"metric_names" => ["http.duration", "x_count"]})
    req = %{signal: "metrics", from_ms: c.now - @min, to_ms: c.now + @min, limit: 100}
    assert {:ok, %{request: r}} = x.mod.pull(x.inst, req, [])

    assert r |> Otlp.points() |> Enum.map(&{&1["name"], &1["value"]}) |> Enum.sort() ==
             [{"http.duration_count", 4.0}, {"http.duration_sum", 10.5}]

    {:ok, q} =
      Query.new("metric_range", %{
        "name" => "http.duration_sum",
        "from_ms" => c.now - @min,
        "to_ms" => c.now + @min
      })

    assert {:ok, %{"series" => [%{"labels" => labels, "points" => [[_, 10.5]]}]}} =
             x.mod.query(x.inst, q, [])

    assert labels == %{
             "__name__" => "http.duration_sum",
             "service.name" => "api",
             "code" => "200"
           }

    %{inst: busy} = put_in(x.inst.config["database"], "busy")
    assert {:rate_limited, nil} = x.mod.pull(busy, req, [])

    %{inst: missing} = put_in(x.inst.config["traces_table"], "nope")
    assert {:error, m} = x.mod.test(missing, [])
    assert m =~ "nope"
  end

  test "ClickHouse: 25 metric names fit a proxy's request line, and a 414 says what to do", c do
    names = for n <- 1..25, do: "http.server.request.duration.of.route.number.#{n}"

    x =
      install(c, "otel_clickhouse", data(c.now), %{
        "metric_names" => ["http_requests_total" | names]
      })

    req = %{signal: "metrics", from_ms: c.now - 40 * @min, to_ms: c.now, limit: 1000}
    assert {:ok, %{count: 80}} = x.mod.pull(x.inst, req, [])
    {_, asked} = x.f |> FakeObs.requests() |> List.last()
    assert asked |> URI.encode_query() |> byte_size() < 8000

    assert {:error, "HTTP 414" <> m} = Common.decode(%{status: 414, body: "", headers: %{}})
    assert m =~ "large_client_header_buffers"
  end

  test "Elastic: an export without a key is refused unless the server takes data without one" do
    {:ok, mod} = Kinds.fetch("elastic_apm")
    config = %{"base_url" => "https://es:9200", "export_endpoint" => "https://apm:8200"}
    inst = %{config: config, credentials: %{"username" => "u", "password" => "p"}}
    assert {:error, "api_key or secret_token is not set" <> _} = mod.encode(inst, "traces", %{})

    open = put_in(inst.config["export_anonymous"], true)
    assert {:ok, %{auth: false, headers: headers}} = mod.encode(open, "traces", %{})
    refute List.keymember?(headers, "authorization", 0)
  end

  test "Elastic: histogram and summary fields, µs documents, a key as id:key", c do
    hit = fn source -> %{"_source" => Map.put(source, "@timestamp", "2026-12-01T10:00:00.5Z")} end

    assert [%{"name" => "d_count", "value" => 3.0}, %{"name" => "d_sum", "value" => 40.0}] =
             Docs.points(hit.(%{"d" => %{"values" => [10, 15], "counts" => [1, 2]}}), ["d"])

    assert [%{"value" => 2.0, "labels" => %{"a" => "1"}}, %{"value" => 9.0}] =
             Docs.points(
               hit.(%{
                 "metrics" => %{"d" => %{"value_count" => 2, "sum" => 9}},
                 "attributes" => %{"a" => 1}
               }),
               ["d"]
             )

    assert Docs.span(hit.(%{"message" => "no ids"})) == nil
    assert Docs.log(hit.(%{"message" => "x"}))["time_ns"] == 1_796_119_200_500_000_000

    f = FakeObs.start(%{}, Base.encode64("id1:key1"), :elastic)
    on_exit(fn -> FakeObs.stop(f) end)
    {:ok, mod} = Kinds.fetch("elastic_apm")
    inst = %{config: %{"base_url" => f.url}, credentials: %{"api_key" => "id1:key1"}}
    assert :ok = mod.health(inst, [])
    assert c.now
  end

  test "SigNoz: OpenTelemetry metric names in PromQL" do
    {:ok, q} =
      Query.new("metric_range", %{
        "name" => "http.server.duration",
        "aggregation" => "avg",
        "by" => ["service.name"],
        "matchers" => [["http.route", "=", "/a"]]
      })

    assert Prometheus.promql(q, utf8: true) ==
             {:ok, ~s|avg by ("service.name") ({"http.server.duration","http.route"="/a"})|}

    assert {:error, _} = Prometheus.promql(q)
  end

  test "vendor paging: cursors, a limit, and a page halved until its reply fits" do
    items = Enum.to_list(1..10)

    fetch = fn offset, size ->
      send(self(), {:asked, size})
      if size > 3, do: throw(:never), else: page_of(items, offset, size)
    end

    assert Common.collect(100, 3, 0, fetch) == {:ok, items, false}
    assert Common.collect(5, 3, 0, fetch) == {:ok, [1, 2, 3, 4, 5], true}

    big = fn offset, size ->
      if size > 2, do: {:error, :too_large}, else: page_of(items, offset, size)
    end

    assert Common.collect(100, 8, 0, big) == {:ok, items, false}
    assert {:error, m} = Common.collect(100, 8, 0, fn _, _ -> {:error, :too_large} end)
    assert m =~ "4 MiB"
    assert Common.collect(100, 8, 0, fn _, _ -> {:rate_limited, 5} end) == {:rate_limited, 5}
  end

  defp page_of(items, offset, size) do
    page = items |> Enum.drop(offset) |> Enum.take(size)
    {:ok, page, Common.next_offset(offset, page, size)}
  end

  # --- export -------------------------------------------------------------------------------------------------------

  describe "export" do
    @t 1_793_491_200_000_000_000
    @items %{
      "traces" => [
        %{
          "trace_id" => "5b8efff798038103d269b633813fc60c",
          "span_id" => "eee19b7ec3c1b174",
          "name" => "GET /items",
          "kind" => 2,
          "status_code" => 2,
          "status_message" => "boom",
          "service" => "checkout",
          "start_ns" => @t,
          "end_ns" => @t + 250_000_000,
          "attributes" => %{"http.route" => "/items"}
        }
      ],
      "logs" => [
        %{
          "time_ns" => @t,
          "service" => "checkout",
          "severity_number" => 17,
          "severity_text" => "error",
          "body" => "payment declined",
          "attributes" => %{"order" => "o-1"}
        }
      ],
      "metrics" => [
        %{
          "name" => "checkout.orders",
          "service" => "checkout",
          "labels" => %{"region" => "eu"},
          "unit" => "1",
          "ts_ms" => div(@t, 1_000_000),
          "value" => 3.0
        }
      ]
    }

    test "the wire of every signal, with the vendor's own headers and only those" do
      expected = %{
        "openobserve" => %{"authorization" => "Basic " <> Base.encode64("ket:tok")},
        "signoz" => %{"signoz-ingestion-key" => "ingest-1"},
        "uptrace" => %{"uptrace-dsn" => "https://token-1@api.uptrace.dev?grpc=4317"},
        "hyperdx" => %{"authorization" => "ingest-1"},
        "elastic_apm" => %{"authorization" => "ApiKey " <> Base.encode64("id1:key1")}
      }

      for {kind, auth} <- expected, sig <- @all do
        f = FakeObs.start(%{}, "tok", elem(@kinds[kind], 0))
        {:ok, mod} = Kinds.fetch(kind)

        inst = %{
          id: "int_01h455vb4pex5vsknk084sn02q",
          name: kind,
          kind: kind,
          config: %{"base_url" => f.url, "export_endpoint" => f.url, "project_id" => "1"},
          credentials: Map.merge(elem(@kinds[kind], 1), secrets(kind))
        }

        assert :ok = Obs.post(mod, inst, sig, Otlp.request(sig, @items[sig]))
        [post] = FakeObs.posts(f)

        sent =
          Map.take(
            post.headers,
            ~w(authorization signoz-ingestion-key uptrace-dsn signoz-api-key)
          )

        assert sent == auth, kind

        stream = if kind == "openobserve" and sig != "metrics", do: "default"
        assert post.headers["stream-name"] == stream
        golden(kind, sig, post)

        # an install without its own endpoint says what to set
        if kind in ["signoz", "hyperdx", "elastic_apm"] do
          inst = %{inst | config: Map.delete(inst.config, "export_endpoint")}
          assert {:error, "export_endpoint is not set" <> _} = Obs.post(mod, inst, sig, %{})
        end

        FakeObs.stop(f)
      end
    end

    defp golden("elastic_apm", sig, post) do
      assert post.headers["content-type"] == "application/x-protobuf"
      hex = Base.encode16(post.body, case: :lower)
      Golden.text!("wire", "obs", "elastic_apm_#{sig}.hex", post.path <> "\n" <> hex <> "\n")
    end

    defp golden(kind, sig, post) do
      body = post.body |> Jason.decode!() |> Jason.encode!(pretty: true)
      text = Enum.join([post.path, post.headers["content-type"], body, ""], "\n")
      Golden.text!("wire", "obs", "#{kind}_#{sig}.json", text)
    end

    test "uptrace without a DSN and otel_clickhouse refuse an export" do
      {:ok, uptrace} = Kinds.fetch("uptrace")

      assert {:error, "dsn is not set" <> _} =
               uptrace.encode(%{config: %{}, credentials: %{}}, "traces", %{})

      {:ok, ch} = Kinds.fetch("otel_clickhouse")
      assert {:error, _} = ch.encode(%{config: %{}}, "traces", %{})
      # not in its matrix, so nothing is sent
      assert :ok = Obs.post(ch, %{config: %{}}, "traces", %{})
    end
  end
end
