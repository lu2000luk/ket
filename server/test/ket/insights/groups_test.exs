defmodule Ket.Insights.GroupsTest do
  # Group analytics (02 §10.2) on ClickHouse: unique groups in trends, funnels and retention, group property
  # filters and breakdowns, events without the group, env isolation. Type 0 = company, 1 = team.
  use Ket.AnalyticsCase

  alias Ket.Insights
  alias Ket.QueryFixture, as: F

  @now ~U[2026-04-10 12:00:00Z]
  @types %{"company" => 0, "team" => 1}

  setup_all do
    fx = F.setup_db()
    on_exit(fn -> F.drop(fx) end)
    other = F.other_env()

    F.events(fx, [
      # view: users 1, 2 in acme, 3 in beta, 4 without a company (but in team core)
      {"v1", 1, "view", "2026-03-02 10:00:00", group0: "acme"},
      {"v2", 2, "view", "2026-03-02 11:00:00", group0: "acme"},
      {"v3", 3, "view", "2026-03-02 12:00:00", group0: "beta"},
      {"v4", 4, "view", "2026-03-02 13:00:00", group1: "core"},
      {"v5", 1, "view", "2026-03-03 10:00:00", group0: "acme"},
      # another env: same group key, other users; never counted
      {"x1", 50, "view", "2026-03-02 10:00:00", group0: "acme", env: other},
      {"x2", 51, "view", "2026-03-02 10:00:00", group0: "gamma", env: other},
      # funnel: user 10 does step a, user 11 (same group) step b; user 12 (group solo) only a
      {"f1", 10, "f_a", "2026-03-02 10:00:00", group0: "duo"},
      {"f2", 11, "f_b", "2026-03-02 11:00:00", group0: "duo"},
      {"f3", 12, "f_a", "2026-03-02 10:00:00", group0: "solo"},
      # retention: user 20 opens on day 1, user 21 (same group) on day 2
      {"r1", 20, "open", "2026-03-02 10:00:00", group0: "ret"},
      {"r2", 21, "open", "2026-03-03 10:00:00", group0: "ret"}
    ])

    F.group_props(fx, [
      {0, "acme", "plan", ~s("pro"), "string", 1},
      {0, "beta", "plan", ~s("old"), "string", 1},
      # a later version wins
      {0, "beta", "plan", ~s("free"), "string", 2},
      {0, "duo", "plan", ~s("pro"), "string", 1},
      {0, "solo", "plan", ~s("free"), "string", 1}
    ])

    # in the other env acme is enterprise: must not leak into this env's filters
    F.group_props(fx, [{0, "acme", "plan", ~s("enterprise"), "string", 1}], env: other)

    %{fx: fx}
  end

  defp run(fx, ast, opts \\ []) do
    opts =
      [
        env_id: F.env(),
        database: fx.db,
        canon_fn: fx.canon,
        conn: fx.r,
        now: @now,
        group_types: @types
      ] ++ opts

    ast |> Insights.run(opts) |> parity(ast)
  end

  defp trends(fx, over, opts \\ []) do
    ast =
      Map.merge(
        %{
          "kind" => "trends",
          "date_range" => %{"from" => "2026-03-02", "to" => "2026-03-03", "timezone" => "UTC"},
          "interval" => "day",
          "series" => [%{"event" => "view", "math" => "unique_users"}]
        },
        over
      )

    {:ok, r} = run(fx, ast, opts)
    r
  end

  defp values(series), do: Enum.map(series.data, & &1.value)

  defp by_bd(r), do: Map.new(r.series, &{&1.breakdown, values(&1)})

  test "trends: unique groups instead of users, events without the group left out, env isolated",
       %{
         fx: fx
       } do
    assert [%{data: users}] = trends(fx, %{}).series
    assert Enum.map(users, & &1.value) == [4, 1]

    r = trends(fx, %{"aggregation_group_type" => "company"})
    assert [s] = r.series
    # day 1: acme and beta (user 4 has no company); day 2: acme
    assert values(s) == [2, 1]
    assert r.meta.plans == [:raw]

    # dau and total also aggregate by group (total counts only events in a company)
    r =
      trends(fx, %{
        "aggregation_group_type" => "company",
        "series" => [%{"event" => "view", "math" => "dau"}, %{"event" => "view"}]
      })

    assert Enum.map(r.series, &values/1) == [[2, 1], [3, 1]]

    assert [s] = trends(fx, %{"aggregation_group_type" => "team"}).series
    assert values(s) == [1, 0]
  end

  test "group property filter: latest version, negation, env isolated", %{fx: fx} do
    pro = %{"scope" => "group", "group_type" => "company", "prop" => "plan", "op" => "eq"}

    r = trends(fx, %{"filters" => [Map.put(pro, "value", "pro")]})
    # only acme (users 1, 2), not the other env's acme
    assert [s] = r.series
    assert values(s) == [2, 1]

    assert [s] = trends(fx, %{"filters" => [Map.put(pro, "value", "old")]}).series
    assert values(s) == [0, 0]

    # neq also keeps events without a company (user 4)
    neq = %{pro | "op" => "neq"} |> Map.put("value", "pro")
    assert [s] = trends(fx, %{"filters" => [neq]}).series
    assert values(s) == [2, 0]
  end

  test "group property breakdown", %{fx: fx} do
    r =
      trends(fx, %{
        "series" => [%{"event" => "view"}],
        "breakdown" => %{"scope" => "group", "group_type" => "company", "prop" => "plan"}
      })

    assert by_bd(r) == %{"pro" => [2, 1], "free" => [1, 0], "$none" => [1, 0]}
  end

  test "funnel aggregated by group: two users of one group convert it", %{fx: fx} do
    ast = %{
      "kind" => "funnel",
      "date_range" => %{"from" => "2026-03-01", "to" => "2026-03-07", "timezone" => "UTC"},
      "series" => [%{"event" => "f_a"}, %{"event" => "f_b"}],
      "funnel" => %{"window" => %{"value" => 1, "unit" => "day"}}
    }

    {:ok, r} = run(fx, ast)
    assert [%{steps: [%{count: 2}, %{count: 0}]}] = r.results

    {:ok, r} = run(fx, Map.put(ast, "aggregation_group_type", "company"))
    assert [%{steps: [%{count: 2}, %{count: 1}]}] = r.results

    for order <- ~w(strict unordered) do
      over = %{
        "aggregation_group_type" => "company",
        "funnel" => Map.put(ast["funnel"], "order", order)
      }

      {:ok, r} = run(fx, Map.merge(ast, over))
      assert [%{steps: [%{count: 2}, %{count: 1}]}] = r.results, order
    end

    bd = %{"scope" => "group", "group_type" => "company", "prop" => "plan"}

    {:ok, r} =
      run(fx, Map.merge(ast, %{"aggregation_group_type" => "company", "breakdown" => bd}))

    assert Map.new(r.results, &{&1.breakdown, Enum.map(&1.steps, fn s -> s.count end)}) ==
             %{"pro" => [1, 1], "free" => [1, 0]}
  end

  test "retention aggregated by group", %{fx: fx} do
    ast = %{
      "kind" => "retention",
      "date_range" => %{"from" => "2026-03-02", "to" => "2026-03-02", "timezone" => "UTC"},
      "interval" => "day",
      "series" => [%{"event" => "open"}],
      "retention" => %{"periods" => 2}
    }

    {:ok, r} = run(fx, ast)
    assert [%{size: 1, data: [%{users: 1}, %{users: 0}]}] = r.cohorts

    {:ok, r} = run(fx, Map.put(ast, "aggregation_group_type", "company"))
    assert [%{size: 1, data: [%{users: 1}, %{users: 1}]}] = r.cohorts
  end

  test "stickiness aggregated by group", %{fx: fx} do
    st = %{"kind" => "stickiness", "series" => [%{"event" => "view"}]}
    hist = &Enum.map(hd(&1.series).data, fn d -> d.users end)

    # users: 1 on both days, 2, 3, 4 on one; groups: acme on both, beta on one
    assert hist.(trends(fx, st)) == [3, 1]
    assert hist.(trends(fx, Map.put(st, "aggregation_group_type", "company"))) == [1, 1]
  end

  test "lifecycle, paths and funnel_correlation take no aggregation_group_type", %{fx: fx} do
    range = %{"from" => "2026-03-02", "to" => "2026-03-03", "timezone" => "UTC"}

    for {kind, extra} <- [
          {"lifecycle", %{"series" => [%{"event" => "view"}]}},
          {"paths", %{"paths" => %{}}},
          {"funnel_correlation",
           %{
             "series" => [%{"event" => "f_a"}, %{"event" => "f_b"}],
             "correlation" => %{"min_users" => 1}
           }}
        ] do
      ast =
        Map.merge(extra, %{
          "kind" => kind,
          "date_range" => range,
          "aggregation_group_type" => "company"
        })

      assert {:error, %Ket.Error{code: :invalid_input, details: %{kind: ^kind}}} = run(fx, ast),
             kind
    end

    # group property filters still work there, e.g. lifecycle of users in pro companies
    pro = %{
      "scope" => "group",
      "group_type" => "company",
      "prop" => "plan",
      "op" => "eq",
      "value" => "pro"
    }

    assert {:ok, %{kind: "lifecycle"}} =
             run(fx, %{
               "kind" => "lifecycle",
               "date_range" => range,
               "series" => [%{"event" => "view"}],
               "filters" => [pro]
             })
  end

  test "unknown group types are invalid input", %{fx: fx} do
    base = %{
      "kind" => "trends",
      "date_range" => %{"from" => "-1d"},
      "series" => [%{"event" => "view"}]
    }

    assert {:error, %Ket.Error{code: :invalid_input, details: %{group_type: "nope"}}} =
             run(fx, Map.put(base, "aggregation_group_type", "nope"))

    f = %{"scope" => "group", "group_type" => "nope", "prop" => "plan", "op" => "is_set"}

    assert {:error, %Ket.Error{code: :invalid_input}} =
             run(fx, Map.put(base, "filters", [f]))

    # web: a known type first must not hide a later unknown one
    known = %{f | "group_type" => "company"}

    assert {:error, %Ket.Error{code: :invalid_input, details: %{group_type: "nope"}}} =
             Insights.web(
               %{"date_range" => %{"from" => "-1d"}, "filters" => [known, f]},
               env_id: F.env(),
               database: fx.db,
               canon_fn: fx.canon,
               conn: fx.r,
               now: @now,
               group_types: @types
             )
  end

  test "funnel_correlation with a group-property breakdown", %{fx: fx} do
    assert {:ok, %{kind: "funnel_correlation"}} =
             run(fx, %{
               "kind" => "funnel_correlation",
               "date_range" => %{
                 "from" => "2026-03-02",
                 "to" => "2026-03-03",
                 "timezone" => "UTC"
               },
               "series" => [%{"event" => "f_a"}, %{"event" => "f_b"}],
               "breakdown" => %{"scope" => "group", "group_type" => "company", "prop" => "plan"},
               "correlation" => %{"min_users" => 1}
             })
  end
end
