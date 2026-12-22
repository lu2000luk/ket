defmodule Ket.Insights.AggregatesTest do
  # #245 (12 §9.5): trends and web analytics of an aggregate-only source from `imported_aggregates`, on DuckDB with
  # rows its importer's writer made: buckets, breakdowns, compare, web tiles, and the refusals of what needs events.
  # The SQL of every dialect is pinned in test/support/golden/<dialect>/aggregates. DuckDB is node-global.
  use ExUnit.Case, async: false

  alias Ket.Insights
  alias Ket.Integrations.Imports
  alias Ket.Query.Result
  alias Ket.Test.Golden

  @env "env_01h455vb4pex5vsknk084sn02q"
  @src %{ids: ["int_a"], kind: "plausible", name: "Marketing site"}
  @now ~U[2026-04-10 10:30:00Z]

  defp opts(extra \\ []) do
    {:ok, bin} = Ket.ID.decode(@env, "env")

    Keyword.merge(
      [env_id: Ecto.UUID.load!(bin), now: @now, timezone: "Europe/Rome", aggregate: @src],
      extra
    )
  end

  defp trends(series, extra \\ %{}),
    do: Map.merge(%{kind: "trends", date_range: %{from: "-2d"}, series: series}, extra)

  describe "on DuckDB" do
    setup do
      Ket.DuckDBFixture.start(name: Ket.Analytics.DuckDB.Owner)
      Ket.Analytics.put_backend(:duckdb)

      day = fn d, metric, value, dims ->
        %{
          metric: metric <> "_day",
          at: DateTime.new!(d, ~T[00:00:00]),
          seconds: 86_400,
          dims: dims,
          value: value
        }
      end

      hour = fn at, metric, value, dims ->
        %{metric: metric, at: at, seconds: 3600, dims: dims, value: value}
      end

      rows =
        for {d, n} <- [
              {~D[2026-04-06], 1},
              {~D[2026-04-08], 10},
              {~D[2026-04-09], 20},
              {~D[2026-04-10], 5}
            ],
            {metric, k} <- [
              {"visitors", 1},
              {"visits", 2},
              {"pageviews", 4},
              {"bounces", 1},
              {"duration_s", 60}
            ],
            {dims, share} <- [
              {%{}, 1},
              {%{"browser" => "Chrome"}, 0.8},
              {%{"browser" => "Firefox"}, 0.2},
              {%{"page" => "/"}, 1},
              {%{"city" => "Milan", "within" => "IT"}, 1}
            ],
            do: day.(d, metric, n * k * share, dims)

      goals =
        for {m, v} <- [{"visitors", 2}, {"events", 3}],
            do: day.(~D[2026-04-09], m, v, %{"goal" => "Signup"})

      hours = [
        hour.(~U[2026-04-10 07:00:00Z], "pageviews", 6, %{}),
        hour.(~U[2026-04-10 08:00:00Z], "pageviews", 14, %{})
      ]

      inst = fn id -> %{id: id, kind: "plausible", env_id: @env, config: %{}} end
      {:ok, _} = Imports.Aggregates.write(inst.("int_a"), rows ++ goals ++ hours)
      # another site of the env never counts
      {:ok, _} = Imports.Aggregates.write(inst.("int_b"), rows)
      :ok
    end

    test "trends count pageviews, visitors and goals per day" do
      ast =
        trends([
          %{event: "$pageview"},
          %{event: "$pageview", math: "unique_users"},
          %{event: "Signup"},
          %{event: "$imported:bounces"}
        ])

      assert {:ok, r} = Insights.run(ast, opts())

      assert for(s <- r.series, do: Enum.map(s.data, & &1.value)) == [
               [40, 80, 20],
               [10, 20, 5],
               [0, 3, 0],
               [10, 20, 5]
             ]

      assert hd(hd(r.series).data).bucket == "2026-04-08T00:00:00+02:00"
      assert %{aggregate_only: true, source: %{name: "Marketing site"}} = r.meta
    end

    test "hours are instants, weeks add up days, compare_to looks back" do
      ast = trends([%{event: "$pageview"}], %{interval: "hour", date_range: %{from: "-3h"}})
      {:ok, r} = Insights.run(ast, opts())
      assert [%{data: data}] = r.series
      assert Enum.map(data, & &1.value) == [6, 14, 0, 0]
      assert hd(data).bucket == "2026-04-10T09:00:00+02:00"

      ast = trends([%{event: "$pageview"}], %{interval: "week", compare_to: "-2d"})
      {:ok, r} = Insights.run(ast, opts())
      assert [%{data: [%{value: 140}]}] = r.series
      assert [%{data: [%{value: 44}]}] = r.compare
    end

    test "a breakdown keeps the biggest values" do
      ast =
        trends([%{event: "$pageview", math: "unique_users"}], %{
          breakdown: %{scope: "event", prop: "$browser", limit: 1}
        })

      {:ok, r} = Insights.run(ast, opts())
      assert [%{breakdown: "Chrome", data: data}] = r.series
      assert Enum.map(data, & &1.value) == [8, 16, 4]
    end

    test "web analytics: overview, series, tables, goals, compare; the rest is named" do
      q = %{
        date_range: %{from: "-1d"},
        compare: "previous_period",
        goals: [%{name: "Signup", event: "Signup"}, %{name: "Home", path: "/"}]
      }

      {:ok, r} = Insights.web(q, opts())

      assert %{visitors: 25, sessions: 50, pageviews: 100, avg_session_duration: 30.0} =
               r.overview

      assert r.overview.bounce_rate == 0.5

      assert [%{visitors: 2, conversions: 3}, %{visitors: 25, conversions: 100}] =
               r.overview.goals

      assert Enum.map(r.series, & &1.visitors) == [20, 5]
      assert [%{value: "/", visitors: 25, pageviews: 100}] = r.tables.pages
      assert [%{value: "Chrome", visitors: 20}, %{value: "Firefox"}] = r.tables.browsers
      assert [%{value: "Milan", country: "IT"} = city] = r.tables.cities
      refute Map.has_key?(city, :conversions)
      refute Map.has_key?(r.tables, :screen_sizes)
      assert r.compare.overview.visitors == 10
      assert "vitals" in r.meta.unavailable and "languages" in r.meta.unavailable
      refute Map.has_key?(r, :vitals)
    end
  end

  test "what needs events is refused with the reason" do
    pv = [%{event: "$pageview"}]
    browser = %{scope: "event", prop: "$browser", op: "eq", value: "Chrome"}

    for ast <- [
          %{kind: "retention", date_range: %{from: "-7d"}, series: pv ++ pv},
          trends(pv, %{filters: [browser]}),
          trends([%{event: "$pageview", math: "wau"}]),
          trends(pv, %{breakdown: %{scope: "user", prop: "plan"}}),
          trends([%{event: "Signup"}], %{breakdown: %{scope: "event", prop: "$browser"}}),
          trends(pv, %{interval: "minute", date_range: %{from: "-1h"}})
        ] do
      assert {:error, %{code: :invalid_input, message: m, details: %{reason: "aggregate_only"}}} =
               Insights.run(ast, opts())

      assert m =~ "not available for aggregate-only sources (Marketing site)"
    end

    assert {:error, %{details: %{reason: "aggregate_only"}}} = Insights.web_live(%{}, opts())

    assert {:error, %{details: %{reason: "aggregate_only"}}} =
             Insights.web(%{date_range: %{from: "-7d"}, path_prefix: "/blog"}, opts())
  end

  test "the statements per dialect" do
    for {name, fun} <- [
          trends: &Insights.run(trends([%{event: "$pageview"}, %{event: "Signup"}]), &1),
          breakdown:
            &Insights.run(
              trends([%{event: "$pageview"}], %{
                interval: "hour",
                breakdown: %{scope: "event", prop: "$geo_country"}
              }),
              &1
            ),
          web:
            &Insights.web(
              %{date_range: %{from: "-7d"}, goals: [%{name: "S", event: "Signup"}]},
              &1
            )
        ] do
      Golden.check!("aggregates", name, fn ->
        me = self()

        answer = fn c, _ ->
          send(me, {:stmt, c})
          rows = if c.kind == :trends_top, do: [[~s({"country":"IT"}), 3.0]], else: []
          {:ok, %Result{rows: rows, meta: %{}}}
        end

        {:ok, _} = fun.(opts(executor: answer))
        Enum.sort_by(statements([]), &{&1.kind, &1.sql, inspect(&1.params)})
      end)
    end
  end

  defp statements(acc) do
    receive do
      {:stmt, c} -> statements([c | acc])
    after
      0 -> acc
    end
  end
end
