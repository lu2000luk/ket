defmodule Ket.Integrations.ObsKindsTest do
  # #397 (21 §3–§4.3): the first observability kinds (jaeger, zipkin, tempo, loki, prometheus) against
  # Ket.Test.FakeObs: test/2 and auth, live pull (cursor advance, the overlap re-read, 429), backfill (window halving
  # and doubling, resume from the saved cursor, Retry-After waits), freshness marking the install `degraded`, every
  # normalized query shape, the push guide Op and the scheduler. Pages go to a recording sink here; the analytics
  # writer (dedupe token, anti-join) is Ket.Otel.ImportTest. The app env and Oban are node-global: not async.
  use Ket.RepoCase, async: false

  import Ecto.Query, only: [from: 2]

  alias Ket.{Integrations, Ops, Repo}
  alias Ket.Integrations.{Integration, Kinds, Obs, Run}
  alias Ket.Integrations.Obs.{Common, Loki, Otlp, Prometheus}
  alias Ket.Obs.{Federation, Query}
  alias Ket.Test.{ConnectorsFixture, FakeObs}

  @kinds %{
    "jaeger" => "traces",
    "zipkin" => "traces",
    "tempo" => "traces",
    "loki" => "logs",
    "prometheus" => "metrics"
  }
  @min 60_000

  defmodule Sink do
    @moduledoc false
    # records each page; `:fail_after` in the process dictionary makes the nth write fail
    def write(_inst, _env_id, sig, req, token) do
      n = Process.get(:sink_writes, 0) + 1
      Process.put(:sink_writes, n)

      if n == Process.get(:fail_after),
        do: {:error, "sink down"},
        else: record(sig, req, token)
    end

    defp record(sig, req, token) do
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

  defmodule MultiKind do
    @moduledoc false
    # a kind pulling all three signals, one non-full page per window
    def matrix, do: %{"pull" => Obs.row(["traces", "logs", "metrics"])}

    def pull(_inst, req, _opts),
      do: {:ok, %{full: false, newest_ms: req.to_ms, count: 1, request: req.signal}}
  end

  defmodule BusySink do
    @moduledoc false
    # every page reads more than the whole run budget
    def write(_inst, _env_id, sig, _req, _token) do
      send(self(), {:busy, sig})
      {:ok, %{"read" => 1000, "written" => 1000}}
    end
  end

  defmodule FilterSink do
    @moduledoc false
    # a filter that only logs can pass
    def write(_inst, _env_id, "logs", _req, _token),
      do: {:ok, %{"read" => 3, "written" => 1, "deduped" => 0, "filtered" => 2}}

    def write(_inst, _env_id, _sig, _req, _token),
      do: {:ok, %{"read" => 3, "written" => 0, "deduped" => 0, "filtered" => 3}}
  end

  setup do
    c = ConnectorsFixture.tenancy()
    on_exit(ConnectorsFixture.allow_hosts())
    opts = Ket.Jobs.options(false, Ket.Application.jobs())
    start_supervised!({Oban, Keyword.put(opts, :testing, :manual)})

    now = div(System.os_time(:millisecond), @min) * @min
    f = FakeObs.start(data(now), "tok")
    on_exit(fn -> FakeObs.stop(f) end)

    Map.merge(c, %{f: f, now: now, target: %{org_id: c.org, project_id: c.project, env_id: c.env}})
  end

  # 12 traces (web → api, one every 10 min, the newest 30 s old; trace 4 failed), a log line per trace, a
  # counter sample a minute for 3 hours
  defp data(now) do
    spans =
      for t <- 1..12, start = now - 30_000 - (t - 1) * 10 * @min do
        [
          span(t, t * 2, nil, "web", "GET /items", start, if(t == 4, do: 2, else: 0)),
          span(t, t * 2 + 1, t * 2, "api", "SELECT items", start + 5, 0)
        ]
      end

    logs =
      for t <- 1..12 do
        %{
          "time_ns" => (now - 15_000 - (t - 1) * 10 * @min) * 1_000_000,
          "service" => "web",
          "severity_text" => if(t == 4, do: "error", else: "info"),
          "severity_number" => if(t == 4, do: 17, else: 9),
          "body" => "served items #{t}",
          "trace_id" => hex(t, 32),
          "span_id" => nil,
          "attributes" => %{},
          "resource" => %{}
        }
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

  defp span(t, s, parent, svc, name, start_ms, status) do
    %{
      "trace_id" => hex(t, 32),
      "span_id" => hex(s, 16),
      "parent_span_id" => parent && hex(parent, 16),
      "name" => name,
      "kind" => 2,
      "status_code" => status,
      "status_message" => "",
      "service" => svc,
      "start_ns" => start_ms * 1_000_000,
      "end_ns" => (start_ms + 20) * 1_000_000,
      "attributes" => %{"http.route" => "/items"},
      "resource" => %{},
      "events" => []
    }
  end

  defp hex(n, w),
    do: n |> Integer.to_string(16) |> String.downcase() |> String.pad_leading(w, "0")

  defp install(c, kind, config \\ %{}, token \\ "tok") do
    config =
      Map.merge(
        %{"base_url" => c.f.url, "export_endpoint" => c.f.url}
        |> Map.merge(
          if kind == "prometheus", do: %{"metric_selectors" => ["http_requests_total"]}, else: %{}
        ),
        config
      )

    attrs = %{kind: kind, name: kind, config: config, credentials: %{"bearer_token" => token}}
    {:ok, i, _} = Integrations.create(c.target, attrs, "test")
    {:ok, inst} = Integrations.resolved(i, c.env)
    {:ok, mod} = Kinds.fetch(kind)
    %{i: i, inst: inst, mod: mod}
  end

  defp sync(x, args, now, opts \\ []) do
    args = Map.merge(%{kind: :sync, params: %{}, cursor: %{}}, args)

    x.mod.sync(
      x.inst,
      args,
      Keyword.merge([now: now, sink: Sink, sleep: &send(self(), {:slept, &1})], opts)
    )
  end

  defp pages do
    receive do
      {:page, sig, token, items} -> [{sig, token, items} | pages()]
    after
      0 -> []
    end
  end

  describe "kinds" do
    test "each first kind is in the catalog with its matrix and capabilities and passes test/2" do
      catalog = Map.new(Integrations.kinds(), &{&1.kind, &1})

      for {kind, sig} <- @kinds do
        k = catalog[kind]
        assert sig in k.matrix["pull"]["signals"], kind

        assert ~w(otel_pull otel_backfill otel_federated telemetry_sink) -- k.capabilities == [],
               kind

        assert k.syncs and k.queries
        assert "otel_pull" in Integrations.capabilities()
      end

      assert catalog["slack"].matrix == nil
    end

    test "test/2 and health/2 pass with the key and fail without it", c do
      for kind <- Map.keys(@kinds) do
        x = install(c, kind)
        assert {:ok, _} = x.mod.test(x.inst, []), kind
        assert :ok = x.mod.health(x.inst, []), kind

        bad = %{x.inst | credentials: %{"bearer_token" => "nope"}}
        assert {:error, msg} = x.mod.test(bad, []), kind
        assert msg =~ "401", kind
      end
    end
  end

  describe "live pull" do
    test "each kind reads from its cursor minus the overlap and advances it", c do
      for {kind, sig} <- @kinds do
        x = install(c, kind)
        assert {:ok, st, cursor} = sync(x, %{}, c.now)
        assert %{"to" => to, "newest" => newest} = cursor["pull"][sig], kind
        assert to == c.now and newest <= c.now and newest > c.now - 3 * @min, kind
        assert st["pages"] >= 1 and st["read"] > 0, kind

        # the first pull reads one interval plus the overlap
        first = pages()
        assert [{^sig, token, items} | _] = first, kind
        assert token == Obs.token(x.inst, sig, c.now - 180_000, c.now), kind
        assert items != []

        # the next one starts at the saved end minus the overlap (late data is re-read; the writer dedupes)
        later = c.now + @min
        assert {:ok, _st, cursor2} = sync(x, %{cursor: cursor}, later)
        assert cursor2["pull"][sig]["to"] == later
        assert [{^sig, token2, _} | _] = pages(), kind
        assert token2 == Obs.token(x.inst, sig, c.now - 120_000, later), kind
        assert cursor2["pulled_at"] == later

        # saved on the install after each window
        assert Repo.get!(Integration, x.i.id).cursor["pull"][sig]["to"] == later
      end
    end

    test "a full page splits its window; services filters what is kept", c do
      x = install(c, "jaeger", %{"page_size" => 1, "services" => ["web"]})

      assert {:ok, st, _} =
               sync(x, %{cursor: %{"pull" => %{"traces" => %{"to" => c.now - 35 * @min}}}}, c.now)

      # windows split down to one second; a page still full there is written and counted
      assert st["pages"] > 4
      spans = Enum.flat_map(pages(), &elem(&1, 2))
      assert spans != [] and Enum.all?(spans, &(&1["service"] == "web"))
      # four traces in the window, one per page: every one read once
      assert spans |> Enum.map(& &1["trace_id"]) |> Enum.uniq() |> length() == 4
    end

    test "a signal that spends its budget share does not starve the next ones", c do
      x = install(c, "tempo")
      config = x.inst.config |> Map.delete("pull_signals") |> Map.put("max_items_per_min", 100)
      inst = %{x.inst | config: config}

      assert {:ok, st, cursor} =
               Obs.sync(MultiKind, inst, %{kind: :sync, params: %{}, cursor: %{}},
                 now: c.now,
                 sink: BusySink
               )

      for sig <- ~w(traces logs metrics) do
        assert_received {:busy, ^sig}
        assert cursor["pull"][sig]["to"] == c.now, sig
      end

      assert st["read"] == 3000
    end

    test "a run names the signals of which the filter kept nothing", c do
      x = install(c, "tempo")
      inst = %{x.inst | config: Map.delete(x.inst.config, "pull_signals")}
      args = %{kind: :sync, params: %{}, cursor: %{}}
      assert {:ok, st, _} = Obs.sync(MultiKind, inst, args, now: c.now, sink: FilterSink)
      assert Enum.sort(st["filtered_out"]) == ["metrics", "traces"]
      assert {:ok, st, _} = Obs.sync(MultiKind, inst, args, now: c.now, sink: BusySink)
      refute is_map_key(st, "filtered_out")
    end

    test "a cursor older than the pull range counts the skipped gap", c do
      x = install(c, "tempo")
      last = c.now - 30 * 60 * @min
      cursor = %{"pull" => %{"traces" => %{"to" => last}}}
      assert {:ok, st, cursor} = sync(x, %{cursor: cursor}, c.now)
      assert st["skipped_ms"] == c.now - 86_400_000 - last
      assert cursor["pull"]["traces"]["to"] == c.now
    end

    test "a 429 stops the pull without moving the cursor", c do
      x = install(c, "tempo")
      FakeObs.rate_limit(c.f, 1)
      assert {:ok, %{"rate_limited" => true}, cursor} = sync(x, %{}, c.now)
      assert cursor["pull"]["traces"] == %{}
      assert pages() == []
    end
  end

  describe "backfill" do
    test "windows halve on full pages and double on sparse ones; a broken run resumes from its cursor",
         c do
      x = install(c, "jaeger", %{"page_size" => 2})
      from = DateTime.from_unix!(div(c.now - 12 * 60 * @min, 1000))

      params = %{
        "from" => DateTime.to_iso8601(from),
        "to" => DateTime.to_iso8601(DateTime.from_unix!(div(c.now, 1000)))
      }

      Process.put(:fail_after, 4)
      assert {:error, "sink down"} = sync(x, %{kind: :backfill, params: params}, c.now)
      saved = Repo.get!(Integration, x.i.id).cursor["backfill"]
      assert %{"below" => below, "window_ms" => size, "signal" => "traces"} = saved
      # six traces an hour with two per service page: the first hour window was halved
      assert size < 3_600_000
      assert below < c.now
      first = pages()
      assert length(first) == 3

      Process.delete(:fail_after)
      before = length(FakeObs.requests(c.f))

      assert {:ok, st, cursor} =
               sync(x, %{kind: :backfill, params: params, cursor: %{"backfill" => saved}}, c.now)

      assert cursor["backfill"]["done"] == true
      assert st["windows"] > 0

      windows =
        for {"/api/traces", q} <- Enum.drop(FakeObs.requests(c.f), before),
            do: {String.to_integer(q["start"]), String.to_integer(q["end"])}

      # resumed below the last written window, never re-reading it
      assert Enum.all?(windows, fn {_, e} -> e <= below * 1000 end)
      # past the data the windows grew
      assert Enum.any?(windows, fn {s, e} -> e - s > 3_600_000_000 end)

      traces =
        (first ++ pages())
        |> Enum.flat_map(&elem(&1, 2))
        |> Enum.map(& &1["trace_id"])
        |> Enum.uniq()

      assert length(traces) == 12

      # the same range again is a new run only after `done`: it starts over
      assert {:ok, _, again} = sync(x, %{kind: :backfill, params: params, cursor: cursor}, c.now)
      assert again["backfill"]["done"] == true
    end

    test "Retry-After waits, then the run goes on", c do
      x = install(c, "loki")
      FakeObs.rate_limit(c.f, 2)

      params = %{
        "from" => DateTime.to_iso8601(DateTime.from_unix!(div(c.now - 3 * 60 * @min, 1000)))
      }

      assert {:ok, st, cursor} = sync(x, %{kind: :backfill, params: params}, c.now)
      assert st["rate_limit_waits"] == 2
      assert_received {:slept, _}
      assert cursor["backfill"]["done"]
      logs = Enum.flat_map(pages(), &elem(&1, 2))
      assert length(logs) == 12
    end

    test "signals narrow a backfill; a range past retention reads nothing", c do
      x = install(c, "prometheus")
      old = DateTime.to_iso8601(DateTime.from_unix!(div(c.now, 1000) - 400 * 86_400))
      to = DateTime.to_iso8601(DateTime.from_unix!(div(c.now, 1000) - 200 * 86_400))

      assert {:ok, %{"outside_retention" => true}, _} =
               sync(
                 x,
                 %{
                   kind: :backfill,
                   params: %{"from" => old, "to" => to, "signals" => ["metrics"]}
                 },
                 c.now
               )

      assert {:ok, _, cursor} =
               sync(
                 x,
                 %{kind: :backfill, params: %{"from" => old, "signals" => ["traces"]}},
                 c.now
               )

      assert cursor["backfill"]["done"]
      assert pages() == []
    end
  end

  describe "freshness" do
    test "a pull older than 3 intervals marks the install degraded at its health check", c do
      x = install(c, "zipkin")
      assert {:ok, _, cursor} = sync(x, %{}, c.now)
      Integrations.save_cursor(x.i.id, cursor)
      i = Repo.get!(Integration, x.i.id)

      assert Obs.freshness(x.mod, i, c.now) == :ok
      assert {:degraded, msg} = Obs.freshness(x.mod, i, c.now + 10 * @min)
      assert msg =~ "s old"
      assert Obs.freshness(x.mod, %{i | cursor: %{}}, c.now) == :skip

      # the health check (the vendor answers) turns stale data into `degraded`
      Integrations.save_cursor(
        x.i.id,
        put_in(cursor, ["pull", "traces", "newest"], c.now - 10 * @min)
      )

      checked = Integrations.check(Repo.get!(Integration, x.i.id))
      assert checked.status == :degraded
      assert checked.last_error =~ "old"
    end
  end

  describe "normalized queries" do
    test "trace_get, trace_search and labels on the trace kinds", c do
      for kind <- ~w(jaeger zipkin tempo) do
        x = install(c, kind)
        {:ok, get} = Query.new("trace_get", %{"trace_id" => hex(4, 32)})
        assert {:ok, %{"spans" => spans}} = x.mod.query(x.inst, get, []), kind
        assert length(spans) == 2

        {:ok, search} =
          Query.new("trace_search", %{
            "service" => "web",
            "from_ms" => c.now - 60 * @min,
            "to_ms" => c.now
          })

        assert {:ok, %{"traces" => traces}} = x.mod.query(x.inst, search, []), kind
        assert traces != [] and Enum.all?(traces, &is_binary(&1["trace_id"])), kind

        {:ok, labels} = Query.new("labels", %{"signal" => "traces", "name" => tag(kind)})
        assert {:ok, %{"values" => values}} = x.mod.query(x.inst, labels, []), kind
        assert "web" in values, kind

        {:ok, logs} = Query.new("log_search", %{})
        assert {:error, m} = x.mod.query(x.inst, logs, []), kind
        assert m =~ "log_search"

        {:ok, missing} = Query.new("trace_get", %{"trace_id" => hex(99, 32)})
        assert {:error, "trace not found"} = x.mod.query(x.inst, missing, []), kind
      end
    end

    test "a duration decides over all traces, not the newest ones", c do
      # trace 9 takes 5 s, all others 25 ms
      d = data(c.now)
      slow = hex(9, 32)

      spans =
        for s <- d.spans,
            do:
              if(s["trace_id"] == slow and s["parent_span_id"] == nil,
                do: Map.update!(s, "end_ns", &(&1 + 5_000_000_000)),
                else: s
              )

      f = FakeObs.start(%{d | spans: spans}, "tok")
      on_exit(fn -> FakeObs.stop(f) end)
      window = %{"from_ms" => c.now - 180 * @min, "to_ms" => c.now, "limit" => 2}

      for kind <- ~w(jaeger zipkin) do
        x = install(%{c | f: f}, kind)

        search = fn params ->
          {:ok, q} = Query.new("trace_search", Map.merge(window, params))
          {:ok, r} = x.mod.query(x.inst, q, [])
          {Enum.map(r["traces"], & &1["trace_id"]), r["partial"]}
        end

        assert {[^slow, _], false} = search.(%{"order" => "slowest"}), kind
        assert {[^slow], false} = search.(%{"min_duration_ms" => 1000}), kind
        assert {[a, b], false} = search.(%{"max_duration_ms" => 1000}), kind
        assert [a, b] == [hex(1, 32), hex(2, 32)], kind
      end
    end

    test "tempo refuses attribute keys TraceQL cannot express and escapes services for RE2", c do
      x = install(c, "tempo", %{"services" => ["checkout api"]})
      {:ok, bad} = Query.new("trace_search", %{"attributes" => [["http.status code", "500"]]})
      assert {:error, m} = x.mod.query(x.inst, bad, [])
      assert m =~ "not a Tempo tag"
      assert Common.re2_alternation(["a b#", "x.y(z)"]) == ~S"a b#|x\.y\(z\)"
    end

    defp tag("tempo"), do: "resource.service.name"
    defp tag(_), do: "service.name"

    test "log_search and labels on loki", c do
      x = install(c, "loki")

      {:ok, q} =
        Query.new("log_search", %{
          "contains" => "items 4",
          "from_ms" => c.now - 120 * @min,
          "to_ms" => c.now,
          "min_severity" => 17
        })

      assert {:ok, %{"logs" => [log], "partial" => false}} = x.mod.query(x.inst, q, [])
      assert log["body"] == "served items 4" and log["severity_text"] == "error"
      assert Loki.logql(q) == ~s({service_name=~".+"} |= "items 4")

      # services escape only RE2 metacharacters (RE2 refuses `\ `)
      {:ok, svc} = Query.new("log_search", %{"services" => ["checkout api", "a.b"]})
      assert Loki.logql(svc) == ~S({service_name=~"checkout api|a\\.b"})

      # an attribute key LogQL cannot express is refused, not dropped
      {:ok, bad} = Query.new("log_search", %{"attributes" => %{"status code" => "500"}})
      assert {:error, m} = x.mod.query(x.inst, bad, [])
      assert m =~ "not a Loki label name"

      {:ok, labels} = Query.new("labels", %{"signal" => "logs", "name" => "service_name"})
      assert {:ok, %{"values" => ["web"]}} = x.mod.query(x.inst, labels, [])
    end

    test "metric_range and labels on prometheus, and through integrations.query", c do
      x = install(c, "prometheus")

      {:ok, q} =
        Query.new("metric_range", %{
          "name" => "http_requests_total",
          "aggregation" => "sum",
          "by" => ["code"],
          "matchers" => [["job", "=", "api"]],
          "from_ms" => c.now - 10 * @min,
          "to_ms" => c.now,
          "step_s" => 60
        })

      assert {:ok, %{"series" => series}} = x.mod.query(x.inst, q, [])
      assert length(series) == 2 and Enum.all?(series, &(length(&1["points"]) == 11))

      assert {:ok, ~s|sum by (code) (http_requests_total{job="api"})|} =
               Prometheus.promql(q)

      {:ok, names} = Query.new("labels", %{"signal" => "metrics"})
      assert {:ok, %{"names" => ["__name__", "code", "job"]}} = x.mod.query(x.inst, names, [])

      assert {:ok, %{result: %{"series" => [_, _]}}} =
               Ops.run("integrations.query", c.admin, %{
                 org_id: c.org,
                 env_id: c.env,
                 id: "prometheus",
                 query: %{
                   "shape" => "metric_range",
                   "name" => "http_requests_total",
                   "from_ms" => c.now - 10 * @min,
                   "to_ms" => c.now
                 }
               })

      assert {:error, %Ket.Error{code: :invalid_input, details: %{reason: "invalid_query"}}} =
               Ops.run("integrations.query", c.admin, %{
                 org_id: c.org,
                 env_id: c.env,
                 id: "prometheus",
                 query: %{
                   "shape" => "metric_range",
                   "name" => "x",
                   "matchers" => [["a", "~", "b"]]
                 }
               })
    end
  end

  describe "Ops and scheduling" do
    test "obs.push_guide: a placeholder key, or a minted ingest-only key", c do
      x = install(c, "tempo")

      assert {:ok, g} = Ops.run("obs.push_guide", c.admin, %{env_id: c.env, integration: "tempo"})
      assert g.kind == "tempo" and g.signals == ["traces"] and g.token == nil
      assert g.collector =~ "otlphttp/ket:" and g.collector =~ "<KET_SECRET_KEY>"
      assert g.collector =~ x.inst.config["export_endpoint"]
      assert g.alloy =~ ~s(otelcol.exporter.otlphttp "ket")
      assert g.endpoint =~ ~r{/otlp\z}

      assert {:ok, m} =
               Ops.run("obs.push_guide", c.admin, %{env_id: c.env, kind: "loki", mint_key: true})

      assert "ket_sk_" <> _ = m.token
      assert m.collector =~ m.token
      assert Ket.Keys.get(c.org, m.key_id).surfaces == ["sdk"]

      assert {:error, %Ket.Error{code: :invalid_input}} =
               Ops.run("obs.push_guide", c.admin, %{env_id: c.env, kind: "slack"})
    end

    test "federated_signals turns live queries off per signal; a broken pull_filter is refused",
         c do
      x = install(c, "loki", %{})

      names = fn ->
        for %{name: "loki"} = s <- Federation.sources(c.target), do: s.signals
      end

      assert names.() == [["logs"]]

      set = fn config ->
        Ops.run("integrations.update", c.admin, %{
          org_id: c.org,
          env_id: c.env,
          id: x.i.id,
          config: config
        })
      end

      assert {:ok, _} = set.(%{"federated_signals" => []})
      assert names.() == []

      assert {:error, %Ket.Error{code: :invalid_input, message: "pull_filter" <> _}} =
               set.(%{"pull_filter" => "severity >="})

      assert {:ok, _} = set.(%{"pull_filter" => "severity >= 13"})
    end

    test "integrations.backfill takes signals; the pull tick starts due pulls once", c do
      x = install(c, "loki", %{"pull_signals" => ["logs"], "interval_s" => 60})

      assert {:ok, run} =
               Ops.run("integrations.backfill", c.admin, %{
                 org_id: c.org,
                 env_id: c.env,
                 id: "loki",
                 from: DateTime.to_iso8601(DateTime.from_unix!(div(c.now, 1000) - 3600)),
                 signals: ["logs"]
               })

      assert run.params["signals"] == ["logs"]

      {:ok, _} =
        Ops.run("integrations.cancel_run", c.admin, %{
          org_id: c.org,
          env_id: c.env,
          run_id: run.id
        })

      assert Integrations.start_due_pulls(c.now) == 1
      # one import run at a time
      assert Integrations.start_due_pulls(c.now) == 0

      assert [%Run{kind: :sync}] =
               Repo.all(from r in Run, where: r.integration_id == ^x.i.id and r.kind == :sync)

      # not due before its interval
      Integrations.save_cursor(x.i.id, %{"pulled_at" => c.now})
      Repo.update_all(from(r in Run, where: r.integration_id == ^x.i.id), set: [status: :ok])
      assert Integrations.start_due_pulls(c.now + 30_000) == 0
      assert Integrations.start_due_pulls(c.now + 60_000) == 1
    end
  end
end
