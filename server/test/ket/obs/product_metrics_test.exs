defmodule Ket.Obs.ProductMetricsTest do
  # #406 (21 §5.4): every product metric source computes on fixture rows on each shared-suite backend (ClickHouse,
  # DuckDB; Doris by its goldens in product_metrics_golden_test.exs): events, a saved insight, AI, flags, crashes,
  # feedback, revenue, scripts, requests and users; counters accumulate across computations; the cardinality guard
  # folds into __other__ and counts drops; the job tick stores the points in otel_metrics (service ket.product).
  use Ket.AnalyticsCase, repo: true

  alias Ket.Insights.Saved
  alias Ket.Obs.{ProductMetric, ProductMetrics}
  alias Ket.QueryFixture, as: F
  alias Ket.Scripts.Store
  alias Ket.Test.ConnectorsFixture
  alias Ket.Trace

  setup_all do
    fx = F.setup_db()
    on_exit(fn -> F.drop(fx) end)
    %{fx: fx}
  end

  setup %{fx: fx} do
    c = ConnectorsFixture.tenancy()

    {:ok, script} =
      Store.create_script(%{
        project_id: c.project,
        slug: "enrich",
        name: "enrich",
        runtime: :js,
        origin: :dashboard,
        created_by: c.member
      })

    now = DateTime.utc_now() |> DateTime.truncate(:second)
    c = Map.merge(c, %{fx: fx, now: now, script: script.id, uuid: uuid(c.env)})
    fixtures!(c)
    Map.put(c, :opts, conn: fx.r, database: fx.db, canon_fn: fx[:canon])
  end

  defp uuid(id) do
    {:ok, {_p, raw}} = Ket.ID.decode(id)
    Ecto.UUID.load!(raw)
  end

  defp at(c, s), do: DateTime.add(c.now, s)
  defp ts(c, s), do: c |> at(s) |> Calendar.strftime("%Y-%m-%d %H:%M:%S")

  defp fixtures!(%{fx: fx} = c) do
    e = [env: c.uuid]

    F.events(fx, [
      {"e1", 1, "signup", ts(c, -30), e ++ [os: "iOS", country: "IT", props: %{"plan" => "pro"}]},
      {"e2", 2, "signup", ts(c, -30),
       e ++ [os: "iOS", country: "IT", props: %{"plan" => "free"}]},
      {"e3", 3, "signup", ts(c, -30), e ++ [os: "iOS", country: "FR", props: %{"plan" => "pro"}]},
      {"e4", 4, "signup", ts(c, -30),
       e ++ [os: "Android", country: "DE", props: %{"plan" => "free"}]},
      {"e5", 5, "signup", ts(c, -30),
       e ++ [os: "Android", country: "DE", props: %{"plan" => "team"}]},
      {"e6", 1, "purchase", ts(c, -30), e ++ [os: "iOS", props: %{"amount" => 10}]},
      {"e7", 1, "purchase", ts(c, -30), e ++ [os: "iOS", props: %{"amount" => 250}]}
    ])

    F.insert(
      fx,
      "ai_requests",
      ~w(env_id ts uuid provider resolved_model model_alias status http_status input_tokens output_tokens cost_micros latency_ms ttft_ms cache retention_days),
      [
        [
          c.uuid,
          at(c, -30),
          Ecto.UUID.generate(),
          "openai",
          "gpt-5",
          "fast",
          "ok",
          200,
          10,
          20,
          1_500_000,
          120,
          40,
          "exact_hit",
          365
        ],
        [
          c.uuid,
          at(c, -30),
          Ecto.UUID.generate(),
          "openai",
          "gpt-5",
          "fast",
          "ok",
          200,
          30,
          40,
          500_000,
          800,
          90,
          "none",
          365
        ],
        [
          c.uuid,
          at(c, -30),
          Ecto.UUID.generate(),
          "anthropic",
          "claude",
          "smart",
          "error",
          529,
          5,
          0,
          0,
          3000,
          0,
          "none",
          365
        ]
      ]
    )

    F.insert(fx, "flag_eval_counts", ~w(env_id ts flag_key variant source evals), [
      [c.uuid, at(c, -30), "new-checkout", "on", "server", 5],
      [c.uuid, at(c, -30), "new-checkout", "off", "server", 7]
    ])

    F.insert(
      fx,
      "flag_exposures",
      ~w(env_id flag_key day user_id variant first_ts last_ts exposures retention_days),
      [
        [
          c.uuid,
          "new-checkout",
          DateTime.to_date(c.now),
          Ecto.UUID.generate(),
          "on",
          at(c, -30),
          at(c, -30),
          3,
          365
        ],
        [
          c.uuid,
          "new-checkout",
          DateTime.to_date(c.now),
          Ecto.UUID.generate(),
          "on",
          at(c, -30),
          at(c, -30),
          2,
          365
        ]
      ]
    )

    F.insert(
      fx,
      "crash_occurrences",
      ~w(env_id ts received_at uuid user_id platform level handled retention_days),
      [
        [c.uuid, at(c, -30), at(c, -30), Ecto.UUID.generate(), F.uuid(1), "ios", "error", 0, 365],
        [c.uuid, at(c, -30), at(c, -30), Ecto.UUID.generate(), F.uuid(1), "ios", "fatal", 0, 365],
        [
          c.uuid,
          at(c, -30),
          at(c, -30),
          Ecto.UUID.generate(),
          F.uuid(2),
          "android",
          "error",
          1,
          365
        ]
      ]
    )

    F.insert(
      fx,
      "feedback",
      ~w(env_id ts uuid source question_id rating rating_scale retention_days),
      [
        [c.uuid, at(c, -30), Ecto.UUID.generate(), "survey", "nps", 10, 10, 365],
        [c.uuid, at(c, -30), Ecto.UUID.generate(), "survey", "nps", 9, 10, 365],
        [c.uuid, at(c, -30), Ecto.UUID.generate(), "survey", "nps", 3, 10, 365],
        [c.uuid, at(c, -30), Ecto.UUID.generate(), "widget", "csat", 5, 5, 365],
        [c.uuid, at(c, -30), Ecto.UUID.generate(), "widget", "csat", 2, 5, 365]
      ]
    )

    F.insert(
      fx,
      "revenue_events",
      ~w(env_id source_id provider event_key kind ts plan reporting_currency reporting_amount_micros version),
      [
        [c.uuid, "src", "stripe", "k1", "purchase", at(c, -30), "pro", "USD", 1_000_000, 1],
        [c.uuid, "src", "stripe", "k2", "renewal", at(c, -30), "team", "USD", 3_000_000, 1],
        [c.uuid, "src", "stripe", "k3", "refund", at(c, -30), "pro", "USD", -500_000, 1]
      ]
    )

    F.insert(
      fx,
      "script_invocations",
      ~w(env_id ts inv_id script_id version_id hook hook_class runtime status wall_us),
      [
        [
          c.uuid,
          at(c, -30),
          Ecto.UUID.generate(),
          uuid(c.script),
          Ecto.UUID.generate(),
          "event.received",
          "sync",
          "js",
          "ok",
          4_000
        ],
        [
          c.uuid,
          at(c, -30),
          Ecto.UUID.generate(),
          uuid(c.script),
          Ecto.UUID.generate(),
          "event.received",
          "sync",
          "js",
          "error",
          30_000
        ]
      ]
    )

    F.insert(
      fx,
      "request_traces",
      ~w(env_id ts request_id type route method status duration_us keep_reason retention_days),
      [
        [
          c.uuid,
          at(c, -30),
          Ecto.UUID.generate(),
          "api",
          "/v1/ops",
          "POST",
          200,
          20_000,
          "slow",
          365
        ],
        [
          c.uuid,
          at(c, -30),
          Ecto.UUID.generate(),
          "api",
          "/v1/ops",
          "POST",
          503,
          2_000_000,
          "error",
          365
        ],
        [
          c.uuid,
          at(c, -30),
          Ecto.UUID.generate(),
          "ai",
          "/v1/chat",
          "POST",
          200,
          900_000,
          "sampled",
          365
        ]
      ]
    )
  end

  defp metric!(c, attrs) do
    {:ok, m} =
      ProductMetrics.create(
        %{env_id: c.env},
        Map.merge(%{"name" => "m#{System.unique_integer([:positive])}"}, attrs),
        "test"
      )

    m
  end

  defp compute!(c, m, now \\ nil) do
    assert {:ok, m, _prev} = ProductMetrics.compute(m, now || c.now, c.opts)
    assert m.last_error == nil
    m
  end

  # %{labels => value} (counters, gauges) or %{labels => {count, sum, buckets}} (histograms)
  defp values(m) do
    m
    |> ProductMetrics.view()
    |> Map.fetch!(:series)
    |> Map.new(fn
      %{count: n} = s -> {s.labels, {n, s.sum, s.buckets}}
      s -> {s.labels, s.value}
    end)
  end

  defp run(c, attrs), do: c |> metric!(attrs) |> then(&compute!(c, &1)) |> values()

  test "events: count by platform, unique users, property sum and histogram, users active", c do
    assert run(c, %{
             "source" => "events",
             "measure" => "count",
             "params" => %{"event" => "signup"},
             "labels" => ["platform"]
           }) ==
             %{%{"platform" => "iOS"} => 3.0, %{"platform" => "Android"} => 2.0}

    assert run(c, %{
             "source" => "events",
             "measure" => "count",
             "params" => %{"event" => "sign*", "filters" => %{"prop.plan" => "pro"}}
           }) ==
             %{%{} => 2.0}

    assert run(c, %{
             "source" => "events",
             "measure" => "unique_users",
             "labels" => ["country"],
             "params" => %{"event" => "signup"}
           }) ==
             %{
               %{"country" => "IT"} => 2.0,
               %{"country" => "FR"} => 1.0,
               %{"country" => "DE"} => 2.0
             }

    assert run(c, %{
             "source" => "events",
             "measure" => "sum",
             "params" => %{"event" => "purchase", "property" => "amount"}
           }) ==
             %{%{} => 260.0}

    assert run(c, %{
             "source" => "events",
             "measure" => "histogram",
             "params" => %{
               "event" => "purchase",
               "property" => "amount",
               "buckets" => [100, 1000]
             }
           }) == %{%{} => {2.0, 260.0, [1.0, 2.0]}}

    by_plan =
      run(c, %{
        "source" => "events",
        "measure" => "count",
        "params" => %{"event" => "signup"},
        "labels" => ["prop.plan"]
      })

    assert by_plan == %{
             %{"prop.plan" => "pro"} => 2.0,
             %{"prop.plan" => "free"} => 2.0,
             %{"prop.plan" => "team"} => 1.0
           }

    parity(by_plan, :events)

    assert run(c, %{"source" => "users", "measure" => "active", "labels" => ["platform"]}) ==
             %{%{"platform" => "iOS"} => 3.0, %{"platform" => "Android"} => 2.0}
  end

  test "ai, flags, crashes and feedback", c do
    assert run(c, %{
             "source" => "ai",
             "measure" => "requests",
             "labels" => ["model", "status_class"]
           }) ==
             %{
               %{"model" => "gpt-5", "status_class" => "2xx"} => 2.0,
               %{"model" => "claude", "status_class" => "5xx"} => 1.0
             }

    assert run(c, %{"source" => "ai", "measure" => "cost", "labels" => ["provider"]}) ==
             %{%{"provider" => "openai"} => 2.0, %{"provider" => "anthropic"} => 0.0}

    assert run(c, %{"source" => "ai", "measure" => "tokens"}) == %{%{} => 105.0}
    assert run(c, %{"source" => "ai", "measure" => "errors"}) == %{%{} => 1.0}

    assert run(c, %{"source" => "ai", "measure" => "cache_hits", "labels" => ["alias"]}) ==
             %{%{"alias" => "fast"} => 1.0, %{"alias" => "smart"} => 0.0}

    assert run(c, %{
             "source" => "ai",
             "measure" => "latency",
             "params" => %{"buckets" => [100, 1000]}
           }) ==
             %{%{} => {3.0, 3920.0, [0.0, 2.0]}}

    assert run(c, %{"source" => "flags", "measure" => "evaluations", "labels" => ["variant"]}) ==
             %{%{"variant" => "on"} => 5.0, %{"variant" => "off"} => 7.0}

    assert run(c, %{"source" => "flags", "measure" => "exposures", "labels" => ["flag"]}) ==
             %{%{"flag" => "new-checkout"} => 5.0}

    assert run(c, %{"source" => "flags", "measure" => "exposed_users"}) == %{%{} => 2.0}

    assert run(c, %{
             "source" => "crashes",
             "measure" => "occurrences",
             "labels" => ["platform", "handled"]
           }) ==
             %{
               %{"platform" => "ios", "handled" => "0"} => 2.0,
               %{"platform" => "android", "handled" => "1"} => 1.0
             }

    assert run(c, %{"source" => "crashes", "measure" => "users"}) == %{%{} => 2.0}

    assert run(c, %{"source" => "feedback", "measure" => "responses", "labels" => ["source"]}) ==
             %{%{"source" => "survey"} => 3.0, %{"source" => "widget"} => 2.0}

    assert %{%{} => nps} = run(c, %{"source" => "feedback", "measure" => "nps"})
    assert_in_delta nps, 100 / 3, 1.0e-6
    assert run(c, %{"source" => "feedback", "measure" => "csat"}) == %{%{} => 50.0}
  end

  test "revenue, scripts (by slug) and kept requests", c do
    assert run(c, %{"source" => "revenue", "measure" => "revenue", "labels" => ["plan"]}) ==
             %{%{"plan" => "pro"} => 1.0, %{"plan" => "team"} => 3.0}

    assert run(c, %{"source" => "revenue", "measure" => "refunds"}) == %{%{} => 0.5}

    assert run(c, %{"source" => "revenue", "measure" => "payments", "labels" => ["currency"]}) ==
             %{%{"currency" => "USD"} => 2.0}

    assert run(c, %{
             "source" => "scripts",
             "measure" => "invocations",
             "labels" => ["script", "status"]
           }) ==
             %{
               %{"script" => "enrich", "status" => "ok"} => 1.0,
               %{"script" => "enrich", "status" => "error"} => 1.0
             }

    assert run(c, %{"source" => "scripts", "measure" => "errors"}) == %{%{} => 1.0}

    assert run(c, %{
             "source" => "scripts",
             "measure" => "duration",
             "params" => %{"buckets" => [10, 100]}
           }) ==
             %{%{} => {2.0, 34.0, [1.0, 2.0]}}

    assert run(c, %{
             "source" => "requests",
             "measure" => "requests",
             "labels" => ["route", "status_class"]
           }) ==
             %{
               %{"route" => "/v1/ops", "status_class" => "2xx"} => 1.0,
               %{"route" => "/v1/ops", "status_class" => "5xx"} => 1.0,
               %{"route" => "/v1/chat", "status_class" => "2xx"} => 1.0
             }

    assert run(c, %{"source" => "requests", "measure" => "errors"}) == %{%{} => 1.0}
  end

  test "a saved trends insight: its series' latest value", c do
    {:ok, ins} =
      Saved.create(
        c.project,
        %{
          name: "Sign-ups",
          query: %{
            "kind" => "trends",
            "date_range" => %{"from" => "-1d"},
            "interval" => "day",
            "series" => [%{"event" => "signup", "math" => "total"}],
            "viz" => %{"type" => "line"}
          }
        },
        nil
      )

    assert [{%{"series" => _}, 5.0}] =
             c
             |> run(%{
               "source" => "insight",
               "measure" => "value",
               "params" => %{"insight_id" => ins.id},
               "labels" => ["series"]
             })
             |> Map.to_list()
  end

  test "counters accumulate across computations; a definition change resets them", c do
    m =
      metric!(c, %{"source" => "events", "measure" => "count", "params" => %{"event" => "signup"}})

    m = compute!(c, m)
    assert values(m) == %{%{} => 5.0}

    # the next window holds nothing new: the counter stays
    m = compute!(c, m, at(c, 60))
    assert values(m) == %{%{} => 5.0}

    F.events(c.fx, [{"e8", 6, "signup", ts(c, 90), [env: c.uuid, os: "iOS"]}])
    m = compute!(c, m, at(c, 120))
    assert values(m) == %{%{} => 6.0}

    {:ok, m, _} = ProductMetrics.update(%{env_id: c.env}, m.id, %{"labels" => ["platform"]})

    assert m.state == %{} and m.computed_at == nil and
             DateTime.compare(m.reset_at, m.inserted_at) == :gt
  end

  test "counters count late rows when they arrive and trail now by the ingest lag", c do
    m =
      metric!(c, %{"source" => "events", "measure" => "count", "params" => %{"event" => "signup"}})

    m = compute!(c, m)
    m = compute!(c, m, at(c, 60))
    assert values(m) == %{%{} => 5.0}

    lag = div(ProductMetrics.lag_ms(), 1000)
    # an offline-queued row: its ts is in a window already computed, it reaches the store later
    F.events(c.fx, [{"late", 6, "signup", ts(c, 10), [env: c.uuid, received: ts(c, 100)]}])
    # a row received just before `now` may still be in the batcher: the next window takes it
    F.events(c.fx, [{"fresh", 7, "signup", ts(c, 120 - div(lag, 2)), [env: c.uuid]}])

    m = compute!(c, m, at(c, 120))
    assert values(m) == %{%{} => 6.0}
    m = compute!(c, m, at(c, 180))
    assert values(m) == %{%{} => 7.0}
  end

  test "the guard keeps the top label sets, folds the rest into __other__ and counts them", c do
    m =
      metric!(c, %{
        "source" => "events",
        "measure" => "count",
        "labels" => ["event", "country"],
        "max_series" => 2
      })

    m = compute!(c, m)
    v = values(m)

    # four label sets: (signup, IT) 2, (signup, DE) 2, (purchase, "") 2, (signup, FR) 1; ties break on the labels
    assert v == %{
             %{"event" => "signup", "country" => "IT"} => 2.0,
             %{"event" => "signup", "country" => "DE"} => 2.0,
             %{"event" => "__other__", "country" => "__other__"} => 3.0
           }

    assert m.dropped_total == 2
    assert m.series_count == 3

    # without labels there is one series, never folded
    assert {[%{value: 1.0}], 0} =
             ProductMetrics.guard(
               [%{labels: %{}, value: 1.0, rank: 1.0}],
               [],
               1,
               {"counter", :sum}
             )
  end

  test "preview computes a definition once without saving it, with the guard and the env cap",
       c do
    metric!(c, %{"source" => "ai", "measure" => "cost", "labels" => ["model"], "max_series" => 9})

    assert {:ok, p} =
             ProductMetrics.preview(
               %{env_id: c.env},
               %{
                 "source" => "events",
                 "measure" => "count",
                 "labels" => ["event", "country"],
                 "max_series" => 2
               },
               c.opts ++ [now: c.now]
             )

    assert %{estimate: 3, env_series: 10, env_cap: 20_000, series: 3, dropped: 2} = p

    assert Enum.any?(
             p.values,
             &(&1.labels == %{"event" => "__other__", "country" => "__other__"})
           )

    assert Repo.aggregate(ProductMetric, :count) == 1
  end

  test "the tick computes due metrics, stores them as ket.product points and is traced as analytics queries",
       c do
    stored =
      metric!(c, %{
        "source" => "events",
        "measure" => "count",
        "name" => "signups",
        "params" => %{"event" => "signup"}
      })

    _off = metric!(c, %{"source" => "ai", "measure" => "requests", "enabled" => false})
    _gauge = metric!(c, %{"source" => "crashes", "measure" => "users", "store" => false})

    Trace.start(trace_id: :crypto.strong_rand_bytes(16), request_id: "req_t")
    assert ProductMetrics.tick(c.now, c.opts) == 2
    trace = Trace.finish()
    assert Enum.count(trace.spans, &(&1.name == "analytics.query")) == 2

    # not due again within its interval
    assert ProductMetrics.tick(at(c, 30), c.opts) == 0

    points =
      for {_n, env, entries} <- :ets.tab2list(:ket_ingest_wal_memory),
          env == c.env,
          {:otel_metric, cols} <- entries,
          do: cols

    assert [%{name: "ket_signups", service_name: "ket.product", value: 5.0}] = points
    assert DateTime.compare(Repo.get!(ProductMetric, stored.id).computed_at, c.now) == :eq
  end
end
