defmodule Ket.Integrations.ObsSaasTest do
  # #399 (21 §3.3–§3.4): the #397 kind suite for the SaaS kinds datadog, newrelic, axiom, dynatrace and betterstack, and
  # what grafana_cloud (the tempo, loki and prometheus operations, tested in ObsKindsTest) and honeycomb (aggregates
  # only) do of it, against Ket.Test.FakeObs with Ket.Test.FakeObsSaas: test/2 and auth headers, live pull (cursor,
  # overlap, vendor paging, row limits, 429), backfill (Retry-After), every normalized query shape, export wires, push
  # guides. betterstack runs its SQL on the dev-deps ClickHouse. The app env and Oban are node-global: not async.
  use Ket.RepoCase, async: false

  alias Ket.{Integrations, Ops, Repo}
  alias Ket.Integrations.{Integration, Kinds, Obs}
  alias Ket.Integrations.Obs.{Axiom, Common, Datadog, Otlp, Saas}
  alias Ket.Obs.Query
  alias Ket.Test.{ConnectorsFixture, FakeObs, Golden}
  alias Ket.Test.ObsFixture.Sink

  import Ket.Test.ObsFixture

  @min 60_000
  @all ~w(traces logs metrics)
  @ch [hostname: ConnectorsFixture.pg_host(), port: 18_123, username: "ket", password: "ket"]
  # {the fake, credentials for reading, the ingest credentials}
  @kinds %{
    "datadog" => {:datadog, %{"api_key" => "tok", "application_key" => "app-tok"}, %{}},
    "newrelic" => {:newrelic, %{"user_key" => "tok"}, %{"license_key" => "ingest-1"}},
    "axiom" => {:axiom, %{"api_token" => "tok"}, %{"ingest_token" => "ingest-1"}},
    "dynatrace" =>
      {:dynatrace, %{"platform_token" => "tok", "api_token" => "classic-tok"},
       %{"ingest_token" => "dt0c01.ingest-1"}},
    "betterstack" =>
      {:betterstack, %{"username" => "ket", "password" => "tok"}, %{"source_token" => "ingest-1"}},
    "honeycomb" => {:honeycomb, %{"api_key" => "tok"}, %{"ingest_key" => "ingest-1"}},
    "grafana_cloud" => {:grafana_cloud, %{"read_token" => "tok"}, %{"write_token" => "tok"}}
  }
  # the kinds that answer everything themselves
  @full ~w(datadog newrelic axiom dynatrace betterstack)

  setup do
    c = ConnectorsFixture.tenancy()
    on_exit(ConnectorsFixture.allow_hosts())
    now = div(System.os_time(:millisecond), @min) * @min
    Map.merge(c, %{now: now, target: %{org_id: c.org, project_id: c.project, env_id: c.env}})
  end

  # --- installs -----------------------------------------------------------------------------------------------------

  defp install(c, kind, data, config \\ %{}) do
    {vendor, read, ingest} = @kinds[kind]
    f = FakeObs.start(data, "tok", vendor)
    on_exit(fn -> FakeObs.stop(f) end)

    config =
      %{"base_url" => f.url, "export_endpoint" => f.url}
      |> Map.merge(settings(kind, data, f))
      |> Map.merge(config)

    attrs = %{kind: kind, name: kind, config: config, credentials: Map.merge(read, ingest)}
    {:ok, i, _} = Integrations.create(c.target, attrs, "test")
    {:ok, inst} = Integrations.resolved(i, c.env)
    {:ok, mod} = Kinds.fetch(kind)
    %{i: i, inst: inst, mod: mod, f: f}
  end

  defp settings("datadog", _, _),
    do: %{"metric_queries" => ["avg:http_requests_total{*} by {service,code}"]}

  defp settings("newrelic", _, _), do: Map.put(names(), "account_id", "42")

  defp settings("axiom", _, _),
    do: Map.merge(names(), Map.new(@all, &{&1 <> "_dataset", &1})) |> Map.delete("metric_labels")

  defp settings("dynatrace", _, f),
    do: Map.merge(names(), %{"environment" => "abc12345", "classic_url" => f.url})

  defp settings("betterstack", data, _),
    do: %{"metric_names" => ["http_requests_total"], "source" => "t1_" <> clickhouse(data)}

  defp settings("honeycomb", _, _),
    do: %{
      "aggregates" => ["MAX(http_requests_total)", "COUNT"],
      "breakdowns" => ["service.name", "code"]
    }

  defp settings("grafana_cloud", _, _),
    do: %{"stack" => "ket", "metric_selectors" => ["http_requests_total"]}

  defp names,
    do: %{"metric_names" => ["http_requests_total"], "metric_labels" => ["service.name", "code"]}

  # a Better Stack source as a database: the recent half of the rows in logs and spans, the rest in s3
  defp clickhouse(data) do
    db = "ket_obs_" <> Base.encode16(:crypto.strong_rand_bytes(5), case: :lower)
    {:ok, ch} = Ch.start_link(@ch)
    events = "(dt DateTime64(6, 'UTC'), raw String) ENGINE = MergeTree ORDER BY dt"

    for sql <- [
          "CREATE DATABASE #{db}",
          "CREATE TABLE #{db}.logs #{events}",
          "CREATE TABLE #{db}.spans #{events}",
          "CREATE TABLE #{db}.s3 (dt DateTime64(6, 'UTC'), raw String, _row_type UInt8) ENGINE = MergeTree ORDER BY dt",
          "CREATE TABLE #{db}.metrics (dt DateTime, name LowCardinality(String), tags Map(LowCardinality(String), String), " <>
            "value_avg AggregateFunction(avg, Float64), value_min AggregateFunction(min, Float64), " <>
            "value_max AggregateFunction(max, Float64), events_count AggregateFunction(count)) " <>
            "ENGINE = MergeTree ORDER BY (name, dt)"
        ],
        do: Ch.query!(ch, sql)

    events(ch, db, "logs", 1, data[:logs] || [], & &1["time_ns"], &raw_log/2)
    events(ch, db, "spans", 3, data[:spans] || [], & &1["start_ns"], &raw_span/2)
    samples(ch, db, data[:samples] || [])
    GenServer.stop(ch)

    on_exit(fn ->
      {:ok, ch} = Ch.start_link(@ch)
      Ch.query!(ch, "DROP DATABASE IF EXISTS #{db}")
      GenServer.stop(ch)
    end)

    db
  end

  defp events(_ch, _db, _table, _type, [], _ns, _raw), do: :ok

  defp events(ch, db, table, type, items, ns, raw) do
    values = fn items, extra ->
      Enum.map_join(items, ", ", fn {item, i} ->
        json = item |> raw.(i) |> Jason.encode!() |> Common.sql_string(:backslash)
        "(fromUnixTimestamp64Nano(toInt64(#{ns.(item)})), #{json}#{extra})"
      end)
    end

    {old, new} = items |> Enum.with_index() |> Enum.split_with(fn {_, i} -> rem(i, 2) == 1 end)
    Ch.query!(ch, "INSERT INTO #{db}.#{table} VALUES " <> values.(new, ""))
    if old != [], do: Ch.query!(ch, "INSERT INTO #{db}.s3 VALUES " <> values.(old, ", #{type}"))
  end

  defp samples(_ch, _db, []), do: :ok

  defp samples(ch, db, samples) do
    rows =
      Enum.map_join(samples, ", ", fn s ->
        "(#{div(s["ts_ms"], 1000)}, '#{s["labels"]["code"]}', #{s["value"]})"
      end)

    Ch.query!(ch, """
    INSERT INTO #{db}.metrics SELECT toDateTime(t), 'http_requests_total', map('service.name', 'api', 'code', code),
      avgState(v), minState(v), maxState(v), countState()
    FROM values('t UInt32, code String, v Float64', #{rows}) GROUP BY t, code
    """)
  end

  defp raw_span(s, _i) do
    %{
      "span" => %{
        "trace_id" => s["trace_id"],
        "span_id" => s["span_id"],
        "parent_span_id" => s["parent_span_id"],
        "name" => s["name"],
        "kind" => "server",
        "root" => s["parent_span_id"] == nil,
        "start_time_unix_nano" => s["start_ns"],
        "end_time_unix_nano" => s["end_ns"],
        "status" => %{
          "code" => Enum.at(~w(unset ok error), s["status_code"]),
          "message" => s["status_message"]
        },
        "attributes" => s["attributes"],
        "events" => [
          %{
            "name" => "retry",
            "time_unix_nano" => s["start_ns"],
            "attributes" => %{"attempt" => 2}
          }
        ]
      },
      "resource" => %{"attributes" => Map.put(s["resource"], "service.name", s["service"])}
    }
  end

  # one half as an OpenTelemetry log, one as a structured one
  defp raw_log(l, i) when rem(i, 3) == 0 do
    %{
      "body" => l["body"],
      "severity_text" => l["severity_text"],
      "severity_number" => l["severity_number"],
      "trace_id" => l["trace_id"],
      "attributes" => l["attributes"],
      "resource" => %{"attributes" => %{"service.name" => l["service"]}}
    }
  end

  defp raw_log(l, _i),
    do: %{
      "message" => l["body"],
      "level" => l["severity_text"],
      "span" => %{"trace_id" => l["trace_id"]},
      "service" => l["service"],
      "http.route" => "/items"
    }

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

  defp ask(x, shape, params) do
    {:ok, q} = Query.new(shape, params)
    x.mod.query(x.inst, q, [])
  end

  # --- every kind ---------------------------------------------------------------------------------------------------

  test "each kind is in the catalog with its matrix" do
    catalog = Map.new(Integrations.kinds(), &{&1.kind, &1})

    for {kind, _} <- @kinds do
      k = catalog[kind]
      read = if kind == "honeycomb", do: ["metrics"], else: @all
      for cap <- ~w(push export), do: assert(k.matrix[cap]["signals"] == @all, kind)
      for cap <- ~w(pull federated backfill), do: assert(k.matrix[cap]["signals"] == read, kind)

      assert ~w(otel_pull otel_backfill otel_federated telemetry_sink) -- k.capabilities == [],
             kind

      assert k.syncs and k.queries

      for {key, prop} <- k.config_schema["properties"],
          do: assert(is_binary(prop["title"]), "#{kind} #{key}")
    end

    # what the vendors do not document stays marked, with the reason
    noted = for {kind, _} <- @kinds, catalog[kind].matrix["verify"] != [], do: kind
    assert noted == ["axiom", "betterstack", "dynatrace"]
    assert catalog["newrelic"].matrix["pull"]["limits"]["page_size"] == 5000
    assert catalog["honeycomb"].matrix["backfill"]["limits"]["retention_days"] == 7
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

      # an install that only sends data says what reading needs
      assert {:error, msg} = x.mod.health(%{x.inst | credentials: %{}}, []), kind
      assert msg =~ "is not set" or msg =~ "reads need", kind

      # a busy vendor is reachable
      FakeObs.rate_limit(x.f, 2)
      assert {:ok, _} = x.mod.test(x.inst, []), kind
      assert :ok = x.mod.health(x.inst, []), kind
    end
  end

  test "a 429 stops a pull without moving the cursor", c do
    for {kind, _} <- @kinds do
      x = install(c, kind, data(c.now))

      for sig <- Obs.signals(x.mod, "pull") do
        FakeObs.rate_limit(x.f, 1)
        assert {:ok, %{"rate_limited" => true}, cursor} = sync(only(x, sig), %{}, c.now)
        assert cursor["pull"][sig] == %{}, "#{kind} #{sig}"
        assert pages() == []
      end
    end
  end

  test "a rate limit or a query of another kind answers with what to do", c do
    for {kind, _} <- @kinds do
      x = install(c, kind, data(c.now))
      FakeObs.rate_limit(x.f, 1)
      assert {:error, "rate limited (HTTP 429)" <> _} = ask(x, "metric_range", %{"name" => "a.b"})
      assert {:error, m} = x.mod.query(x.inst, %{"op" => "query"}, [])
      assert m =~ "normalized queries", kind
    end
  end

  test "the push guide renders with placeholders, with an install and without one", c do
    for {kind, _} <- @kinds do
      x = install(c, kind, %{})

      for input <- [%{integration: kind}, %{kind: kind}] do
        assert {:ok, g} = Ops.run("obs.push_guide", c.admin, Map.put(input, :env_id, c.env))
        assert g.kind == kind and g.signals == @all
        assert g.collector =~ g.vendor_exporter <> ":" and g.collector =~ "otlphttp/ket:"
        assert g.alloy =~ ~s( "vendor" {) and g.alloy =~ ".vendor.input"
        assert g.notes != []

        for secret <- Map.values(x.inst.credentials), byte_size(secret) > 3 do
          refute g.collector =~ secret
          refute g.alloy =~ secret
        end
      end
    end
  end

  # --- the suite of the kinds with every signal ---------------------------------------------------------------------

  for kind <- @full do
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
      end

      test "normalizes spans, log records and points", c do
        x = install(c, @kind, data(c.now))
        req = &%{signal: &1, from_ms: c.now - 40 * @min, to_ms: c.now, limit: 1000}

        assert {:ok, %{full: false, count: 8, request: spans}} =
                 x.mod.pull(x.inst, req.("traces"), [])

        spans = Map.new(Otlp.spans(spans), &{&1["span_id"], &1})
        failed = spans[hex(8, 16)]
        start = (c.now - 30_000 - 30 * @min) * 1_000_000

        assert %{
                 "name" => "GET /items",
                 "kind" => 2,
                 "status_code" => 2,
                 "status_message" => "boom",
                 "service" => "web",
                 "parent_span_id" => nil
               } = failed

        # New Relic keeps milliseconds
        assert failed["start_ns"] == start + if(@kind == "newrelic", do: 0, else: 123_000)
        assert failed["trace_id"] == hex(4, 32)
        assert failed["end_ns"] - failed["start_ns"] == 2_000_000_000
        assert failed["attributes"]["http.route"] == "/items"
        assert failed["resource"]["deployment.environment"] == "prod"
        assert [%{"name" => "retry", "attributes" => %{"attempt" => 2}}] = failed["events"]

        assert %{"parent_span_id" => parent, "service" => "api", "status_code" => 0} =
                 spans[hex(9, 16)]

        assert parent == hex(8, 16)
        # an id of either width
        assert spans[hex(6, 16)]["trace_id"] == hex(3, 32)

        assert {:ok, %{count: 4, request: logs}} = x.mod.pull(x.inst, req.("logs"), [])
        logs = Otlp.logs(logs)
        [log] = Enum.filter(logs, &(&1["severity_number"] == 17))
        assert log["body"] == "served items 4" and log["service"] == "web"
        assert String.downcase(log["severity_text"]) == "error"
        assert log["time_ns"] == (c.now - 15_000 - 30 * @min) * 1_000_000
        assert Enum.map(logs, & &1["trace_id"]) |> Enum.sort() == Enum.map(1..4, &hex(&1, 32))
        assert Enum.all?(logs, &(&1["attributes"] == %{"http.route" => "/items"}))

        # steps are read once they are a minute old, so the window is moved back by two minutes
        assert {:ok, %{count: 80, request: points, newest_ms: newest}} =
                 x.mod.pull(x.inst, req.("metrics"), [])

        assert newest == c.now - @min
        points = Otlp.points(points)

        assert Enum.all?(
                 points,
                 &(&1["name"] == "http_requests_total" and &1["service"] == "api")
               )

        assert points |> Enum.map(& &1["labels"]["code"]) |> Enum.uniq() |> Enum.sort() == [
                 "200",
                 "500"
               ]

        assert points |> Enum.map(& &1["ts_ms"]) |> Enum.max() == c.now - 3 * @min
        assert Enum.any?(points, &(&1["ts_ms"] == c.now - 10 * @min and &1["value"] == 1700.0))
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

          assert {:ok, %{count: 1500, full: true}} =
                   x.mod.pull(x.inst, %{req | limit: 1500}, []),
                 sig

          for filter <- [%{"services" => ["web"]}, %{"exclude_services" => ["bulk"]}] do
            inst = %{x.inst | config: Map.merge(x.inst.config, filter)}
            assert {:ok, %{count: 0, full: false}} = x.mod.pull(inst, req, []), sig
          end
        end
      end

      test "a backfill waits Retry-After and reads the whole range", c do
        x = install(c, @kind, data(c.now), %{"page_size" => 100})
        range = &%{"from" => Common.iso(c.now - 180 * @min), "to" => Common.iso(&1)}

        for {sig, id, to, n} <- [
              {"traces", "span_id", c.now + 1000, 24},
              {"logs", "body", c.now + 1000, 12},
              {"metrics", nil, c.now - 10 * @min, 340}
            ] do
          FakeObs.rate_limit(x.f, 2, 2)
          params = Map.put(range.(to), "signals", [sig])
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
        window = %{"from_ms" => c.now - 120 * @min, "to_ms" => c.now}

        for t <- [3, 4] do
          assert {:ok, %{"spans" => spans}} = ask(x, "trace_get", %{"trace_id" => hex(t, 32)})

          assert spans |> Enum.map(& &1["span_id"]) |> Enum.sort() == [
                   hex(t * 2, 16),
                   hex(t * 2 + 1, 16)
                 ]
        end

        assert {:error, "trace not found"} = ask(x, "trace_get", %{"trace_id" => hex(99, 32)})

        search = &ask(x, "trace_search", Map.merge(window, &1))
        assert {:ok, %{"traces" => traces}} = search.(%{"service" => "web"})
        assert length(traces) == 12
        assert traces == Enum.sort_by(traces, & &1["start_ms"], :desc)
        assert {:ok, %{"traces" => [_, _]}} = search.(%{"service" => "web", "limit" => 2})

        for q <- [%{"status" => "error"}, %{"min_duration_ms" => 1000}] do
          assert {:ok, %{"traces" => [t], "partial" => false}} = search.(q)
          assert t["trace_id"] == hex(4, 32) and t["error_count"] == 1 and t["span_count"] == 2
          assert t["root_name"] == "GET /items" and t["duration_ms"] == 2000.0
        end

        assert {:ok, %{"traces" => [_ | _]}} = search.(%{"status" => "unset"})
        route = &search.(%{"attributes" => %{"http.route" => &1}})
        assert {:ok, %{"traces" => [_ | _]}} = route.("/items")
        assert {:ok, %{"traces" => []}} = route.("/other")
        assert {:ok, %{"traces" => []}} = search.(%{"attributes" => %{"no.such" => "x"}})
        assert {:ok, %{"traces" => [_ | _]}} = search.(%{"span_name" => "SELECT items"})
        # values are quoted, not pasted
        assert {:ok, %{"traces" => []}} = search.(%{"service" => ~S(web' OR '1'='1)})
        assert {:ok, %{"traces" => []}} = search.(%{"service" => ~S(web" OR service:"api)})
        assert {:ok, %{"traces" => []}} = search.(%{"span_name" => ~S(a\' OR 1=1 --)})
      end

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

          assert {:ok, %{"traces" => ts, "partial" => partial}} =
                   ask(x, "trace_search", Map.merge(window, q))

          {Enum.map(ts, & &1["trace_id"]), partial}
        end

        [chain_id, a, b] = Enum.map([900, 901, 902], &hex(&1, 32))

        # everything was read: exact
        {ids, false} = search.(chain ++ long ++ short, %{"min_duration_ms" => 1000})
        assert Enum.sort(ids) == [chain_id, a, b]

        # the newest 40 spans are all short: the longest ones lead on, and the answer says it may miss some
        for {q, want} <- [
              {%{"order" => "slowest"}, [a, chain_id]},
              {%{"min_duration_ms" => 1000}, [b, a]}
            ] do
          assert {^want, true} = search.(chain ++ long ++ short, Map.put(q, "limit", 2))
        end
      end

      test "answers log_search", c do
        x = install(c, @kind, data(c.now))
        window = %{"from_ms" => c.now - 180 * @min, "to_ms" => c.now}

        search = fn q ->
          assert {:ok, %{"logs" => logs, "partial" => false}} =
                   ask(x, "log_search", Map.merge(window, q))

          Enum.map(logs, & &1["body"])
        end

        assert [newest | _] = all = search.(%{})
        assert length(all) == 12 and newest == "served items 1"
        assert search.(%{"direction" => "forward"}) == Enum.reverse(all)
        assert search.(%{"contains" => "items 4", "min_severity" => 17}) == ["served items 4"]
        assert search.(%{"max_severity" => 9, "services" => ["web"]}) == all -- ["served items 4"]
        assert search.(%{"regex" => "items 1[12]$"}) == ["served items 11", "served items 12"]
        assert search.(%{"regex" => "it's \\d+"}) == [~S(it's 100% \ done)]
        assert search.(%{"trace_id" => hex(3, 32)}) == ["served items 3"]
        assert search.(%{"attributes" => %{"http.route" => "/items"}}) == all
        assert search.(%{"attributes" => %{"http.route" => "/x"}}) == []
        assert search.(%{"contains" => ~S(it's 100% \ done)}) == [~S(it's 100% \ done)]
      end

      test "answers metric_range and labels", c do
        x = install(c, @kind, data(c.now))
        window = %{"from_ms" => c.now - 10 * @min, "to_ms" => c.now}
        range = Map.merge(window, %{"name" => "http_requests_total", "step_s" => 60})

        assert {:ok, %{"series" => series}} =
                 ask(
                   x,
                   "metric_range",
                   Map.merge(range, %{"aggregation" => "sum", "by" => ["code"]})
                 )

        assert series |> Enum.map(& &1["labels"]) |> Enum.sort() == [
                 %{"code" => "200"},
                 %{"code" => "500"}
               ]

        ok = Enum.find(series, &(&1["labels"]["code"] == "200"))
        assert length(ok["points"]) == 10
        assert hd(ok["points"]) == [c.now - 10 * @min, 1700.0]

        assert {:ok, %{"series" => [%{"labels" => labels, "points" => [[_, v] | _]}]}} =
                 ask(x, "metric_range", Map.put(range, "aggregation", "max"))

        assert labels == %{} and v == 1700.0

        for {op, v, want} <- [{"!=", "200", 170.0}, {"=", "200", 1700.0}] do
          q = Map.merge(range, %{"aggregation" => "min", "matchers" => [["code", op, v]]})

          assert {:ok, %{"series" => [%{"points" => [[_, ^want] | _]}]}} =
                   ask(x, "metric_range", q)
        end

        assert {:ok, %{"series" => [_ | _]}} = ask(x, "metric_range", range)

        regex = ask(x, "metric_range", Map.put(range, "matchers", [["code", "=~", "2.."]]))

        if @kind in ["datadog", "dynatrace"],
          do: assert({:error, "D" <> _} = regex),
          else: assert({:ok, %{"series" => [%{"points" => [[_, 1700.0] | _]}]}} = regex)

        values = fn sig, name ->
          assert {:ok, %{"values" => values}} =
                   ask(x, "labels", Map.merge(window, %{"signal" => sig, "name" => name}))

          values
        end

        assert "http_requests_total" in values.("metrics", "__name__")
        assert Enum.sort(values.("metrics", "code")) == ["200", "500"]
        for sig <- ["traces", "logs"], do: assert("web" in values.(sig, "service.name"), sig)

        for sig <- @all do
          assert {:ok, %{"names" => [_ | _]}} = ask(x, "labels", Map.put(window, "signal", sig)),
                 sig
        end
      end
    end
  end

  # --- answers that are not whole -----------------------------------------------------------------------------------

  test "a window the vendor does not finish is read in smaller ones", c do
    for {kind, sigs} <- [
          {"datadog", ~w(traces logs)},
          {"axiom", ~w(traces logs)},
          {"dynatrace", @all}
        ],
        sig <- sigs do
      x = install(c, kind, data(c.now), %{"timeout_s" => 60})
      x.i |> Ecto.Changeset.change(name: "old-#{x.i.id}") |> Repo.update!()
      FakeObs.cut(x.f, 20 * @min)
      to = if sig == "metrics", do: c.now - 10 * @min, else: c.now + 1000

      params = %{
        "from" => Common.iso(c.now - 180 * @min),
        "to" => Common.iso(to),
        "signals" => [sig]
      }

      assert {:ok, _, cursor} = sync(x, %{kind: :backfill, params: params}, c.now), kind
      assert cursor["backfill"]["done"]
      items = Enum.flat_map(pages(), &elem(&1, 2))
      key = &(&1["span_id"] || &1["body"] || {&1["ts_ms"], &1["labels"]})
      want = %{"traces" => 24, "logs" => 12, "metrics" => 340}[sig]
      assert items |> Enum.uniq_by(key) |> length() == want, "#{kind} #{sig}"

      # a pull halves its window too, and says what to change when nothing is small enough
      FakeObs.cut(x.f, 2 * @min)
      assert {:ok, st, _} = sync(only(x, sig), %{}, c.now), kind
      assert st["pages"] > 1 and st["read"] > 0, "#{kind} #{sig}"
      pages()
      FakeObs.cut(x.f, 0)
      assert {:error, m} = sync(only(x, sig), %{}, c.now)

      assert m =~ "only part of the" and
               m =~ if(kind == "dynatrace", do: "scan_limit_gb", else: "exclude_services")

      assert pages() == []
    end
  end

  test "a live answer the vendor did not finish is partial", c do
    window = %{"from_ms" => c.now - 180 * @min, "to_ms" => c.now}

    for kind <- ~w(datadog axiom dynatrace) do
      x = install(c, kind, data(c.now))
      x.i |> Ecto.Changeset.change(name: "old-#{x.i.id}") |> Repo.update!()
      assert {:ok, %{"partial" => false}} = ask(x, "log_search", window)
      FakeObs.cut(x.f, 0)

      # also when there are enough rows: they need not be the newest
      assert {:ok, %{"logs" => [_], "partial" => true}} =
               ask(x, "log_search", Map.put(window, "limit", 1)),
             kind

      assert {:ok, %{"traces" => [_ | _], "partial" => true}} = ask(x, "trace_search", window),
             kind

      assert {:ok, %{"spans" => [_], "partial" => true}} =
               ask(x, "trace_get", %{"trace_id" => hex(4, 32)}),
             kind

      # "not found" would be a guess
      assert {:error, m} = ask(x, "trace_get", %{"trace_id" => hex(99, 32)})
      assert m =~ "only part of the", kind
    end

    x = install(c, "dynatrace", data(c.now))
    FakeObs.cut(x.f, 0)

    assert {:ok, %{"series" => [_ | _], "partial" => true}} =
             ask(x, "metric_range", Map.put(window, "name", "http_requests_total"))
  end

  test "a metric with more series than one query returns counts as truncated", c do
    samples =
      for n <- 1..1000,
          do: %{
            "name" => "http_requests_total",
            "labels" => %{"job" => "api", "code" => "c#{n}"},
            "ts_ms" => c.now - 4 * @min,
            "value" => n
          }

    for kind <- ~w(dynatrace honeycomb), {n, want} <- [{1000, 1}, {999, 0}] do
      x = install(c, kind, %{samples: Enum.take(samples, n)})
      x.i |> Ecto.Changeset.change(name: "old-#{x.i.id}") |> Repo.update!()
      assert {:ok, %{"truncated" => ^want}, _} = sync(only(x, "metrics"), %{}, c.now), kind
      pages()
    end
  end

  test "New Relic: span events are those of the page's traces, however busy the account is", c do
    at = c.now - 2 * @min
    long = span(1, 1, nil, "web", "job", at, {0, 60_000})
    late = span(2, 2, nil, "web", "late", at + 55_000, {0, 1})

    noise =
      for n <- 1..10_500, do: span(100 + n, 100 + n, nil, "noise", "tick", at + n, {0, 1})

    x = install(c, "newrelic", %{spans: [long, late | noise]}, %{"services" => ["web"]})
    req = %{signal: "traces", from_ms: at, to_ms: c.now, limit: 5000}
    assert {:ok, %{count: 2, full: false, request: request}} = x.mod.pull(x.inst, req, [])
    for s <- Otlp.spans(request), do: assert([%{"name" => "retry"}] = s["events"], s["name"])
  end

  # --- one kind's own behaviour -------------------------------------------------------------------------------------

  test "Datadog: cursor paging, the site's hosts, and a query of unquotable names", c do
    at = c.now - 5 * @min
    x = install(c, "datadog", bulk(at))
    req = %{signal: "traces", from_ms: at, to_ms: at + @min, limit: 6000}
    assert {:ok, %{count: 2500}} = x.mod.pull(x.inst, req, [])

    pages =
      for {"/api/v2/spans/events/search", asked} <- FakeObs.requests(x.f),
          do: asked["data"]["attributes"]["page"]

    assert [%{"limit" => 1000} = first, %{"cursor" => a}, %{"cursor" => b}] = pages
    refute Map.has_key?(first, "cursor")
    assert a != b

    inst = %{config: %{"site" => "us5.datadoghq.com"}, credentials: %{"api_key" => "k"}}

    for {sig, url} <- [
          {"traces", "https://otlp.us5.datadoghq.com/v1/traces"},
          {"logs", "https://http-intake.logs.us5.datadoghq.com/api/v2/logs"},
          {"metrics", "https://api.us5.datadoghq.com/api/v2/series"}
        ] do
      assert {:ok, %{url: ^url, auth: false}} =
               Datadog.encode(inst, sig, Otlp.request(sig, export_items(sig)))
    end

    range = &elem(Query.new("metric_range", Map.put(&1, "name", "a.b")), 1)

    assert Datadog.metric_query(
             range.(%{
               "by" => ["service.name", "host"],
               "matchers" => [["env", "=", "prod"], ["host", "!=", "a-1"]]
             })
           ) == {:ok, "avg:a.b{env:prod,!host:a-1} by {service,host}"}

    assert {:error, m} = Datadog.metric_query(range.(%{"matchers" => [["env", "=", "a} by {b"]]}))
    assert m =~ "tag value"
  end

  @tag timeout: 180_000
  test "New Relic: a window over the 5,000 row limit is halved until it fits", c do
    at = c.now - 2 * @min
    spans = for n <- 1..6000, do: span(n, n, nil, "web", "tick", at + 10 * div(n, 2), {0, 1})
    x = install(c, "newrelic", %{spans: spans, logs: [], samples: []})
    assert {:ok, st, _} = sync(only(x, "traces"), %{}, c.now)
    pages = pages()
    assert length(pages) > 1 and st["truncated"] == 0
    ids = for {_, _, items} <- pages, i <- items, do: i["span_id"]
    assert length(ids) == 6000 and length(Enum.uniq(ids)) == 6000

    # NRQL's errors come with a 200
    long = Map.merge(%{"from_ms" => c.now - 400 * @min, "to_ms" => c.now}, %{"name" => "x"})
    assert {:ok, %{"series" => []}} = ask(x, "metric_range", long)
    assert {:error, "account_id is not set" <> _} = x.mod.test(drop(x.inst, "account_id"), [])
  end

  defp set(inst, key, value), do: put_in(inst.config[key], value)
  defp drop(inst, key), do: %{inst | config: Map.delete(inst.config, key)}

  test "Honeycomb: aggregates are created, run and polled, and become points", c do
    x = install(c, "honeycomb", data(c.now))
    assert {:ok, _, cursor} = sync(x, %{}, c.now)
    assert %{"to" => to, "newest" => newest} = cursor["pull"]["metrics"]
    assert to == c.now and newest == c.now - @min
    [{"metrics", _, points}] = pages()

    asked = for {"/1/" <> path, _} <- FakeObs.requests(x.f), do: path |> String.split("/") |> hd()
    assert asked == ["queries", "query_results", "query_results", "query_results"]

    # three settled steps of two series, and of the spans' COUNT
    max = Enum.filter(points, &(&1["name"] == "MAX(http_requests_total)"))
    assert length(max) == 6
    assert Enum.all?(max, &(&1["service"] == "api"))
    assert Enum.any?(max, &(&1["labels"]["code"] == "200" and &1["value"] == 1770.0))
    assert Enum.any?(points, &(&1["name"] == "COUNT"))

    window = %{"from_ms" => c.now - 10 * @min, "to_ms" => c.now, "step_s" => 60}
    range = &ask(x, "metric_range", Map.merge(window, &1))

    assert {:ok,
            %{"series" => [%{"labels" => %{"code" => "500"}, "points" => [[at, 170.0] | _]}]}} =
             range.(%{
               "name" => "http_requests_total",
               "aggregation" => "max",
               "by" => ["code"],
               "matchers" => [["code", "!=", "200"], ["service.name", "=", "api"]]
             })

    assert at == c.now - 10 * @min
    assert {:ok, %{"series" => [_ | _]}} = range.(%{"name" => "P95(duration_ms)"})

    assert {:ok, %{"series" => [%{"points" => [[_, 2.0] | _]}]}} =
             range.(%{"name" => "http_requests_total", "aggregation" => "count"})

    assert {:error, m} = range.(%{"name" => "x", "matchers" => [["code", "=~", "2.."]]})
    assert m =~ "no regular expressions"

    labels = &ask(x, "labels", Map.merge(window, Map.put(&1, "signal", "metrics")))
    assert {:ok, %{"names" => ["__name__", "service.name" | _]}} = labels.(%{})
    assert {:ok, %{"values" => names}} = labels.(%{"name" => "__name__"})
    assert "http_requests_total" in names and "COUNT" in names
    assert {:ok, %{"values" => ["200", "500"]}} = labels.(%{"name" => "code"})

    assert {:error, m} = ask(x, "trace_get", %{"trace_id" => hex(4, 32)})
    assert m =~ "aggregates only"

    # a backfill of what Honeycomb still answers
    params = %{
      "from" => Common.iso(c.now - 60 * @min),
      "to" => Common.iso(c.now - 10 * @min)
    }

    assert {:ok, _, %{"backfill" => %{"done" => true}}} =
             sync(x, %{kind: :backfill, params: params}, c.now)

    max = for {_, _, items} <- pages(), %{"name" => "MAX" <> _} = p <- items, do: p
    assert length(max) == 100

    bad = set(x.inst, "aggregates", ["p95 duration"])
    req = %{signal: "metrics", from_ms: c.now - @min, to_ms: c.now, limit: 10}
    assert {:error, m} = x.mod.pull(bad, req, [])
    assert m =~ "not a Honeycomb calculation"

    slow = set(x.inst, "timeout_s", 1)
    assert {:error, m} = Saas.poll(slow, fn -> :pending end)
    assert m =~ "timeout_s"
  end

  test "Grafana Cloud: one lookup of the stack, then its Tempo, Loki and Mimir", c do
    x = install(c, "grafana_cloud", data(c.now))
    assert {:ok, %{"cluster" => "prod-eu-west-2", "without" => []}} = x.mod.test(x.inst, [])
    assert {:ok, _, cursor} = sync(x, %{}, c.now)
    assert cursor["pull"] |> Map.keys() |> Enum.sort() == Enum.sort(@all)
    pages = pages()
    for sig <- @all, do: assert({^sig, _, [_ | _]} = List.keyfind(pages, sig, 0), sig)

    paths = for {path, _} <- FakeObs.requests(x.f), do: path
    # the one of test/2 and the one of the pull
    assert Enum.count(paths, &(&1 == "/instances/ket")) == 2
    assert "/tempo/api/search" in paths and "/loki/api/v1/query_range" in paths
    assert "/api/prom/api/v1/query_range" in paths

    window = %{"from_ms" => c.now - 120 * @min, "to_ms" => c.now}
    assert {:ok, %{"spans" => [_, _]}} = ask(x, "trace_get", %{"trace_id" => hex(4, 32)})
    assert {:ok, %{"traces" => [_ | _]}} = ask(x, "trace_search", window)
    assert {:ok, %{"logs" => [_ | _]}} = ask(x, "log_search", window)

    assert {:ok, %{"series" => [_, _]}} =
             ask(x, "metric_range", Map.put(window, "name", "http_requests_total"))

    for sig <- @all,
        do: assert({:ok, %{"names" => _}} = ask(x, "labels", Map.put(window, "signal", sig)))

    params = %{"from" => Common.iso(c.now - 60 * @min), "to" => Common.iso(c.now)}

    assert {:ok, %{"read" => n}, %{"backfill" => %{"done" => true}}} =
             sync(x, %{kind: :backfill, params: params}, c.now)

    assert n > 0

    # no such stack
    other = set(x.inst, "stack", "other")
    assert {:error, "Grafana Cloud has no stack other" <> _} = x.mod.test(other, [])
  end

  test "Dynatrace: the classic Metrics API, a trace id is no text, and a failed query", c do
    x = install(c, "dynatrace", data(c.now), %{"metrics_api" => "classic"})

    x =
      put_in(x.inst.config["metric_names"], [
        ~s[http_requests_total:splitBy("service.name","code"):avg]
      ])

    req = %{signal: "metrics", from_ms: c.now - 40 * @min, to_ms: c.now, limit: 1000}
    assert {:ok, %{count: 80, request: points}} = x.mod.pull(x.inst, req, [])

    assert Enum.any?(
             Otlp.points(points),
             &(&1["name"] == "http_requests_total" and &1["ts_ms"] == c.now - 10 * @min and
                 &1["value"] == 1700.0)
           )

    range = %{
      "from_ms" => c.now - 10 * @min,
      "to_ms" => c.now,
      "name" => "http_requests_total",
      "by" => ["code"],
      "matchers" => [["code", "=", "500"]]
    }

    assert {:ok, %{"series" => [%{"labels" => %{"code" => "500"}, "points" => [[_, 170.0] | _]}]}} =
             ask(x, "metric_range", range)

    assert {:error, m} = ask(x, "metric_range", Map.put(range, "step_s", 30))
    assert m =~ "whole minutes"
    assert {:error, _} = ask(x, "metric_range", Map.put(range, "name", "a:filter(b)"))
    assert {:error, "environment is not set" <> _} = x.mod.test(drop(x.inst, "environment"), [])
  end

  test "Better Stack: a busy server and a missing source", c do
    x = install(c, "betterstack", %{})
    req = %{signal: "logs", from_ms: c.now - @min, to_ms: c.now, limit: 10}
    busy = set(x.inst, "source", "t1_busy")
    assert {:rate_limited, nil} = x.mod.pull(busy, req, [])
    missing = set(x.inst, "source", "t1_nope")
    assert {:error, "check the source setting" <> _} = x.mod.pull(missing, req, [])
    assert {:error, "source is not set" <> _} = x.mod.pull(drop(x.inst, "source"), req, [])
  end

  test "Axiom: a dataset that is not named, and every form of a timespan", c do
    x = install(c, "axiom", %{})
    req = %{signal: "logs", from_ms: c.now - @min, to_ms: c.now, limit: 10}

    assert {:error, "logs_dataset is not set" <> _} =
             x.mod.pull(drop(x.inst, "logs_dataset"), req, [])

    assert Enum.map(
             [1500, "1.5ms", "1m2.5s", "00:01:02.5000000", "1.00:00:00", nil],
             &Axiom.duration_ns/1
           ) ==
             [1500, 1_500_000, 62_500_000_000, 62_500_000_000, 86_400_000_000_000, 0]
  end

  # --- buckets and paging -------------------------------------------------------------------------------------------

  test "pulls of any interval read each settled step once" do
    inst = %{config: %{"step_s" => 45, "settle_s" => 30}}
    t = 1_796_119_200_000

    read =
      for i <- 0..19,
          {a, b, step} <-
            List.wrap(
              Saas.buckets(inst, :pull, %{from_ms: t + i * 20_000, to_ms: t + (i + 1) * 20_000})
            ),
          at <- a..(b - 1)//step,
          do: at

    assert read == Enum.uniq(read) and read != []
    assert read |> Enum.chunk_every(2, 1, :discard) |> Enum.all?(fn [a, b] -> b - a == 45_000 end)
    # not before a step has ended and settled
    assert List.last(read) + 75_000 <= t + 400_000
    assert Saas.buckets(inst, :backfill, %{from_ms: t, to_ms: t + 90_000}, t) == nil
  end

  test "time paging: rows of one time, and more of them than the vendor returns" do
    rows = for {t, n} <- [{1, 2}, {2, 5}, {3, 1}], i <- 1..n, do: {t, i}

    read = fn {from, to}, n ->
      send(self(), {:asked, n})
      {:ok, rows |> Enum.filter(fn {t, _} -> t >= from and t < to end) |> Enum.take(n)}
    end

    time = &elem(&1, 0)
    assert Common.collect_by_time(100, 3, {1, 9}, :asc, time, read) == {:ok, rows, false}

    assert Common.collect_by_time(4, 3, {1, 9}, :asc, time, read) ==
             {:ok, Enum.take(rows, 4), true}

    # a vendor limit of 4: the last row of time 2 is given up, and never more than 4 asked for
    flush = fn flush ->
      receive do
        {:asked, _} -> flush.(flush)
      after
        0 -> :ok
      end
    end

    flush.(flush)
    assert {:ok, got, false} = Common.collect_by_time(100, 3, {1, 9}, :asc, time, read, 4)
    assert rows -- got == [{2, 5}] and got -- rows == []
    refute_received {:asked, 5}
  end

  # --- export -------------------------------------------------------------------------------------------------------

  describe "export" do
    test "the wire of every signal, with the vendor's ingest headers and no read secret" do
      expected = %{
        "datadog" => [{"dd-api-key", "key-1"}],
        "newrelic" => [{"api-key", "ingest-1"}],
        "axiom" => [{"authorization", "Bearer ingest-1"}],
        "dynatrace" => [{"authorization", "Api-Token dt0c01.ingest-1"}],
        "betterstack" => [{"authorization", "Bearer ingest-1"}],
        "honeycomb" => [{"x-honeycomb-team", "ingest-1"}],
        "grafana_cloud" => [{"authorization", "Basic " <> Base.encode64("999:tok")}]
      }

      for {kind, headers} <- expected, sig <- @all do
        {vendor, read, ingest} = @kinds[kind]
        f = FakeObs.start(%{}, "tok", vendor)
        {:ok, mod} = Kinds.fetch(kind)
        read = Map.new(read, fn {k, _} -> {k, "read-secret"} end)
        ingest = if kind == "datadog", do: %{"api_key" => "key-1"}, else: ingest

        inst = %{
          id: "int_01h455vb4pex5vsknk084sn02q",
          name: kind,
          kind: kind,
          config:
            Map.merge(%{"base_url" => f.url, "export_endpoint" => f.url}, export_settings(kind)),
          credentials: Map.merge(read, ingest)
        }

        req = Otlp.request(sig, export_items(sig))
        assert :ok = Obs.post(mod, inst, sig, req), kind
        [post] = FakeObs.posts(f)
        for {k, v} <- headers, do: assert(post.headers[k] == v, kind)
        refute post.headers |> Map.values() |> Enum.any?(&(&1 =~ "read-secret")), kind
        refute post.headers["dd-application-key"]
        wire(kind, sig, post, req)

        # without its key an export says which one and where it is
        none = %{inst | credentials: %{}}
        assert {:error, m} = Obs.post(mod, none, sig, req)
        assert m =~ "is not set: ", kind
        FakeObs.stop(f)
      end
    end

    defp export_settings("grafana_cloud"), do: %{"stack" => "ket"}
    defp export_settings("dynatrace"), do: %{"environment" => "abc12345"}
    defp export_settings("axiom"), do: Map.new(@all, &{&1 <> "_dataset", "ds-" <> &1})
    defp export_settings(_), do: %{}

    # Datadog's own formats are goldens; the others take OTLP, whose encodings have goldens already
    defp wire("datadog", sig, post, _req) do
      assert post.headers["content-type"] == "application/json"
      assert post.headers["compute_stats"] == if(sig == "traces", do: "true")
      body = post.body |> Jason.decode!() |> Jason.encode!(pretty: true)
      Golden.text!("wire", "obs", "datadog_#{sig}.json", post.path <> "\n" <> body <> "\n")
    end

    defp wire("honeycomb", sig, post, req) do
      assert post.path == "/v1/" <> sig and Jason.decode!(post.body) == req
      assert post.headers["x-honeycomb-dataset"] == if(sig == "metrics", do: "ket-metrics")
    end

    defp wire(kind, sig, post, req) do
      assert post.path == "/v1/" <> sig
      assert post.headers["content-type"] == "application/x-protobuf"
      assert post.body == IO.iodata_to_binary(Kinds.Otlp.protobuf(sig, req))

      if kind == "axiom" do
        header = if sig == "metrics", do: "x-axiom-metrics-dataset", else: "x-axiom-dataset"
        assert post.headers[header] == "ds-" <> sig
      end
    end

    test "Datadog: histograms as count, sum, min and max, delta values as counts with their interval" do
      at = 1_793_491_200
      ns = &Integer.to_string(&1 * 1_000_000_000)

      metric = fn name, field, temporality, point ->
        times = %{"startTimeUnixNano" => ns.(at - 30), "timeUnixNano" => ns.(at)}

        %{
          "name" => name,
          "unit" => "s",
          field => %{
            "aggregationTemporality" => temporality,
            "dataPoints" => [Map.merge(times, point)]
          }
        }
      end

      hist = %{"count" => "4", "sum" => 2.5, "min" => 0.1, "max" => 1.5}

      metrics = [
        metric.("delta", "histogram", 1, hist),
        metric.("total", "exponentialHistogram", 2, Map.drop(hist, ["min", "max"])),
        metric.("quantiles", "summary", nil, %{"count" => "0", "sum" => 0}),
        metric.("requests", "sum", "AGGREGATION_TEMPORALITY_DELTA", %{"asInt" => "7"}),
        metric.("running", "sum", 2, %{"asInt" => "9"})
      ]

      req = %{"resourceMetrics" => [%{"scopeMetrics" => [%{"metrics" => metrics}]}]}

      got =
        for s <- Datadog.series_v2(req)["series"],
            [%{"timestamp" => ^at, "value" => v}] = s["points"],
            do: {s["metric"], s["type"], s["interval"], s["unit"], v}

      assert got == [
               {"delta.count", 1, 30, nil, 4.0},
               {"delta.max", 3, nil, "s", 1.5},
               {"delta.min", 3, nil, "s", 0.1},
               {"delta.sum", 1, 30, "s", 2.5},
               {"quantiles.count", 3, nil, nil, 0.0},
               {"quantiles.sum", 3, nil, "s", 0.0},
               {"requests", 1, 30, "s", 7.0},
               {"running", 3, nil, "s", 9.0},
               {"total.count", 3, nil, nil, 4.0},
               {"total.sum", 3, nil, "s", 2.5}
             ]
    end

    test "Grafana Cloud: batches share one lookup of the stack, and outlive grafana.com" do
      f = FakeObs.start(%{}, "tok", :grafana_cloud)
      {:ok, mod} = Kinds.fetch("grafana_cloud")
      # an id of its own: the cache is the node's
      inst = fn id ->
        %{
          id: "int_#{id}#{System.unique_integer([:positive])}",
          config: %{"base_url" => f.url, "stack" => "ket"},
          credentials: %{"write_token" => "tok"}
        }
      end

      req = Otlp.request("traces", export_items("traces"))
      # the forwarder sends every batch in a process of its own
      post = fn i -> Task.await(Task.async(fn -> Obs.post(mod, i, "traces", req) end)) end
      lookups = fn -> length(FakeObs.requests(f)) end

      known = inst.("a")
      assert :ok = post.(known)
      assert :ok = post.(known)
      # the stack and its gateway
      assert lookups.() == 2
      assert {:ok, keys} = Cachex.keys(Obs.cache())
      refute inspect(keys) =~ "tok"

      # without an answer from before the batch is kept, with one it goes out
      FakeObs.rate_limit(f, 1, 7)
      assert {:retry, 7000} = post.(inst.("b"))

      Application.put_env(:ket, mod, ttl: 0)
      on_exit(fn -> Application.delete_env(:ket, mod) end)
      FakeObs.rate_limit(f, 2, 7)
      sent = length(FakeObs.posts(f))
      assert :ok = post.(known)
      assert length(FakeObs.posts(f)) == sent + 1

      # what will not pass is an error
      assert {:error, m} = post.(put_in(known.credentials["write_token"], "nope"))
      assert m =~ "401"

      down = inst.("c")
      FakeObs.stop(f)
      assert {:retry, nil} = post.(down)
    end

    test "the regions' and environments' OTLP addresses" do
      for {kind, config, url} <- [
            {"newrelic", %{}, "https://otlp.nr-data.net/v1/logs"},
            {"newrelic", %{"region" => "eu"}, "https://otlp.eu01.nr-data.net/v1/logs"},
            {"honeycomb", %{"region" => "eu"}, "https://api.eu1.honeycomb.io/v1/logs"},
            {"axiom", %{"edge" => "eu-central-1", "logs_dataset" => "l"},
             "https://eu-central-1.aws.edge.axiom.co/v1/logs"},
            {"dynatrace", %{"environment" => "abc12345"},
             "https://abc12345.live.dynatrace.com/api/v2/otlp/v1/logs"}
          ] do
        {:ok, mod} = Kinds.fetch(kind)
        inst = %{config: config, credentials: elem(@kinds[kind], 2)}
        assert {:ok, %{url: ^url}} = mod.encode(inst, "logs", %{"resourceLogs" => []})
      end

      {:ok, better_stack} = Kinds.fetch("betterstack")
      inst = %{config: %{}, credentials: %{"source_token" => "t"}}
      assert {:error, "export_endpoint is not set" <> _} = better_stack.encode(inst, "logs", %{})
    end
  end
end
