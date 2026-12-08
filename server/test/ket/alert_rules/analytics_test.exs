defmodule Ket.AlertRules.AnalyticsTest do
  # The analytics metrics of ops alert rules (12 §4.2) on every analytics backend of the shared suite (ClickHouse,
  # DuckDB): each metric fires on its fixture rows and resolves once its window is clean, script filters and
  # group-by labels (script slugs, env), plus the rule preview. Doris is proven by goldens (golden_test.exs).
  use Ket.AnalyticsCase, repo: true

  alias Ket.AlertRules
  alias Ket.AlertRules.{Incident, Rule}
  alias Ket.QueryFixture, as: F
  alias Ket.Scripts.Store
  alias Ket.Test.ConnectorsFixture

  import Ecto.Query, only: [from: 2]

  setup_all do
    fx = F.setup_db()
    on_exit(fn -> F.drop(fx) end)
    %{fx: fx}
  end

  setup %{fx: fx} do
    c = ConnectorsFixture.tenancy()

    scripts =
      for slug <- ~w(checkout-v2 checkout-v3 welcome), into: %{} do
        {:ok, s} =
          Store.create_script(%{
            project_id: c.project,
            slug: slug,
            name: slug,
            runtime: :js,
            origin: :dashboard,
            created_by: c.member
          })

        {slug, s.id}
      end

    # fixtures sit a minute before now; every test reads at its own `now`
    now = DateTime.utc_now() |> DateTime.truncate(:second)
    Map.merge(c, %{scripts: scripts, now: now, opts: [conn: fx.r, database: fx.db]})
  end

  defp uuid(id) do
    {:ok, {_p, raw}} = Ket.ID.decode(id)
    Ecto.UUID.load!(raw)
  end

  defp at(c, s), do: DateTime.add(c.now, s)

  @inv_cols ~w(env_id ts inv_id script_id version_id hook hook_class runtime status wall_us)

  defp invocations(fx, c, env, slug, rows) do
    F.insert(
      fx,
      "script_invocations",
      @inv_cols,
      for {status, wall_us} <- rows do
        [
          uuid(env),
          at(c, -60),
          Ecto.UUID.generate(),
          uuid(c.scripts[slug]),
          Ecto.UUID.generate(),
          "crash.report",
          "sync",
          "js",
          status,
          wall_us
        ]
      end
    )
  end

  @ai_cols ~w(env_id ts uuid provider resolved_model model_alias status latency_ms ttft_ms cost_micros retention_days)

  defp ai(fx, c, rows) do
    F.insert(
      fx,
      "ai_requests",
      @ai_cols,
      for {status, latency, ttft, cost} <- rows do
        [
          uuid(c.env),
          at(c, -60),
          Ecto.UUID.generate(),
          "openai",
          "gpt-5",
          "fast",
          status,
          latency,
          ttft,
          cost,
          # the table's TTL expires rows at ts + retention_days
          365
        ]
      end
    )
  end

  defp rule!(c, scope, attrs) do
    target =
      case scope do
        :env -> %{org_id: c.org, project_id: c.project, env_id: c.env}
        :project -> %{org_id: c.org, project_id: c.project}
      end

    defaults = %{
      "name" => attrs["metric"],
      "window_s" => 300,
      "resolve_after" => 1,
      "no_data" => "ok"
    }

    {:ok, r} = AlertRules.create_rule(target, Map.merge(defaults, attrs), "test")
    r
  end

  defp eval(c, r, at), do: :ok = AlertRules.evaluate_rule(Repo.get!(Rule, r.id), at, c.opts)

  defp incidents(r),
    do: Repo.all(from i in Incident, where: i.rule_id == ^r.id, order_by: [asc: i.dedup_key])

  # fires at now, resolves an hour later (its window holds no rows then)
  defp fires_and_resolves(c, r) do
    eval(c, r, c.now)
    incs = incidents(r)
    assert incs != [], "#{r.metric} did not fire"
    assert Enum.all?(incs, &(&1.state == :firing)), r.metric
    eval(c, r, at(c, 3600))
    assert Enum.all?(incidents(r), &(&1.state == :resolved)), "#{r.metric} did not resolve"
    incs
  end

  test "script metrics: duration, errors, error rate, timeouts and circuit opens, per script",
       %{fx: fx} = c do
    invocations(fx, c, c.env, "checkout-v2", [
      {"ok", 400_000},
      {"error", 900_000},
      {"timeout", 1_000_000},
      {"circuit_open", 0}
    ])

    invocations(fx, c, c.env, "welcome", [{"ok", 1_000}, {"ok", 1_000}])

    [dur] =
      fires_and_resolves(
        c,
        rule!(c, :env, %{
          "metric" => "script.duration",
          "aggregation" => "max",
          "op" => ">",
          "threshold" => 500,
          "filters" => %{"script" => "checkout-*"}
        })
      )

    assert dur.value == 1000.0

    by_script =
      rule!(c, :env, %{
        "metric" => "script.errors",
        "op" => ">=",
        "threshold" => 1,
        "group_by" => ["script"]
      })

    [errs] = fires_and_resolves(c, by_script)
    # error, timeout and killed count as errors; circuit_open does not
    assert %{labels: %{"script" => "checkout-v2"}, value: 2.0} = errs

    [rate] =
      fires_and_resolves(
        c,
        rule!(c, :env, %{
          "metric" => "script.error_rate",
          "op" => ">",
          "threshold" => 10,
          "group_by" => ["script"]
        })
      )

    assert %{labels: %{"script" => "checkout-v2"}, value: 50.0} = rate

    [_] =
      fires_and_resolves(
        c,
        rule!(c, :env, %{"metric" => "script.timeouts", "op" => ">", "threshold" => 0})
      )

    [_] =
      fires_and_resolves(
        c,
        rule!(c, :env, %{
          "metric" => "script.circuit_open",
          "op" => ">",
          "threshold" => 0,
          "filters" => %{"hook" => "crash.*"}
        })
      )

    # a filter that matches no script reads as no data, and counts as zero
    nodata =
      rule!(c, :env, %{
        "metric" => "script.duration",
        "op" => ">",
        "threshold" => 0,
        "filters" => %{"script" => "nope-*"},
        "no_data" => "alert"
      })

    eval(c, nodata, c.now)
    assert [%{state: :firing, value: nil, summary: "no data"}] = incidents(nodata)

    zero =
      rule!(c, :env, %{
        "metric" => "script.errors",
        "op" => ">=",
        "threshold" => 0,
        "filters" => %{"script" => "nope-*"}
      })

    eval(c, zero, c.now)
    assert [%{state: :firing, value: +0.0}] = incidents(zero)
    # an empty window is no data on every backend (ClickHouse answers 0 for max without HAVING)
    empty =
      rule!(c, :env, %{
        "metric" => "ai.latency",
        "aggregation" => "max",
        "op" => ">=",
        "threshold" => 0,
        "no_data" => "keep"
      })

    eval(c, empty, c.now)
    assert incidents(empty) == []
  end

  test "project rules split by environment", %{fx: fx} = c do
    invocations(fx, c, c.env, "welcome", [{"error", 1}])
    invocations(fx, c, c.staging, "welcome", [{"error", 1}, {"error", 1}])

    incs =
      fires_and_resolves(
        c,
        rule!(c, :project, %{"metric" => "script.errors", "op" => ">", "threshold" => 0})
      )

    assert incs |> Enum.map(& &1.labels["env"]) |> Enum.sort() == Enum.sort([c.env, c.staging])
    assert Enum.all?(incs, &(&1.env_id == &1.labels["env"]))
  end

  test "AI metrics: error rate, latency and time to first token, spend", %{fx: fx} = c do
    ai(fx, c, [
      {"ok", 800, 100, 2_000_000},
      {"error", 3_000, 900, 0},
      {"ok", 1_200, 200, 1_500_000},
      {"ok", 900, 150, 500_000}
    ])

    [rate] =
      fires_and_resolves(
        c,
        rule!(c, :env, %{
          "metric" => "ai.error_rate",
          "op" => ">",
          "threshold" => 5,
          "group_by" => ["model"]
        })
      )

    assert %{labels: %{"model" => "gpt-5"}, value: 25.0} = rate

    [lat] =
      fires_and_resolves(
        c,
        rule!(c, :env, %{
          "metric" => "ai.latency",
          "aggregation" => "max",
          "op" => ">",
          "threshold" => 2000
        })
      )

    assert lat.value == 3000.0

    [ttft] =
      fires_and_resolves(
        c,
        rule!(c, :env, %{
          "metric" => "ai.latency",
          "aggregation" => "max",
          "op" => ">",
          "threshold" => 500,
          "filters" => %{"measure" => "ttft", "alias" => "fast"}
        })
      )

    assert ttft.value == 900.0

    [spend] =
      fires_and_resolves(
        c,
        rule!(c, :env, %{
          "metric" => "ai.spend",
          "op" => ">",
          "threshold" => 3,
          "filters" => %{"provider" => "open*"}
        })
      )

    assert spend.value == 4.0
  end

  test "custom events: count, property aggregates, unique users and absence", %{fx: fx} = c do
    ts = c |> at(-60) |> Calendar.strftime("%Y-%m-%d %H:%M:%S")
    env = uuid(c.env)

    F.events(fx, [
      {"e1", 1, "purchase", ts, [env: env, props: %{"amount" => 10, "plan" => "pro"}]},
      {"e2", 1, "purchase", ts, [env: env, props: %{"amount" => 20, "plan" => "pro"}]},
      {"e3", 2, "purchase", ts, [env: env, props: %{"amount" => 30, "plan" => "free"}]},
      {"e4", 3, "page", ts, [env: env, props: %{"amount" => 99}]}
    ])

    ev = fn attrs -> rule!(c, :env, Map.put(attrs, "metric", "event.custom")) end

    [count] =
      fires_and_resolves(
        c,
        ev.(%{"filters" => %{"event" => "purch*"}, "op" => ">=", "threshold" => 3})
      )

    assert count.value == 3.0

    [sum] =
      fires_and_resolves(
        c,
        ev.(%{
          "aggregation" => "sum",
          "filters" => %{"event" => "purchase", "property" => "amount", "prop.plan" => "pro"},
          "op" => ">",
          "threshold" => 25
        })
      )

    assert sum.value == 30.0

    [max] =
      fires_and_resolves(
        c,
        ev.(%{
          "aggregation" => "max",
          "filters" => %{"event" => "purchase", "property" => "amount"},
          "op" => ">",
          "threshold" => 25,
          "group_by" => ["event"]
        })
      )

    assert %{labels: %{"event" => "purchase"}, value: 30.0} = max

    [users] =
      fires_and_resolves(
        c,
        ev.(%{
          "aggregation" => "unique_users",
          "filters" => %{"event" => "purchase"},
          "op" => ">=",
          "threshold" => 2
        })
      )

    assert users.value == 2.0

    # absence: op < 1 by default; no signup in the window fires, one arriving resolves it
    absent = ev.(%{"aggregation" => "absence", "filters" => %{"event" => "signup"}})
    assert absent.op == "<" and absent.threshold == 1.0
    eval(c, absent, c.now)
    assert [%{state: :firing, value: +0.0}] = incidents(absent)

    F.events(fx, [
      {"e5", 4, "signup", c |> at(-30) |> Calendar.strftime("%Y-%m-%d %H:%M:%S"), [env: env]}
    ])

    eval(c, absent, c.now)
    assert [%{state: :resolved}] = incidents(absent)

    # purchases arrived: no absence now, then an hour without any fires
    quiet = ev.(%{"aggregation" => "absence", "filters" => %{"event" => "purchase"}})
    eval(c, quiet, c.now)
    assert incidents(quiet) == []
    eval(c, quiet, at(c, 3600))
    assert [%{state: :firing}] = incidents(quiet)

    target = %{org_id: c.org, project_id: c.project, env_id: c.env}

    assert {:error, %{message: "event.custom needs filter event" <> _}} =
             AlertRules.create_rule(
               target,
               %{"name" => "x", "metric" => "event.custom", "op" => ">", "threshold" => 1},
               "test"
             )

    assert {:error, %{message: "sum needs filter property" <> _}} =
             AlertRules.create_rule(
               target,
               %{
                 "name" => "x",
                 "metric" => "event.custom",
                 "aggregation" => "sum",
                 "filters" => %{"event" => "purchase"},
                 "op" => ">",
                 "threshold" => 1
               },
               "test"
             )

    assert {:error, %{message: "invalid property name"}} =
             AlertRules.create_rule(
               target,
               %{
                 "name" => "x",
                 "metric" => "event.custom",
                 "filters" => %{"event" => "purchase", "prop.a`b" => "x"},
                 "op" => ">",
                 "threshold" => 1
               },
               "test"
             )
  end

  test "ingest warnings by code; the preview shows the groups and earlier windows",
       %{fx: fx} = c do
    F.insert(fx, "ingest_warnings", ~w(env_id ts code event count), [
      [uuid(c.env), at(c, -60), "property_too_long", "signup", 7],
      [uuid(c.env), at(c, -60), "clock_skew", "", 1]
    ])

    [w] =
      fires_and_resolves(
        c,
        rule!(c, :env, %{
          "metric" => "ingest.warnings",
          "op" => ">",
          "threshold" => 5,
          "group_by" => ["code"]
        })
      )

    assert %{labels: %{"code" => "property_too_long"}, value: 7.0} = w

    target = %{org_id: c.org, project_id: c.project, env_id: c.env}

    assert {:ok, %{aggregation: "sum", groups: groups, series: series}} =
             AlertRules.test_rule(
               target,
               %{
                 "name" => "p",
                 "metric" => "ingest.warnings",
                 "op" => ">",
                 "threshold" => 5,
                 "group_by" => ["code"]
               },
               c.opts ++ [now: c.now, points: 2]
             )

    assert Enum.sort_by(groups, & &1.value) == [
             %{labels: %{"code" => "clock_skew"}, value: 1.0, condition: false, state: "ok"},
             %{
               labels: %{"code" => "property_too_long"},
               value: 7.0,
               condition: true,
               state: "firing"
             }
           ]

    assert [%{groups: []}, %{groups: []}, %{groups: [_, _]}] = series
  end
end
