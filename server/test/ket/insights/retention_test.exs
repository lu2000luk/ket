defmodule Ket.Insights.RetentionTest do
  # Executes compiled retention on ClickHouse (own migrated database, `readonly = 2` read pool) and checks the
  # exact triangles. Europe/Rome is UTC+1, UTC+2 from 2026-03-29 02:00.
  use Ket.AnalyticsCase

  alias Ket.Insights
  alias Ket.QueryFixture, as: F

  @now ~U[2026-04-10 12:00:00Z]

  setup_all do
    fx = F.setup_db()
    on_exit(fn -> F.drop(fx) end)

    F.events(fx, [
      # day cohorts across the spring DST switch
      {"o1", 1, "open", "2026-03-27 10:00:00", []},
      {"o2", 1, "open", "2026-03-28 22:30:00", []},
      {"o3", 1, "open", "2026-03-29 22:30:00", []},
      {"o4", 2, "open", "2026-03-28 23:30:00", []},
      {"o5", 2, "open", "2026-03-29 21:30:00", []},
      {"o6", 2, "open", "2026-03-30 10:00:00", []},
      {"o7", 3, "open", "2026-03-20 10:00:00", []},
      {"o8", 3, "open", "2026-03-28 10:00:00", []},
      {"o9", 3, "open", "2026-03-29 10:00:00", []},
      {"ob", 4, "open", "2026-03-27 10:00:00", bot: 1},
      {"oe", 10, "open", "2026-03-28 10:00:00", env: F.other_env()},
      # week cohorts: Rome Monday 00:30 is Sunday in UTC
      {"w1", 1, "wk", "2026-03-01 23:30:00", []},
      {"w2", 1, "wk", "2026-03-09 10:00:00", []},
      {"w3", 1, "wk", "2026-03-22 23:30:00", []},
      {"w4", 2, "wk", "2026-03-10 10:00:00", []},
      {"w5", 2, "wk", "2026-03-15 22:30:00", []},
      {"w6", 2, "wk", "2026-03-16 10:00:00", []},
      # month cohorts
      {"n1", 1, "mo", "2026-02-28 23:30:00", []},
      {"n2", 1, "mo", "2026-03-31 22:30:00", []},
      {"n3", 2, "mo", "2026-02-10 10:00:00", []},
      {"n4", 2, "mo", "2026-04-05 10:00:00", []},
      # start and return events with their own filters
      {"s1", 7, "signup", "2026-03-10 10:00:00", props: %{plan: "pro"}},
      {"s2", 8, "signup", "2026-03-10 10:00:00", props: %{plan: "free"}},
      {"s3", 9, "signup", "2026-03-10 10:00:00", props: %{plan: "pro"}},
      {"r1", 7, "buy", "2026-03-11 10:00:00", props: %{amount: 10}},
      {"r2", 8, "buy", "2026-03-11 10:00:00", props: %{amount: 10}},
      {"r3", 9, "buy", "2026-03-11 10:00:00", props: %{amount: 1}},
      # a return before the start counts for nothing
      {"j1", 11, "pay", "2026-03-09 10:00:00", []},
      {"j2", 11, "join", "2026-03-10 10:00:00", []},
      {"j3", 11, "pay", "2026-03-11 10:00:00", []},
      {"j4", 12, "pay", "2026-03-10 10:00:00", []},
      {"j5", 12, "join", "2026-03-11 10:00:00", []},
      # merged users
      {"g1", 5, "mg", "2026-03-10 10:00:00", []},
      {"g2", 6, "mg", "2026-03-11 10:00:00", []}
    ])

    F.merge(fx, 6, 5)
    fx
  end

  defp run(fx, over, opts \\ []) do
    ast =
      Map.merge(
        %{
          "kind" => "retention",
          "date_range" => %{
            "from" => "2026-03-27",
            "to" => "2026-03-30",
            "timezone" => "Europe/Rome"
          },
          "interval" => "day",
          "series" => [%{"event" => "open"}],
          "retention" => %{"periods" => 4}
        },
        over
      )

    ast
    |> Insights.run(
      [env_id: F.env(), database: fx.db, canon_fn: fx.canon, conn: fx.r, now: @now] ++ opts
    )
    |> parity(ast)
  end

  defp run!(fx, over, opts \\ []) do
    {:ok, r} = run(fx, over, opts)
    r
  end

  # [{"2026-03-27T00:00:00+01:00", [1, 1, 0, 1]}, ...]
  defp tri(r), do: for(c <- r.cohorts, do: {c.cohort, Enum.map(c.data, & &1.users)})

  test "day, first time: cohorts are local days across DST; starts before the range are not read",
       fx do
    r = run!(fx, %{})
    assert r.kind == "retention" and r.retention_type == "first_time" and r.periods == 4

    assert tri(r) == [
             {"2026-03-27T00:00:00+01:00", [1, 1, 0, 1]},
             # user 3 also opened on 03-20: the cohort is the first start within the range (02 §10.3)
             {"2026-03-28T00:00:00+01:00", [1, 1, 0, 0]},
             {"2026-03-29T00:00:00+01:00", [1, 1, 0, 0]},
             {"2026-03-30T00:00:00+02:00", [0, 0, 0, 0]}
           ]

    [c27 | _] = r.cohorts
    assert c27.size == 1
    assert Enum.map(c27.data, & &1.pct) == [100.0, 100.0, 0.0, 100.0]
    assert Enum.at(r.cohorts, 3).data |> hd() |> Map.get(:pct) == nil
    refute Enum.any?(r.cohorts, fn c -> Enum.any?(c.data, & &1.incomplete) end)

    assert Enum.map(r.cohorts, & &1.ts)
           |> Enum.chunk_every(2, 1, :discard)
           |> Enum.map(fn [a, b] -> b - a end) ==
             [86_400, 86_400, 82_800]
  end

  test "day, recurring: a user joins every cohort with a start event", fx do
    r = run!(fx, %{"retention" => %{"type" => "recurring", "periods" => 4}})

    assert tri(r) == [
             {"2026-03-27T00:00:00+01:00", [1, 1, 0, 1]},
             {"2026-03-28T00:00:00+01:00", [2, 1, 1, 0]},
             {"2026-03-29T00:00:00+01:00", [2, 1, 0, 0]},
             {"2026-03-30T00:00:00+02:00", [2, 0, 0, 0]}
           ]

    assert Enum.at(r.cohorts, 1).data |> Enum.map(& &1.pct) == [100.0, 50.0, 50.0, 0.0]
  end

  test "bots and other envs are excluded; the other env sees only its own users", fx do
    r = run!(fx, %{"exclude_bots" => false})
    assert hd(r.cohorts).size == 2

    {:ok, other} = run(fx, %{}, env_id: F.other_env())
    assert tri(other) |> Enum.map(fn {_, [s | _]} -> s end) == [0, 1, 0, 0]
  end

  test "week cohorts start Monday in the timezone", fx do
    r =
      run!(fx, %{
        "date_range" => %{
          "from" => "2026-03-02",
          "to" => "2026-03-22",
          "timezone" => "Europe/Rome"
        },
        "interval" => "week",
        "series" => [%{"event" => "wk"}]
      })

    assert tri(r) == [
             {"2026-03-02T00:00:00+01:00", [1, 1, 0, 1]},
             {"2026-03-09T00:00:00+01:00", [1, 1, 0, 0]},
             {"2026-03-16T00:00:00+01:00", [0, 0, 0, 0]}
           ]
  end

  test "month cohorts; periods not started by now are nil", fx do
    r =
      run!(fx, %{
        "date_range" => %{
          "from" => "2026-02-01",
          "to" => "2026-04-30",
          "timezone" => "Europe/Rome"
        },
        "interval" => "month",
        "series" => [%{"event" => "mo"}],
        "retention" => %{"periods" => 3}
      })

    assert tri(r) == [
             {"2026-02-01T00:00:00+01:00", [1, 0, 1]},
             {"2026-03-01T00:00:00+01:00", [1, 1, nil]},
             {"2026-04-01T00:00:00+02:00", [0, nil, nil]}
           ]

    assert Enum.at(r.cohorts, 1).data |> Enum.map(& &1.pct) == [100.0, 100.0, nil]
    # now is 2026-04-10: April has started but is still running
    assert Enum.map(r.cohorts, fn c -> Enum.map(c.data, & &1.incomplete) end) == [
             [false, false, true],
             [false, true, false],
             [true, false, false]
           ]
  end

  test "start and return events with their own filters; period 0 is the cohort size", fx do
    r =
      run!(fx, %{
        "date_range" => %{
          "from" => "2026-03-10",
          "to" => "2026-03-10",
          "timezone" => "Europe/Rome"
        },
        "series" => [
          %{
            "event" => "signup",
            "filters" => [%{"scope" => "event", "prop" => "plan", "op" => "eq", "value" => "pro"}]
          },
          %{
            "event" => "buy",
            "filters" => [%{"scope" => "event", "prop" => "amount", "op" => "gt", "value" => 5}]
          }
        ],
        "retention" => %{"periods" => 2}
      })

    assert tri(r) == [{"2026-03-10T00:00:00+01:00", [2, 1]}]
    assert r.start_event == "signup" and r.return_event == "buy"
  end

  test "first time with another return event: returns before the start are ignored", fx do
    r =
      run!(fx, %{
        "date_range" => %{
          "from" => "2026-03-10",
          "to" => "2026-03-11",
          "timezone" => "Europe/Rome"
        },
        "series" => [%{"event" => "join"}, %{"event" => "pay"}],
        "retention" => %{"periods" => 2}
      })

    assert tri(r) == [
             {"2026-03-10T00:00:00+01:00", [1, 1]},
             {"2026-03-11T00:00:00+01:00", [1, 0]}
           ]
  end

  test "merged users are one canonical user (ket_canon)", fx do
    r =
      run!(fx, %{
        "date_range" => %{
          "from" => "2026-03-10",
          "to" => "2026-03-11",
          "timezone" => "Europe/Rome"
        },
        "series" => [%{"event" => "mg"}],
        "retention" => %{"periods" => 2}
      })

    assert tri(r) == [
             {"2026-03-10T00:00:00+01:00", [1, 1]},
             {"2026-03-11T00:00:00+01:00", [0, 0]}
           ]
  end

  test "execution limits are carried by the statement", fx do
    # DuckDB has no rows-to-read limit (11 §4.4: max_range_days and the timeout cover it)
    if fx.backend == :clickhouse,
      do:
        assert(
          {:error, %Ket.Error{code: :query_limit}} = run(fx, %{}, limits: %{max_rows_to_read: 1})
        )

    assert {:error, %Ket.Error{code: :invalid_input}} =
             run(fx, %{"retention" => %{"periods" => 1000}})
  end

  test "injection in event names and values is inert", fx do
    evil = "x'); DROP TABLE #{fx.db}.events; --"

    r =
      run!(fx, %{
        "series" => [
          %{
            "event" => evil,
            "filters" => [%{"scope" => "event", "prop" => "plan", "op" => "eq", "value" => evil}]
          }
        ]
      })

    assert Enum.all?(r.cohorts, &(&1.size == 0))
    assert %{rows: [[n]]} = F.exec!(fx, "SELECT count() FROM #{fx.db}.events")
    assert n > 20
  end
end
