defmodule Ket.Insights.TrendsTest do
  # Executes compiled trends on ClickHouse (a fresh, uniquely named database migrated with the real
  # migrations, read through a `readonly = 2` pool) and checks the numbers.
  use Ket.AnalyticsCase

  alias Ket.Insights
  alias Ket.QueryFixture, as: F

  @cohort "00000000-0000-0000-0000-00000000c0c0"
  @now ~U[2026-04-10 12:00:00Z]

  setup_all do
    fx = F.setup_db()
    on_exit(fn -> F.drop(fx) end)

    F.events(fx, [
      # time windows: Europe/Rome is UTC+1, switching to UTC+2 on 2026-03-29 (02:00 -> 03:00)
      {"a1", 1, "view", "2026-03-01 23:30:00", []},
      # Float64 overflow: each day is finite, their total is not
      {"h1", 90, "huge", "2026-03-10 10:00:00", props: %{x: 1.0e308}},
      {"h2", 90, "huge", "2026-03-11 10:00:00", props: %{x: 1.0e308}},
      {"a2", 2, "view", "2026-02-28 23:30:00", []},
      {"a3", 1, "view", "2025-12-31 23:30:00", []},
      {"a4", 1, "view", "2026-03-28 23:30:00", []},
      {"a5", 2, "view", "2026-03-29 21:30:00", []},
      {"a6", 2, "view", "2026-03-29 22:30:00", []},
      # DST ends 2026-10-25 (03:00 -> 02:00): that Rome day has 25 hours
      {"f1", 1, "fall", "2026-10-24 22:30:00", []},
      {"f2", 1, "fall", "2026-10-25 22:30:00", []},
      {"f3", 2, "fall", "2026-10-25 23:30:00", []},
      # minutes
      {"m1", 1, "min", "2026-04-10 11:58:30", []},
      {"m2", 2, "min", "2026-04-10 11:59:10", []},
      # math, filters, breakdowns
      {"b1", 1, "buy", "2026-03-10 10:00:00",
       props: %{amount: 10, plan: "pro", at: "2026-03-05T00:00:00Z"}, session: 1, os: "mac"},
      {"b2", 1, "buy", "2026-03-10 11:00:00",
       props: %{amount: 20, plan: "pro", at: "2026-04-05T10:00:00Z"}, session: 1, os: "mac"},
      {"b3", 2, "buy", "2026-03-10 12:00:00",
       props: %{amount: 30, plan: "free"}, session: 2, os: "win"},
      {"b4", 3, "buy", "2026-03-11 10:00:00",
       props: %{amount: 40, plan: "pro"}, session: 3, os: "mac", group0: "acme"},
      {"b5", 4, "buy", "2026-03-11 11:00:00", props: %{amount: "abc"}},
      {"b6", 1, "buy", "2026-03-11 12:00:00", props: %{amount: 1000, plan: "pro"}, bot: 1},
      {"b7", 1, "buy", "2026-03-10 10:00:00",
       props: %{amount: 999, plan: "pro"}, env: F.other_env()},
      {"b8", 1, "buy", "2026-03-12 10:00:00", props: %{"a.b" => 7, "flag" => true}},
      # merge test, own users
      {"g1", 5, "m", "2026-03-20 10:00:00", []},
      {"g2", 6, "m", "2026-03-20 11:00:00", []},
      {"g3", 5, "m", "2026-03-21 10:00:00", []}
    ])

    F.user_props(fx, [
      {1, "country", ~s("IT"), "string", 1},
      {2, "country", ~s("DE"), "string", 1},
      {3, "country", ~s("IT"), "string", 1}
    ])

    for u <- [2, 4] do
      F.exec!(fx, """
      INSERT INTO #{fx.db}.cohort_members (env_id, cohort_id, user_id, version, is_deleted)
      SELECT toUUID('#{F.env()}'), toUUID('#{@cohort}'), toUUID('#{F.uuid(u)}'), 1, 0
      """)
    end

    fx
  end

  defp trend,
    do: %{
      "kind" => "trends",
      "date_range" => %{
        "from" => "2026-03-09",
        "to" => "2026-03-13",
        "timezone" => "Europe/Rome"
      },
      "interval" => "day",
      "series" => [%{"event" => "buy"}]
    }

  defp run(fx, over, opts \\ []) do
    ast = Map.merge(trend(), over)

    opts =
      [env_id: F.env(), database: fx.db, canon_fn: fx.canon, conn: fx.r, now: @now, prefer: :raw] ++
        opts

    ast |> Insights.run(opts) |> parity(ast)
  end

  defp run!(fx, over, opts \\ []) do
    {:ok, r} = run(fx, over, opts)
    r
  end

  # %{"2026-03-10" => 3, ...} for the series at `i` (and breakdown value `bd`)
  defp days(r, i \\ 0, bd \\ nil) do
    s = Enum.find(r.series, &(&1.series == i and &1.breakdown == bd))
    Map.new(s.data, &{String.slice(&1.bucket, 0, 10), &1.value})
  end

  defp nonzero(m), do: m |> Enum.reject(fn {_, v} -> v in [0, nil] end) |> Map.new()

  defp total_of(fx, filters, extra \\ %{}) do
    r = run!(fx, Map.merge(%{"series" => [%{"event" => "buy", "filters" => filters}]}, extra))
    hd(r.series).total
  end

  describe "window units (01 §4.9) in Europe/Rome" do
    test "day buckets are local midnights; the DST day has 23 hours but one bucket", fx do
      r =
        run!(fx, %{
          "date_range" => %{
            "from" => "2026-03-27",
            "to" => "2026-03-31",
            "timezone" => "Europe/Rome"
          },
          "series" => [%{"event" => "view"}]
        })

      assert nonzero(days(r)) == %{"2026-03-29" => 2, "2026-03-30" => 1}

      assert Map.keys(days(r)) |> Enum.sort() ==
               ~w(2026-03-27 2026-03-28 2026-03-29 2026-03-30 2026-03-31)

      offsets = Enum.map(hd(r.series).data, &String.slice(&1.bucket, 19, 6))
      assert offsets == ~w(+01:00 +01:00 +01:00 +02:00 +02:00)

      assert hd(r.series).data
             |> Enum.map(& &1.ts)
             |> Enum.chunk_every(2, 1, :discard)
             |> Enum.map(fn [a, b] -> b - a end) ==
               [86_400, 86_400, 82_800, 86_400]
    end

    test "the 25 hour day at the end of DST", fx do
      r =
        run!(
          fx,
          %{
            "date_range" => %{
              "from" => "2026-10-24",
              "to" => "2026-10-26",
              "timezone" => "Europe/Rome"
            },
            "series" => [%{"event" => "fall"}]
          },
          now: ~U[2026-11-05 12:00:00Z]
        )

      assert nonzero(days(r)) == %{"2026-10-25" => 2, "2026-10-26" => 1}

      assert hd(r.series).data
             |> Enum.map(& &1.ts)
             |> Enum.chunk_every(2, 1, :discard)
             |> Enum.map(fn [a, b] -> b - a end) ==
               [86_400, 90_000]
    end

    test "week starts Monday in the project timezone", fx do
      r =
        run!(fx, %{
          "interval" => "week",
          "date_range" => %{
            "from" => "2025-12-29",
            "to" => "2026-04-05",
            "timezone" => "Europe/Rome"
          },
          "series" => [%{"event" => "view"}]
        })

      d = days(r)
      assert Enum.all?(Map.keys(d), &(Date.day_of_week(Date.from_iso8601!(&1)) == 1))

      # a2 = Sunday 2026-03-01 00:30 Rome (Saturday 23:30 UTC) is in the week of Feb 23;
      # a1 = Monday 2026-03-02 00:30 Rome (Sunday 23:30 UTC) starts the week of Mar 2
      assert nonzero(d) == %{
               "2025-12-29" => 1,
               "2026-02-23" => 1,
               "2026-03-02" => 1,
               "2026-03-23" => 2,
               "2026-03-30" => 1
             }

      assert map_size(d) == 14
    end

    test "month and year", fx do
      range = %{"from" => "2025-12-29", "to" => "2026-04-05", "timezone" => "Europe/Rome"}

      m =
        run!(fx, %{
          "interval" => "month",
          "date_range" => range,
          "series" => [%{"event" => "view"}]
        })

      # a2 (Mar 1 00:30 Rome) is March in Rome but February in UTC; a3 (Jan 1 00:30 Rome) is January
      assert days(m) == %{
               "2025-12-01" => 0,
               "2026-01-01" => 1,
               "2026-02-01" => 0,
               "2026-03-01" => 5,
               "2026-04-01" => 0
             }

      y =
        run!(fx, %{
          "interval" => "year",
          "date_range" => range,
          "series" => [%{"event" => "view"}]
        })

      assert days(y) == %{"2025-01-01" => 0, "2026-01-01" => 6}
    end

    test "week/month/year differ from UTC bucketing for the same data", fx do
      utc = %{"from" => "2026-01-01", "to" => "2026-03-31", "timezone" => "UTC"}

      r =
        run!(fx, %{"interval" => "month", "date_range" => utc, "series" => [%{"event" => "view"}]})

      # in UTC a2 (Feb 28 23:30) is February and a3 (Dec 31 23:30) is outside the range
      assert days(r) == %{"2026-01-01" => 0, "2026-02-01" => 1, "2026-03-01" => 4}
    end

    test "hour buckets are epoch-aligned and the DST day has 23 of them", fx do
      r =
        run!(fx, %{
          "interval" => "hour",
          "date_range" => %{
            "from" => "2026-03-29",
            "to" => "2026-03-29",
            "timezone" => "Europe/Rome"
          },
          "series" => [%{"event" => "view"}]
        })

      data = hd(r.series).data
      assert length(data) == 23
      assert Enum.all?(data, &(rem(&1.ts, 3600) == 0))
      # a4 (Mar 28 23:30Z) and a5 (Mar 29 21:30Z); a6 (22:30Z) is already Mar 30 in Rome
      assert data |> Enum.filter(&(&1.value > 0)) |> Enum.map(&{&1.ts, &1.value}) ==
               [{1_774_738_800, 1}, {1_774_818_000, 1}]
    end

    test "minute buckets for ranges up to 24 h; relative ranges", fx do
      r =
        run!(fx, %{
          "interval" => "minute",
          "date_range" => %{"from" => "-5m", "timezone" => "Europe/Rome"},
          "series" => [%{"event" => "min"}]
        })

      d = hd(r.series).data

      assert Enum.map(d, &String.slice(&1.bucket, 11, 5)) ==
               ~w(13:55 13:56 13:57 13:58 13:59 14:00)

      assert Enum.map(d, & &1.value) == [0, 0, 0, 1, 1, 0]
    end

    test "relative ranges: -2d with interval day ends with today's partial bucket", fx do
      r =
        run!(fx, %{"date_range" => %{"from" => "-2d"}, "series" => [%{"event" => "view"}]},
          timezone: "Europe/Rome"
        )

      assert Map.keys(days(r)) == ~w(2026-04-08 2026-04-09 2026-04-10)
    end
  end

  describe "math" do
    test "total, unique users, unique sessions, per user average (bots and other envs excluded)",
         fx do
      r =
        run!(fx, %{
          "series" => [
            %{"event" => "buy", "math" => "total"},
            %{"event" => "buy", "math" => "unique_users"},
            %{"event" => "buy", "math" => "unique_sessions"},
            %{"event" => "buy", "math" => "per_user_avg"}
          ]
        })

      assert nonzero(days(r, 0)) == %{"2026-03-10" => 3, "2026-03-11" => 2, "2026-03-12" => 1}
      assert nonzero(days(r, 1)) == %{"2026-03-10" => 2, "2026-03-11" => 2, "2026-03-12" => 1}
      assert nonzero(days(r, 2)) == %{"2026-03-10" => 2, "2026-03-11" => 1}

      assert nonzero(days(r, 3)) == %{
               "2026-03-10" => 1.5,
               "2026-03-11" => 1.0,
               "2026-03-12" => 1.0
             }

      assert days(r, 3)["2026-03-09"] == nil
      assert hd(r.series).total == 6
    end

    test "exclude_bots false counts them", fx do
      r = run!(fx, %{"exclude_bots" => false})
      assert days(r)["2026-03-11"] == 3
    end

    test "numeric property aggregates skip missing and non-numeric values", fx do
      series =
        for m <- ~w(sum avg min max median p90 p95 p99),
            do: %{"event" => "buy", "math" => m, "prop" => "amount"}

      r = run!(fx, %{"series" => series})
      at = fn i, day -> days(r, i)[day] end

      assert at.(0, "2026-03-10") == 60.0
      assert at.(1, "2026-03-10") == 20.0
      assert at.(2, "2026-03-10") == 10.0
      assert at.(3, "2026-03-10") == 30.0
      assert at.(4, "2026-03-10") == 20.0
      # percentiles interpolate: p90 of 10, 20, 30 is 28
      assert at.(5, "2026-03-10") == 28.0
      assert at.(6, "2026-03-10") == 29.0
      assert_in_delta at.(7, "2026-03-10"), 29.8, 1.0e-9
      # Mar 11: only b4 has a numeric amount (b5 is "abc", the bot is excluded)
      assert at.(0, "2026-03-11") == 40.0
      assert at.(1, "2026-03-11") == 40.0
      # Mar 12: no amount at all; a property aggregate is nil, not 0
      assert at.(0, "2026-03-12") == nil
      assert at.(3, "2026-03-09") == nil
      assert hd(r.series).total == 100.0
      assert Enum.at(r.series, 1).total == nil
    end

    test "dau, wau and mau are unique users over the trailing 1, 7 and 30 days", fx do
      r =
        run!(fx, %{
          "series" => [
            %{"event" => "buy", "math" => "dau"},
            %{"event" => "buy", "math" => "wau"},
            %{"event" => "buy", "math" => "mau"}
          ]
        })

      assert nonzero(days(r, 0)) == %{"2026-03-10" => 2, "2026-03-11" => 2, "2026-03-12" => 1}

      assert days(r, 1) == %{
               "2026-03-09" => 0,
               "2026-03-10" => 2,
               "2026-03-11" => 4,
               "2026-03-12" => 4,
               "2026-03-13" => 4
             }

      assert days(r, 2) == %{
               "2026-03-09" => 0,
               "2026-03-10" => 2,
               "2026-03-11" => 4,
               "2026-03-12" => 4,
               "2026-03-13" => 4
             }

      # the window slides: 7 days after the last purchase the weekly count drops to 0, the monthly one does not
      r2 =
        run!(fx, %{
          "date_range" => %{
            "from" => "2026-03-17",
            "to" => "2026-03-20",
            "timezone" => "Europe/Rome"
          },
          "series" => [%{"event" => "buy", "math" => "wau"}, %{"event" => "buy", "math" => "mau"}]
        })

      assert days(r2, 0) == %{
               "2026-03-17" => 3,
               "2026-03-18" => 1,
               "2026-03-19" => 0,
               "2026-03-20" => 0
             }

      assert days(r2, 1)["2026-03-20"] == 4
    end

    test "unique users count merged users once (ket_canon)", fx do
      q = %{
        "interval" => "month",
        "date_range" => %{
          "from" => "2026-03-01",
          "to" => "2026-03-31",
          "timezone" => "Europe/Rome"
        },
        "series" => [%{"event" => "m", "math" => "unique_users"}]
      }

      assert days(run!(fx, q)) == %{"2026-03-01" => 2}
      F.merge(fx, 6, 5)
      assert days(run!(fx, q)) == %{"2026-03-01" => 1}
    end
  end

  describe "filters" do
    test "event property operators", fx do
      f = fn prop, op, value ->
        total_of(fx, [%{"scope" => "event", "prop" => prop, "op" => op, "value" => value}])
      end

      assert f.("plan", "eq", "pro") == 3
      assert f.("plan", "neq", "pro") == 3
      assert f.("plan", "in", ["free", "nope"]) == 1
      assert f.("plan", "nin", ["pro"]) == 3
      assert f.("plan", "contains", "RO") == 3
      assert f.("plan", "not_contains", "ro") == 3
      assert f.("plan", "regex", "^p") == 3
      assert f.("plan", "is_set", nil) == 4
      assert f.("plan", "is_not_set", nil) == 2
      assert f.("amount", "gt", 15) == 3
      assert f.("amount", "gte", 20) == 3
      assert f.("amount", "lt", 20) == 1
      assert f.("amount", "lte", 20) == 2
      assert f.("amount", "between", [20, 30]) == 2
      assert f.("amount", "eq", 30) == 1
      assert f.("at", "before", "2026-04-01") == 1
      assert f.("at", "after", "2026-04-01T00:00:00Z") == 1
    end

    test "promoted columns, dotted keys and booleans", fx do
      f = fn prop, op, value ->
        total_of(fx, [%{"scope" => "event", "prop" => prop, "op" => op, "value" => value}])
      end

      assert f.("$os", "eq", "mac") == 3
      assert f.("os", "eq", "win") == 1
      assert f.("a.b", "eq", 7) == 1
      assert f.("flag", "eq", true) == 1

      assert total_of(fx, [%{"scope" => "group", "prop" => "0", "op" => "eq", "value" => "acme"}]) ==
               1
    end

    test "user properties (merged by ket_canon), cohorts, and series plus global filters combine",
         fx do
      u = fn op, value ->
        total_of(fx, [%{"scope" => "user", "prop" => "country", "op" => op, "value" => value}])
      end

      assert u.("in", ["IT"]) == 4
      assert u.("eq", "DE") == 1
      assert u.("neq", "IT") == 2
      assert u.("is_not_set", nil) == 1
      assert u.("is_set", nil) == 5

      coh = fn op -> total_of(fx, [%{"scope" => "cohort", "op" => op, "value" => @cohort}]) end
      assert coh.("in") == 2
      assert coh.("nin") == 4

      both =
        run!(fx, %{
          "series" => [
            %{
              "event" => "buy",
              "filters" => [
                %{"scope" => "event", "prop" => "plan", "op" => "eq", "value" => "pro"}
              ]
            }
          ],
          "filters" => [%{"scope" => "user", "prop" => "country", "op" => "eq", "value" => "IT"}]
        })

      assert hd(both.series).total == 3
    end

    test "test accounts are excluded through the env's test-account filters", fx do
      test_filter = %Ket.Query.Ast.Filter{scope: "user", prop: "country", op: "eq", value: "DE"}
      r = run!(fx, %{}, test_account_filters: [test_filter])
      assert days(r)["2026-03-10"] == 2
      r = run!(fx, %{"exclude_test_accounts" => false}, test_account_filters: [test_filter])
      assert days(r)["2026-03-10"] == 3
    end
  end

  describe "breakdowns" do
    test "by event property, with $none and a limit that folds the rest into $other", fx do
      r = run!(fx, %{"breakdown" => %{"scope" => "event", "prop" => "plan"}})

      assert Enum.map(r.series, &{&1.breakdown, &1.total}) == [
               {"pro", 3},
               {"$none", 2},
               {"free", 1}
             ]

      assert nonzero(days(r, 0, "pro")) == %{"2026-03-10" => 2, "2026-03-11" => 1}
      # every bucket exists for every value
      assert map_size(days(r, 0, "free")) == 5

      r = run!(fx, %{"breakdown" => %{"scope" => "event", "prop" => "plan", "limit" => 2}})

      assert Enum.map(r.series, &{&1.breakdown, &1.total}) == [
               {"pro", 3},
               {"$none", 2},
               {"$other", 1}
             ]
    end

    test "by user property and promoted column", fx do
      r = run!(fx, %{"breakdown" => %{"scope" => "user", "prop" => "country"}})
      assert Enum.map(r.series, &{&1.breakdown, &1.total}) == [{"IT", 4}, {"$none", 1}, {"DE", 1}]

      r = run!(fx, %{"breakdown" => %{"scope" => "event", "prop" => "$os"}})

      assert Enum.map(r.series, &{&1.breakdown, &1.total}) == [
               {"mac", 3},
               {"$none", 2},
               {"win", 1}
             ]
    end

    test "unique users per breakdown value", fx do
      r =
        run!(fx, %{
          "series" => [%{"event" => "buy", "math" => "unique_users"}],
          "breakdown" => %{"scope" => "event", "prop" => "plan"}
        })

      assert nonzero(days(r, 0, "pro")) == %{"2026-03-10" => 1, "2026-03-11" => 1}
    end
  end

  describe "compare and formulas" do
    test "previous period has the same length and ends where the current one starts", fx do
      r =
        run!(fx, %{
          "compare" => "previous_period",
          "date_range" => %{
            "from" => "2026-03-10",
            "to" => "2026-03-12",
            "timezone" => "Europe/Rome"
          }
        })

      assert Map.keys(days(r)) == ~w(2026-03-10 2026-03-11 2026-03-12)
      [prev] = r.compare

      assert Enum.map(prev.data, &String.slice(&1.bucket, 0, 10)) ==
               ~w(2026-03-07 2026-03-08 2026-03-09)

      assert Enum.map(prev.data, & &1.value) == [0, 0, 0]

      r =
        run!(fx, %{
          "compare" => "previous_period",
          "date_range" => %{
            "from" => "2026-03-11",
            "to" => "2026-03-13",
            "timezone" => "Europe/Rome"
          }
        })

      [prev] = r.compare

      assert Enum.map(prev.data, &{String.slice(&1.bucket, 0, 10), &1.value}) == [
               {"2026-03-08", 0},
               {"2026-03-09", 0},
               {"2026-03-10", 3}
             ]
    end

    test "formula over series, per bucket; division by zero is nil", fx do
      r =
        run!(fx, %{
          "series" => [
            %{"event" => "buy", "math" => "total"},
            %{"event" => "buy", "math" => "unique_users"}
          ],
          "formula" => "A / B"
        })

      [f] = r.formula
      assert f.label == "A / B"
      by = Map.new(f.data, &{String.slice(&1.bucket, 0, 10), &1.value})
      assert by["2026-03-10"] == 1.5
      assert by["2026-03-12"] == 1.0
      assert by["2026-03-09"] == nil
    end
  end

  describe "sampling" do
    test "explicit sampling reads SAMPLE and scales total and sum", fx do
      {:ok, [c]} =
        Ket.Query.compile(
          %{
            "kind" => "trends",
            "date_range" => %{"from" => "-3d"},
            "sampling" => 0.5,
            "series" => [%{"event" => "buy"}]
          },
          env_id: F.env(),
          database: fx.db,
          canon_fn: fx.canon,
          now: @now
        )

      # the sampled users differ per backend (another hash), so no result parity here
      assert c.sql =~
               if(fx.backend == :duckdb,
                 do: "hash(distinct_id) % 10000 < 5000",
                 else: "events SAMPLE 0.5"
               )

      assert c.sql =~ "* 2.0"

      {:ok, r} =
        Insights.run(Map.merge(trend(), %{"sampling" => 0.5}),
          env_id: F.env(),
          database: fx.db,
          canon_fn: fx.canon,
          conn: fx.r,
          now: @now,
          prefer: :raw
        )

      assert r.meta.sampled == 0.5
      assert hd(r.series).total in 0..20
    end
  end

  describe "planner" do
    test "rollup and raw agree, in UTC and in whole-hour timezones; others stay raw", fx do
      for tz <- ["UTC", "Europe/Rome"], math <- ~w(total dau) do
        q = %{
          "interval" => "day",
          "date_range" => %{"from" => "2025-12-29", "to" => "2026-04-05", "timezone" => tz},
          "series" => [%{"event" => "view", "math" => math}]
        }

        rollup = run!(fx, q, prefer: nil)
        raw = run!(fx, q)
        assert rollup.meta.plans == [:rollup] and rollup.meta.rollup == "event_hourly"
        assert raw.meta.plans == [:raw]
        assert rollup.series == raw.series
      end

      q = %{
        "date_range" => %{
          "from" => "2026-03-01",
          "to" => "2026-03-31",
          "timezone" => "Asia/Kolkata"
        },
        "series" => [%{"event" => "view"}]
      }

      assert run!(fx, q, prefer: nil).meta.plans == [:raw]
    end
  end

  test "a total past the Float64 range is nil, not a crash", fx do
    r = run!(fx, %{"series" => [%{"event" => "huge", "math" => "sum", "prop" => "x"}]})
    assert days(r)["2026-03-10"] == 1.0e308
    assert hd(r.series).total == nil

    q = %{
      "series" => [%{"event" => "huge", "math" => "sum", "prop" => "x"}],
      "formula" => "A * 10"
    }

    assert Enum.all?(hd(run!(fx, q).formula).data, &(&1.value == nil))
  end

  describe "tenant safety" do
    test "another env's rows never leak, in any scope", fx do
      r = run!(fx, %{"series" => [%{"event" => "buy", "math" => "sum", "prop" => "amount"}]})
      assert days(r)["2026-03-10"] == 60.0

      {:ok, other} =
        Insights.run(
          %{
            "kind" => "trends",
            "date_range" => %{"from" => "2026-03-09", "to" => "2026-03-13", "timezone" => "UTC"},
            "series" => [%{"event" => "buy"}]
          },
          env_id: F.other_env(),
          database: fx.db,
          canon_fn: fx.canon,
          conn: fx.r,
          now: @now
        )

      assert hd(other.series).total == 1

      {:ok, none} =
        Insights.run(
          %{
            "kind" => "trends",
            "date_range" => %{"from" => "2026-03-09", "to" => "2026-03-13", "timezone" => "UTC"},
            "series" => [
              %{
                "event" => "buy",
                "filters" => [
                  %{"scope" => "user", "prop" => "country", "op" => "eq", "value" => "IT"}
                ]
              }
            ]
          },
          env_id: F.other_env(),
          database: fx.db,
          canon_fn: fx.canon,
          conn: fx.r,
          now: @now
        )

      assert hd(none.series).total == 0
    end

    test "injection attempts in names and values are inert", fx do
      evil = "x'); DROP TABLE #{fx.db}.events; --"

      r =
        run!(fx, %{
          "series" => [
            %{
              "event" => evil,
              "filters" => [
                %{"scope" => "event", "prop" => "plan", "op" => "eq", "value" => evil}
              ]
            }
          ]
        })

      assert hd(r.series).total == 0

      # the same string as a property VALUE matches nothing and breaks nothing
      assert total_of(fx, [
               %{
                 "scope" => "event",
                 "prop" => "plan",
                 "op" => "in",
                 "value" => [evil, "`", "\\", "%2E"]
               }
             ]) == 0

      assert total_of(fx, [%{"scope" => "user", "prop" => evil, "op" => "eq", "value" => evil}]) ==
               0

      assert total_of(fx, [
               %{"scope" => "event", "prop" => "plan", "op" => "contains", "value" => "%_\\"}
             ]) == 0

      assert total_of(fx, [
               %{"scope" => "event", "prop" => "plan", "op" => "eq", "value" => "pro"}
             ]) == 3

      # a hostile property NAME is rejected before it reaches ClickHouse
      assert {:error, %Ket.Error{code: :invalid_input}} =
               run(fx, %{
                 "series" => [
                   %{
                     "event" => "buy",
                     "filters" => [
                       %{"scope" => "event", "prop" => "a`) OR 1=1 --", "op" => "is_set"}
                     ]
                   }
                 ]
               })

      # the events table is still there
      assert %{rows: [[n]]} = F.exec!(fx, "SELECT count() FROM #{fx.db}.events")
      assert n > 20
    end

    test "an unknown timezone is an input error", fx do
      assert {:error, %Ket.Error{code: :invalid_input}} =
               run(fx, %{"date_range" => %{"from" => "-3d", "timezone" => "Mars/Olympus"}},
                 prefer: nil
               )

      assert {:error, %Ket.Error{code: :invalid_input}} =
               run(fx, %{"date_range" => %{"from" => "-3d", "timezone" => "Mars/Olympus"}})
    end

    test "an invalid regular expression is an input error, not a crash", fx do
      assert {:error, %Ket.Error{code: :invalid_input}} =
               run(fx, %{
                 "series" => [
                   %{
                     "event" => "buy",
                     "filters" => [
                       %{
                         "scope" => "event",
                         "prop" => "plan",
                         "op" => "regex",
                         "value" => "(unclosed"
                       }
                     ]
                   }
                 ]
               })
    end
  end

  describe "execution limits (02 §10.5)" do
    test "the read pool is readonly: a write through it fails and is reported as a query failure",
         fx do
      c = %Ket.Query.Compiled{
        kind: :trends,
        sql:
          "INSERT INTO #{fx.db}.cohort_members VALUES (generateUUIDv4(), generateUUIDv4(), generateUUIDv4(), 1, 0)",
        params: %{},
        settings: [readonly: 2]
      }

      assert {:error, %Ket.Error{code: :query_failed, status: 502}} =
               Ket.Query.execute(c, conn: fx.r)

      assert %{rows: [[0]]} =
               F.exec!(
                 fx,
                 "SELECT count() FROM #{fx.db}.cohort_members WHERE cohort_id != toUUID('#{@cohort}')"
               )
    end

    test "max_execution_time", fx do
      c = %Ket.Query.Compiled{
        kind: :trends,
        # DuckDB: a cross join of a few seconds (it has no sleep; the statement finishes in the background)
        sql:
          if(fx.backend == :duckdb,
            do: "SELECT sum(a.range * b.range) FROM range(40000) a, range(40000) b",
            else: "SELECT sum(sleepEachRow(0.05)) FROM numbers(200)"
          ),
        params: %{},
        settings: [max_execution_time: 1, max_block_size: 1]
      }

      assert {:error, %Ket.Error{code: :query_timeout, status: 504}} =
               Ket.Query.execute(c, conn: fx.r)
    end

    test "result rows and rows read", fx do
      c = %Ket.Query.Compiled{
        kind: :trends,
        sql: "SELECT number FROM numbers(100)",
        params: %{},
        settings: [max_result_rows: 10, result_overflow_mode: "throw"]
      }

      assert {:error, %Ket.Error{code: :query_limit, status: 422}} =
               Ket.Query.execute(c, conn: fx.r)

      # DuckDB has no rows-to-read limit (11 §4.4: max_range_days and the timeout cover it)
      if fx.backend == :clickhouse, do: rows_read(fx)
    end

    defp rows_read(fx) do
      c = %Ket.Query.Compiled{
        kind: :trends,
        sql: "SELECT count() FROM numbers(1000000) WHERE number % 3 = 0",
        params: %{},
        settings: [max_rows_to_read: 10]
      }

      assert {:error, %Ket.Error{code: :query_limit}} = Ket.Query.execute(c, conn: fx.r)
    end

    # DuckDB: one memory_limit per database (KET_DUCKDB_MEMORY_LIMIT), not per query
    test "memory limit", fx do
      if fx.backend == :clickhouse, do: memory_limit(fx)
    end

    defp memory_limit(fx) do
      c = %Ket.Query.Compiled{
        kind: :trends,
        sql: "SELECT length(groupArray(number)) FROM numbers(10000000)",
        params: %{},
        settings: [max_memory_usage: 10_000_000]
      }

      assert {:error, %Ket.Error{code: :query_limit}} = Ket.Query.execute(c, conn: fx.r)
    end

    test "compiled queries carry the settings and run under readonly = 2", fx do
      {:ok, [c]} =
        Ket.Query.compile(
          %{
            "kind" => "trends",
            "date_range" => %{"from" => "-3d"},
            "series" => [%{"event" => "buy"}]
          },
          env_id: F.env(),
          database: fx.db,
          canon_fn: fx.canon,
          now: @now,
          request_id: "req_x"
        )

      assert {:ok, %{meta: %{query_ms: _}}} =
               Ket.Query.execute(c,
                 conn: fx.r,
                 query_id: "a30-#{System.unique_integer([:positive])}"
               )

      # log_comment lands in ClickHouse's query_log; DuckDB keeps it in Ket telemetry only (11 §4.4)
      if fx.backend == :clickhouse, do: logged_comment(fx)
    end

    defp logged_comment(fx) do
      F.exec!(fx, "SYSTEM FLUSH LOGS")

      assert %{rows: [[comment]]} =
               F.exec!(
                 fx,
                 "SELECT log_comment FROM system.query_log WHERE type = 'QueryFinish' AND log_comment LIKE '%req_x%' ORDER BY event_time DESC LIMIT 1"
               )

      assert %{"env_id" => _, "request_id" => "req_x", "op" => "insights.query"} =
               Jason.decode!(comment)
    end
  end
end
