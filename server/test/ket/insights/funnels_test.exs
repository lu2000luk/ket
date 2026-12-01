defmodule Ket.Insights.FunnelsTest do
  # Executes compiled funnels on ClickHouse (a fresh, uniquely named database migrated with the real
  # migrations, read through a `readonly = 2` pool) and checks exact per-step user counts.
  use Ket.AnalyticsCase

  alias Ket.Insights
  alias Ket.QueryFixture, as: F

  @now ~U[2026-04-10 12:00:00Z]

  setup_all do
    fx = F.setup_db()
    on_exit(fn -> F.drop(fx) end)

    F.events(fx, [
      # orders: steps s_a -> s_b -> s_c, a 1 day window, range 2026-03-01 .. 2026-03-07 (UTC)
      {"u1a", 1, "s_a", "2026-03-02 10:00:00", []},
      {"u1b", 1, "s_b", "2026-03-02 11:00:00", []},
      {"u1c", 1, "s_c", "2026-03-02 12:00:00", []},
      # another event between a and b: breaks strict only
      {"u2a", 2, "s_a", "2026-03-02 10:00:00", []},
      {"u2n", 2, "noise", "2026-03-02 10:30:00", []},
      {"u2b", 2, "s_b", "2026-03-02 11:00:00", []},
      {"u2c", 2, "s_c", "2026-03-02 12:00:00", []},
      # b before a: ordered reaches 1, unordered 3
      {"u3b", 3, "s_b", "2026-03-02 09:00:00", []},
      {"u3a", 3, "s_a", "2026-03-02 10:00:00", []},
      {"u3c", 3, "s_c", "2026-03-02 11:00:00", []},
      # b exactly at the window end (inclusive), c 1 s after it
      {"u4a", 4, "s_a", "2026-03-03 10:00:00", []},
      {"u4b", 4, "s_b", "2026-03-04 10:00:00", []},
      {"u4c", 4, "s_c", "2026-03-04 10:00:01", []},
      # only b: enters the unordered funnel only
      {"u5b", 5, "s_b", "2026-03-02 10:00:00", []},
      # a on the last day, b after the range end but within the window
      {"u6a", 6, "s_a", "2026-03-07 23:00:00", []},
      {"u6b", 6, "s_b", "2026-03-08 05:00:00", []},
      # a after the range: never enters
      {"u7a", 7, "s_a", "2026-03-08 01:00:00", []},
      {"u7b", 7, "s_b", "2026-03-08 02:00:00", []},
      # a before the range: only b is read
      {"u8a", 8, "s_a", "2026-02-28 23:00:00", []},
      {"u8b", 8, "s_b", "2026-03-01 01:00:00", []},
      # bots are excluded by default
      {"u9a", 9, "s_a", "2026-03-02 10:00:00", bot: 1},
      {"u9b", 9, "s_b", "2026-03-02 11:00:00", bot: 1},
      # exclusions: x_a -> x_b (-> x_c), x_no excluded
      {"v1a", 21, "x_a", "2026-03-02 10:00:00", []},
      {"v1n", 21, "x_no", "2026-03-02 10:30:00", []},
      {"v1b", 21, "x_b", "2026-03-02 11:00:00", []},
      {"v2a", 22, "x_a", "2026-03-02 10:00:00", []},
      {"v2b", 22, "x_b", "2026-03-02 11:00:00", []},
      {"v2n", 22, "x_no", "2026-03-02 12:00:00", []},
      {"v3a", 23, "x_a", "2026-03-02 10:00:00", []},
      {"v3n", 23, "x_no", "2026-03-02 10:30:00", []},
      {"v3a2", 23, "x_a", "2026-03-02 11:00:00", []},
      {"v3b", 23, "x_b", "2026-03-02 12:00:00", []},
      {"v4a", 24, "x_a", "2026-03-02 10:00:00", []},
      {"v4n", 24, "x_no", "2026-03-02 10:30:00", []},
      {"v4b", 24, "x_b", "2026-03-02 11:00:00", []},
      {"v4c", 24, "x_c", "2026-03-02 12:00:00", []},
      {"v5a", 25, "x_a", "2026-03-02 10:00:00", []},
      {"v5b", 25, "x_b", "2026-03-02 11:00:00", []},
      {"v5n", 25, "x_no", "2026-03-02 11:30:00", []},
      {"v5c", 25, "x_c", "2026-03-02 12:00:00", []},
      # breakdowns: first first-step event wins
      {"w1a", 31, "k_a", "2026-03-02 10:00:00", props: %{plan: "pro"}},
      {"w1b", 31, "k_b", "2026-03-02 11:00:00", []},
      {"w2a", 32, "k_a", "2026-03-02 10:00:00", props: %{plan: "pro"}},
      {"w3a", 33, "k_a", "2026-03-02 10:00:00", props: %{plan: "free"}},
      {"w3a2", 33, "k_a", "2026-03-02 10:30:00", props: %{plan: "pro"}},
      {"w3b", 33, "k_b", "2026-03-02 11:00:00", props: %{plan: "pro"}},
      {"w4a", 34, "k_a", "2026-03-02 10:00:00", []},
      {"w4b", 34, "k_b", "2026-03-02 11:00:00", []},
      # step filters
      {"w5a", 35, "k_a", "2026-03-02 10:00:00", props: %{plan: "pro"}},
      {"w5b", 35, "k_b", "2026-03-02 11:00:00", props: %{ok: 1}},
      # another env, same names
      {"o1a", 31, "k_a", "2026-03-02 10:00:00", props: %{plan: "pro"}, env: F.other_env()},
      {"o1b", 31, "k_b", "2026-03-02 11:00:00", env: F.other_env()},
      {"o2a", 32, "k_a", "2026-03-02 10:00:00", env: F.other_env()},
      {"o2b", 32, "k_b", "2026-03-02 11:00:00", env: F.other_env()},
      # merged users: anonymous 41 does m_a, identified 42 does m_b
      {"m1", 41, "m_a", "2026-03-02 10:00:00", []},
      {"m2", 42, "m_b", "2026-03-02 11:00:00", []},
      # DST: Rome goes from +1 to +2 on 2026-03-29 at 01:00 UTC
      {"y1a", 51, "d_a", "2026-03-28 12:00:00", []},
      {"y1b", 51, "d_b", "2026-03-29 12:00:00", []},
      {"y2a", 52, "d_a", "2026-03-28 12:00:00", []},
      {"y2b", 52, "d_b", "2026-03-29 12:00:00.001", []},
      {"y3a", 53, "d_a", "2026-03-28 22:30:00", []},
      {"y4a", 54, "d_a", "2026-03-29 22:30:00", []},
      {"y4b", 54, "d_b", "2026-03-29 23:00:00", []},
      {"y5a", 55, "d_a", "2026-03-27 23:30:00", []},
      # windowed restart: the first r_a's window has expired, the second converts
      {"r1a", 61, "r_a", "2026-03-01 10:00:00", []},
      {"r1a2", 61, "r_a", "2026-03-05 10:00:00", []},
      {"r1b", 61, "r_b", "2026-03-05 22:00:00", []},
      # strict with a repeated step: q_a q_b q_b q_c
      {"q1a", 62, "q_a", "2026-03-02 10:00:00", []},
      {"q1b", 62, "q_b", "2026-03-02 11:00:00", []},
      {"q1b2", 62, "q_b", "2026-03-02 11:30:00", []},
      {"q1c", 62, "q_c", "2026-03-02 12:00:00", []},
      # strict: a run of other events breaks like one; the next z_a restarts and converts
      {"z1a", 63, "z_a", "2026-03-02 10:00:00", []},
      {"z1n", 63, "noise", "2026-03-02 10:10:00", []},
      {"z1n2", 63, "noise", "2026-03-02 10:20:00", []},
      {"z1a2", 63, "z_a", "2026-03-02 10:30:00", []},
      {"z1b", 63, "z_b", "2026-03-02 10:40:00", []},
      # same-millisecond tie: t_b and t_a at one instant
      {"t1b", 64, "t_b", "2026-03-02 10:00:00.123", []},
      {"t1a", 64, "t_a", "2026-03-02 10:00:00.123", []},
      # one event, both steps: dup once (65) and twice (66)
      {"e1", 65, "dup", "2026-03-02 10:00:00", []},
      {"e2", 66, "dup", "2026-03-02 10:00:00", []},
      {"e3", 66, "dup", "2026-03-02 11:00:00", []},
      # $other time to convert: p1 1 h and 3 h, p2 2 h, p3 4 h
      {"p1a", 67, "o_a", "2026-03-02 10:00:00", props: %{plan: "p1"}},
      {"p1b", 67, "o_b", "2026-03-02 11:00:00", []},
      {"p2a", 68, "o_a", "2026-03-02 10:00:00", props: %{plan: "p1"}},
      {"p2b", 68, "o_b", "2026-03-02 13:00:00", []},
      {"p3a", 69, "o_a", "2026-03-02 10:00:00", props: %{plan: "p2"}},
      {"p3b", 69, "o_b", "2026-03-02 12:00:00", []},
      {"p4a", 70, "o_a", "2026-03-02 10:00:00", props: %{plan: "p3"}},
      {"p4b", 70, "o_b", "2026-03-02 14:00:00", []},
      # unordered: only the first event per step counts, so a later complete burst is missed
      {"g1a", 71, "g_a", "2026-03-01 10:00:00", []},
      {"g1a2", 71, "g_a", "2026-03-04 10:00:00", []},
      {"g1b", 71, "g_b", "2026-03-04 10:10:00", []},
      {"g1c", 71, "g_c", "2026-03-04 10:20:00", []}
    ])

    F.user_props(fx, [
      {31, "country", ~s("IT"), "string", 1},
      {32, "country", ~s("IT"), "string", 1},
      {33, "country", ~s("DE"), "string", 1}
    ])

    fx
  end

  defp run(fx, over, opts) do
    ast =
      Map.merge(
        %{
          "kind" => "funnel",
          "date_range" => %{"from" => "2026-03-01", "to" => "2026-03-07", "timezone" => "UTC"},
          "series" => [%{"event" => "s_a"}, %{"event" => "s_b"}, %{"event" => "s_c"}],
          "funnel" => %{"window" => %{"value" => 1, "unit" => "day"}}
        },
        over
      )

    opts = [env_id: F.env(), database: fx.db, canon_fn: fx.canon, conn: fx.r, now: @now] ++ opts
    ast |> Insights.run(opts) |> parity(ast)
  end

  defp run!(fx, over, opts \\ []) do
    {:ok, r} = run(fx, over, opts)
    r
  end

  defp counts(r), do: r.results |> hd() |> counts_of()
  defp counts_of(result), do: Enum.map(result.steps, & &1.count)

  defp funnel(over), do: %{"window" => %{"value" => 1, "unit" => "day"}} |> Map.merge(over)

  defp steps(events), do: Enum.map(events, &%{"event" => &1})

  describe "orders" do
    test "ordered: in order, other events allowed, window end inclusive, entering in the range",
         fx do
      r = run!(fx, %{})
      assert counts(r) == [5, 4, 2]
      assert r.kind == "funnel" and r.order == "ordered"
      assert r.window == %{value: 1, unit: "day"}

      [a, b, c] = hd(r.results).steps
      assert {a.conversion_rate, a.step_conversion_rate, a.drop_off} == {1.0, 1.0, 0}
      assert {b.conversion_rate, b.drop_off} == {0.8, 1}
      assert {c.conversion_rate, c.step_conversion_rate, c.drop_off} == {0.4, 0.5, 2}
      assert a.label == "s_a" and a.avg_time_to_convert == nil
    end

    test "strict: the next step must be the user's next event", fx do
      assert counts(run!(fx, %{"funnel" => funnel(%{"order" => "strict"})})) == [5, 3, 1]
    end

    test "unordered: steps in any order within the window of the earliest", fx do
      assert counts(run!(fx, %{"funnel" => funnel(%{"order" => "unordered"})})) == [7, 5, 3]
    end

    test "a wider window converts more; bots count with exclude_bots false", fx do
      # u4's c is 24 h + 1 s after its a
      r = run!(fx, %{"funnel" => %{"window" => %{"value" => 25, "unit" => "hour"}}})
      assert counts(r) == [5, 4, 3]
      # b exactly 1 h after a still counts
      assert counts(run!(fx, %{"funnel" => %{"window" => %{"value" => 1, "unit" => "hour"}}})) ==
               [5, 2, 0]

      assert counts(run!(fx, %{"exclude_bots" => false})) == [6, 5, 2]
    end

    test "a newer first step restarts an expired attempt", fx do
      r = run!(fx, %{"series" => steps(~w(r_a r_b))})
      assert counts(r) == [1, 1]
      # timed from the restarted attempt
      assert Enum.at(hd(r.results).steps, 1).avg_time_to_convert == 43_200.0
    end

    test "strict: a repeated step breaks, a run of other events breaks like one", fx do
      strict = funnel(%{"order" => "strict"})

      assert counts(run!(fx, %{"series" => steps(~w(q_a q_b q_c)), "funnel" => strict})) == [
               1,
               1,
               0
             ]

      assert counts(run!(fx, %{"series" => steps(~w(q_a q_b q_c))})) == [1, 1, 1]
      assert counts(run!(fx, %{"series" => steps(~w(z_a z_b)), "funnel" => strict})) == [1, 1]
    end

    test "same-millisecond events count in step order", fx do
      for order <- ~w(ordered strict) do
        q = %{"series" => steps(~w(t_a t_b)), "funnel" => funnel(%{"order" => order})}
        assert counts(run!(fx, q)) == [1, 1]
      end
    end

    test "an event matching two steps advances one step at a time", fx do
      for order <- ~w(ordered strict) do
        q = %{"series" => steps(~w(dup dup)), "funnel" => funnel(%{"order" => order})}
        assert counts(run!(fx, q)) == [2, 1]
      end
    end

    test "unordered: only each step's first event counts (02 §10.3 minIf)", fx do
      q = %{"series" => steps(~w(g_a g_b g_c)), "funnel" => funnel(%{"order" => "unordered"})}
      assert counts(run!(fx, q)) == [1, 0, 0]
    end
  end

  describe "time to convert" do
    test "average and median seconds from the previous step", fx do
      [_, b, c] = hd(run!(fx, %{}).results).steps
      # b: 1 h, 1 h, 24 h, 6 h; c: 1 h, 1 h
      assert b.avg_time_to_convert == 28_800.0
      assert b.median_time_to_convert == 12_600.0
      assert c.avg_time_to_convert == 3600.0
      assert c.median_time_to_convert == 3600.0
    end

    test "unordered times follow the order the steps happened in", fx do
      [_, b, c] = hd(run!(fx, %{"funnel" => funnel(%{"order" => "unordered"})}).results).steps

      # level >= 2: u1 1h, u2 1h, u3 1h (b 9:00 -> a 10:00), u4 24h, u6 6h; level 3: u1, u2, u3 1h each
      assert b.avg_time_to_convert == (3 * 3600 + 86_400 + 21_600) / 5
      assert c.avg_time_to_convert == 3600.0
    end

    test "$other merges the times of the values it folds", fx do
      q = %{
        "series" => steps(~w(o_a o_b)),
        "breakdown" => %{"scope" => "event", "prop" => "plan", "limit" => 1}
      }

      [p1, other] = run!(fx, q).results
      assert {p1.breakdown, other.breakdown} == {"p1", "$other"}
      [_, b] = p1.steps
      assert {b.avg_time_to_convert, b.median_time_to_convert} == {7200.0, 7200.0}
      # p2 2 h and p3 4 h
      [_, b] = other.steps
      assert {b.avg_time_to_convert, b.median_time_to_convert} == {10_800.0, 10_800.0}
    end
  end

  describe "exclusions" do
    test "an exclusion between the steps breaks that attempt only", fx do
      q = %{
        "series" => steps(~w(x_a x_b)),
        "funnel" => funnel(%{"exclusions" => [%{"event" => "x_no"}]})
      }

      # broken: v1, v4 (x_no between x_a and x_b); v2 does x_no after converting; v3 starts over
      assert counts(run!(fx, q)) == [5, 3]
      [_, b] = hd(run!(fx, q).results).steps
      # v2 1h, v3 1h (second attempt), v5 1h
      assert b.avg_time_to_convert == 3600.0
      assert counts(run!(fx, Map.delete(q, "funnel"))) == [5, 5]
    end

    test "from_step and to_step pick the gap", fx do
      q = %{
        "series" => steps(~w(x_a x_b x_c)),
        "funnel" =>
          funnel(%{"exclusions" => [%{"event" => "x_no", "from_step" => 1, "to_step" => 2}]})
      }

      # v4: x_no before x_b, not in the gap -> converts; v5: x_no between x_b and x_c -> stops at 2
      assert counts(run!(fx, q)) == [5, 5, 1]
    end

    test "exclusion filters", fx do
      q = %{
        "series" => steps(~w(x_a x_b)),
        "funnel" =>
          funnel(%{
            "exclusions" => [
              %{
                "event" => "x_no",
                "filters" => [%{"scope" => "event", "prop" => "plan", "op" => "is_set"}]
              }
            ]
          })
      }

      assert counts(run!(fx, q)) == [5, 5]
    end
  end

  describe "breakdowns and filters" do
    test "by event property of the first first-step event, with $none and $other", fx do
      q = %{
        "series" => steps(~w(k_a k_b)),
        "breakdown" => %{"scope" => "event", "prop" => "plan"}
      }

      r = run!(fx, q)

      assert Enum.map(r.results, &{&1.breakdown, counts_of(&1)}) == [
               {"pro", [3, 2]},
               {"$none", [1, 1]},
               {"free", [1, 1]}
             ]

      r = run!(fx, put_in(q, ["breakdown", "limit"], 1))

      assert Enum.map(r.results, &{&1.breakdown, counts_of(&1)}) == [
               {"pro", [3, 2]},
               {"$other", [2, 2]}
             ]
    end

    test "by user property", fx do
      q = %{
        "series" => steps(~w(k_a k_b)),
        "breakdown" => %{"scope" => "user", "prop" => "country"}
      }

      assert Enum.map(run!(fx, q).results, &{&1.breakdown, counts_of(&1)}) == [
               {"$none", [2, 2]},
               {"IT", [2, 1]},
               {"DE", [1, 1]}
             ]
    end

    test "step filters and global filters", fx do
      pro = [%{"scope" => "event", "prop" => "plan", "op" => "eq", "value" => "pro"}]

      q = %{"series" => [%{"event" => "k_a", "filters" => pro}, %{"event" => "k_b"}]}
      assert counts(run!(fx, q)) == [4, 3]

      q = %{
        "series" => [
          %{"event" => "k_a"},
          %{
            "event" => "k_b",
            "filters" => [%{"scope" => "event", "prop" => "ok", "op" => "is_set"}]
          }
        ]
      }

      assert counts(run!(fx, q)) == [5, 1]

      it = [%{"scope" => "user", "prop" => "country", "op" => "eq", "value" => "IT"}]
      assert counts(run!(fx, %{"series" => steps(~w(k_a k_b)), "filters" => it})) == [2, 1]
    end
  end

  describe "identity and tenancy" do
    test "merged users are one canonical user (ket_canon)", fx do
      q = %{"series" => steps(~w(m_a m_b))}
      assert counts(run!(fx, q)) == [1, 0]
      F.merge(fx, 41, 42)
      assert counts(run!(fx, q)) == [1, 1]
    end

    test "another env's events never leak", fx do
      q = %{"series" => steps(~w(k_a k_b))}
      assert counts(run!(fx, q)) == [5, 4]
      assert counts(run!(fx, q, env_id: F.other_env())) == [2, 2]

      # user-property breakdowns read only the queried env's properties
      bd = Map.put(q, "breakdown", %{"scope" => "user", "prop" => "country"})
      assert Enum.map(run!(fx, bd, env_id: F.other_env()).results, & &1.breakdown) == ["$none"]
    end

    test "injection attempts in names and values are inert", fx do
      evil = "x'); DROP TABLE #{fx.db}.events; --"
      f = [%{"scope" => "event", "prop" => "plan", "op" => "eq", "value" => evil}]

      r =
        run!(fx, %{
          "series" => [%{"event" => evil, "filters" => f}, %{"event" => "s_b"}],
          "funnel" => funnel(%{"exclusions" => [%{"event" => evil}]})
        })

      assert counts(r) == [0, 0]
      assert %{rows: [[n]]} = F.exec!(fx, "SELECT count() FROM #{fx.db}.events")
      assert n > 50
    end
  end

  describe "time zones and DST" do
    test "the range is local, the window is 24 real hours across the DST switch", fx do
      q = %{
        "series" => steps(~w(d_a d_b)),
        "date_range" => %{
          "from" => "2026-03-28",
          "to" => "2026-03-29",
          "timezone" => "Europe/Rome"
        }
      }

      # Rome: y1 (b exactly 24 h later, 25 h on the wall clock), y2 (1 ms late), y3, y5 (00:30 Rome)
      assert counts(run!(fx, q)) == [4, 1]
      # UTC: y5 is outside, y4 (22:30 UTC, 00:30 Rome next day) is inside and converts
      assert counts(run!(fx, put_in(q, ["date_range", "timezone"], "UTC"))) == [4, 2]
    end
  end

  describe "compare, sampling and limits" do
    test "previous period", fx do
      r =
        run!(fx, %{
          "date_range" => %{"from" => "2026-03-08", "to" => "2026-03-14", "timezone" => "UTC"},
          "compare" => "previous_period"
        })

      assert counts(r) == [1, 1, 0]
      assert r.compare |> hd() |> counts_of() == [5, 4, 2]
    end

    test "explicit sampling reads SAMPLE and is labeled", fx do
      r = run!(fx, %{"sampling" => 0.5})
      assert r.meta.sampled == 0.5
      assert length(hd(r.results).steps) == 3
    end

    test "an empty funnel has zero counts", fx do
      assert counts(run!(fx, %{"series" => steps(~w(nope nada))})) == [0, 0]
    end

    test "ClickHouse limits apply", fx do
      # DuckDB: one memory_limit per database (KET_DUCKDB_MEMORY_LIMIT), not per query
      if fx.backend == :clickhouse,
        do:
          assert(
            {:error, %Ket.Error{code: :query_limit}} =
              run(fx, %{}, limits: %{max_memory_usage: 1000})
          )
    end

    test "concurrency slots (02 §10.5): a full env gets 429 after the wait; slots are released",
         fx do
      slots = Ket.Insights.Slots
      for _ <- 1..4, do: {:ok, _} = Registry.register(slots, {:env, F.env()}, nil)

      assert {:error, %Ket.Error{code: :query_concurrency, status: 429}} =
               run(fx, %{}, limits: %{queue_wait_ms: 0})

      # another env is not blocked
      assert {:ok, _} = run(fx, %{}, env_id: F.other_env(), limits: %{queue_wait_ms: 0})

      Registry.unregister(slots, {:env, F.env()})
      assert {:ok, _} = run(fx, %{}, limits: %{queue_wait_ms: 0})
      assert Registry.count_match(slots, {:env, F.env()}, :_) == 0
      assert Registry.count_match(slots, :node, :_) == 0
    end
  end
end
