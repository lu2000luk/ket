defmodule Ket.Analytics.CHGoldenTest do
  # ClickHouse golden SQL of the compilers the *_compile_test files do not reach (web tiles, realtime, release
  # adoption, correlation, sampling). Recorded before #191 moved the compilers behind Ket.Analytics (11 §3.4).
  use ExUnit.Case, async: true
  @moduletag :golden

  alias Ket.Query
  alias Ket.Query.Web
  alias Ket.Test.Golden

  @env "00000000-0000-0000-0000-0000000000e1"
  @opts [env_id: @env, now: ~U[2026-04-10 12:00:00Z]]
  @range %{"from" => "-14d", "to" => nil, "timezone" => "Europe/Rome"}

  @web [
    %{"date_range" => @range, "interval" => "day"},
    %{
      "date_range" => @range,
      "interval" => "hour",
      "compare" => "previous_period",
      "path_prefix" => "/docs",
      "goals" => [
        %{"name" => "s", "event" => "signup"},
        %{"name" => "p", "path" => "/pricing/**"}
      ],
      "filters" => [
        %{"scope" => "event", "prop" => "$browser", "op" => "eq", "value" => "Firefox"}
      ]
    },
    %{"date_range" => @range, "interval" => "week", "bots" => "only"}
  ]

  test "web tiles" do
    for q <- @web do
      Golden.check!("web", {q, @opts}, fn ->
        with {:ok, q2, prep, ctx} <- Web.prepare(q, @opts), do: Web.compile(q2, prep, ctx)
      end)
    end
  end

  test "realtime and release adoption" do
    {:ok, _, _} =
      Golden.check!("web", {:live, @opts}, fn ->
        Web.compile_live(%{"minutes" => 15, "limit" => 5}, @opts)
      end)

    q = %{"date_range" => @range, "interval" => "day", "limit" => 3}

    {:ok, _, _, _} =
      Golden.check!("web", {:releases, q, @opts}, fn -> Web.compile_releases(q, @opts) end)
  end

  @funnel %{
    "kind" => "funnel_correlation",
    "date_range" => %{"from" => "2026-03-01", "to" => "2026-03-07", "timezone" => "UTC"},
    "series" => [%{"event" => "c_a"}, %{"event" => "c_b"}],
    "funnel" => %{"window" => %{"value" => 1, "unit" => "day"}}
  }

  test "funnel correlation" do
    sampled = Map.merge(@funnel, %{"sampling" => 0.1, "correlation" => %{"min_users" => 1}})

    asts =
      for corr <- [
            %{"min_users" => 1},
            %{
              "type" => "properties",
              "props" => [
                %{"scope" => "event", "prop" => "$os"},
                %{"scope" => "user", "prop" => "plan"}
              ],
              "exclude_events" => ["x"]
            },
            %{"type" => "user_properties", "max_props" => 10}
          ],
          do: Map.put(@funnel, "correlation", corr)

    # every variant must compile: a silently dropped one would leave its SQL unpinned
    for ast <- asts ++ [sampled] do
      assert {:ok, _} =
               Golden.check!("correlation", {ast, @opts}, fn -> Query.compile(ast, @opts) end)
    end
  end

  test "sampled trends, funnels and paths" do
    for ast <- [
          %{
            "kind" => "trends",
            "date_range" => @range,
            "interval" => "day",
            "sampling" => 0.1,
            "series" => [%{"event" => "a", "math" => "total"}]
          },
          Map.merge(@funnel, %{"kind" => "funnel", "sampling" => 0.1}),
          %{"kind" => "paths", "date_range" => %{"from" => "-7d"}, "sampling" => 0.1}
        ] do
      {:ok, _} = Golden.check!("sampling", {ast, @opts}, fn -> Query.compile(ast, @opts) end)
    end
  end
end
