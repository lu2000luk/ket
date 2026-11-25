defmodule Ket.Insights.PathsMoreTest do
  # Paths options beyond 02 §10.3 (cleaning, wildcard groups, exclusions, per user, windows, edge weights,
  # drop-off, paths around a funnel) on real ClickHouse, with hand-computed nodes and edges.
  use Ket.AnalyticsCase

  alias Ket.Insights
  alias Ket.QueryFixture, as: F

  @now ~U[2026-04-10 12:00:00Z]

  setup_all do
    fx = F.setup_db()
    on_exit(fn -> F.drop(fx) end)

    pv = fn id, user, session, ts, path ->
      {id, user, "$pageview", "2026-03-02 " <> ts, session: session, path: path}
    end

    ev = fn id, user, e, ts -> {id, user, e, "2026-03-04 " <> ts, []} end

    F.events(fx, [
      # 03-02. s1 (u1): /product/1 /product/2 /cart?x=1 buy
      pv.("a1", 1, 1, "10:00:00", "/product/1"),
      pv.("a2", 1, 1, "10:01:00", "/product/2"),
      pv.("a3", 1, 1, "10:02:00", "/cart?x=1"),
      {"a4", 1, "buy", "2026-03-02 10:03:00", session: 1},
      # s2 (u2): /product/3 /cart?y=2 /checkout
      pv.("b1", 2, 2, "10:00:00", "/product/3"),
      pv.("b2", 2, 2, "10:05:00", "/cart?y=2"),
      pv.("b3", 2, 2, "10:20:00", "/checkout"),
      # s3 (u1 again): /help
      pv.("c1", 1, 3, "11:00:00", "/help"),
      {"o1", 1, "$pageview", "2026-03-02 10:00:00",
       session: 9, path: "/product/9", env: F.other_env()},
      # 03-04, around the funnel fs_a -> fs_b (1 h window)
      ev.("f1", 31, "fs_a", "10:00:00"),
      ev.("f2", 31, "x", "10:01:00"),
      ev.("f3", 31, "y", "10:02:00"),
      ev.("f4", 31, "fs_b", "10:03:00"),
      ev.("f5", 31, "z", "10:04:00"),
      ev.("g1", 32, "fs_a", "10:00:00"),
      ev.("g2", 32, "y", "10:01:00"),
      ev.("h1", 33, "fs_a", "10:00:00"),
      ev.("h2", 33, "fs_b", "10:10:00"),
      # merged: anonymous 35 starts, identified 36 converts
      ev.("m1", 35, "fs_a", "11:00:00"),
      ev.("m2", 36, "fs_b", "11:30:00")
    ])

    F.merge(fx, 35, 36)
    fx
  end

  @clean %{
    "cleaning" => [%{"regex" => "\\?.*$", "alias" => ""}],
    "groupings" => ["/product/*"]
  }

  defp run(fx, paths, over \\ %{}, opts \\ []) do
    ast =
      Map.merge(
        %{
          "kind" => "paths",
          "date_range" => %{"from" => "2026-03-02", "to" => "2026-03-02", "timezone" => "UTC"},
          "paths" => paths
        },
        over
      )

    ast
    |> Insights.run(
      [env_id: F.env(), database: fx.db, canon_fn: fx.canon, conn: fx.r, now: @now] ++ opts
    )
    |> parity(ast)
  end

  defp run!(fx, paths, over \\ %{}, opts \\ []) do
    {:ok, r} = run(fx, paths, over, opts)
    r
  end

  defp n(%{type: "event", name: x}), do: x
  defp n(%{type: "page", name: x}), do: x
  defp n(%{type: "other"}), do: "$other"

  defp nodes(r), do: r.nodes |> Enum.map(&{&1.level, n(&1.node), &1.count}) |> Enum.sort()
  defp drops(r), do: r.nodes |> Enum.map(&{&1.level, n(&1.node), &1.drop_off}) |> Enum.sort()

  defp edges(r),
    do: r.edges |> Enum.map(&{&1.level, n(&1.source), n(&1.target), &1.count}) |> Enum.sort()

  test "without cleaning every URL is its own node", fx do
    assert nodes(run!(fx, %{})) == [
             {1, "/help", 1},
             {1, "/product/1", 1},
             {1, "/product/3", 1},
             {2, "/cart?y=2", 1},
             {2, "/product/2", 1},
             {3, "/cart?x=1", 1},
             {3, "/checkout", 1},
             {4, "buy", 1}
           ]
  end

  test "cleaning rules and wildcard groups; drop-off per node", fx do
    r = run!(fx, @clean)

    assert nodes(r) == [
             {1, "/help", 1},
             {1, "/product/*", 2},
             {2, "/cart", 2},
             {3, "/checkout", 1},
             {3, "buy", 1}
           ]

    assert edges(r) == [
             {1, "/product/*", "/cart", 2},
             {2, "/cart", "/checkout", 1},
             {2, "/cart", "buy", 1}
           ]

    assert drops(r) == [
             {1, "/help", 1},
             {1, "/product/*", 0},
             {2, "/cart", 0},
             {3, "/checkout", 1},
             {3, "buy", 1}
           ]

    assert Enum.find(r.nodes, &(&1.node.name == "/cart")).continued == 2
    # a path cut by steps does not end at its last kept node
    assert drops(run!(fx, Map.put(@clean, "steps", 2))) == [
             {1, "/help", 1},
             {1, "/product/*", 0},
             {2, "/cart", 0}
           ]
  end

  test "excluded nodes are dropped before repeats collapse", fx do
    r = run!(fx, Map.put(@clean, "exclude", [%{"type" => "page", "name" => "/cart"}]))

    assert nodes(r) == [
             {1, "/help", 1},
             {1, "/product/*", 2},
             {2, "/checkout", 1},
             {2, "buy", 1}
           ]
  end

  test "per user: one path over the range", fx do
    r = run!(fx, Map.put(@clean, "per", "user"))
    assert r.per == "user"

    assert nodes(r) == [
             {1, "/product/*", 2},
             {2, "/cart", 2},
             {3, "/checkout", 1},
             {3, "buy", 1},
             {4, "/help", 1}
           ]
  end

  test "window: nodes within the time after the start, or before the end", fx do
    start = %{"type" => "page", "name" => "/product/*"}
    w = %{"value" => 3, "unit" => "minute"}
    r = run!(fx, Map.merge(@clean, %{"start" => start, "window" => w}))
    # s1: 10:00 10:02 10:03 inside; s2: /cart at 10:05 is outside
    assert nodes(r) == [{1, "/product/*", 2}, {2, "/cart", 1}, {3, "buy", 1}]
    assert drops(r) == [{1, "/product/*", 1}, {2, "/cart", 0}, {3, "buy", 1}]

    stop = %{"type" => "event", "name" => "buy"}

    r =
      run!(
        fx,
        Map.merge(@clean, %{"end" => stop, "window" => %{"value" => 2, "unit" => "minute"}})
      )

    # the /product/* run starts at 10:00, 3 minutes before buy
    assert nodes(r) == [{1, "/cart", 1}, {2, "buy", 1}]
  end

  test "edge weights bound the edges", fx do
    assert edges(run!(fx, Map.put(@clean, "min_edge_weight", 2))) == [
             {1, "/product/*", "/cart", 2}
           ]

    assert edges(run!(fx, Map.put(@clean, "max_edge_weight", 1))) == [
             {2, "/cart", "/checkout", 1},
             {2, "/cart", "buy", 1}
           ]

    assert {:error, %Ket.Error{}} =
             run(fx, Map.merge(@clean, %{"min_edge_weight" => 3, "max_edge_weight" => 2}))
  end

  test "cleaning patterns are bound params; a bad one is invalid input; other envs never leak",
       fx do
    evil = "x'); DROP TABLE #{fx.db}.events; --"
    rules = [%{"regex" => "zz' OR '1'='1", "alias" => evil}]
    r = run!(fx, %{"cleaning" => rules, "groupings" => [evil]})
    assert length(r.nodes) == 8

    assert {:error, %Ket.Error{code: :invalid_input}} =
             run(fx, %{"cleaning" => [%{"regex" => "(", "alias" => ""}]})

    assert nodes(run!(fx, @clean, %{}, env_id: F.other_env())) == [{1, "/product/*", 1}]
  end

  describe "around a funnel" do
    defp funnel_paths(fx, mode) do
      run!(
        fx,
        %{"funnel_step" => 1, "funnel_mode" => mode},
        %{
          "date_range" => %{"from" => "2026-03-04", "to" => "2026-03-04", "timezone" => "UTC"},
          "series" => [%{"event" => "fs_a"}, %{"event" => "fs_b"}],
          "funnel" => %{"window" => %{"value" => 1, "unit" => "hour"}}
        }
      )
    end

    test "between: from step k-1 to step k of the users who reached k; merged users are one",
         fx do
      r = funnel_paths(fx, "between")
      assert r.per == "user" and r.funnel_step == 1 and r.funnel_mode == "between"

      assert nodes(r) == [
               {1, "fs_a", 3},
               {2, "fs_b", 2},
               {2, "x", 1},
               {3, "y", 1},
               {4, "fs_b", 1}
             ]
    end

    test "dropoff, after and before", fx do
      assert nodes(funnel_paths(fx, "dropoff")) == [{1, "fs_a", 1}, {2, "y", 1}]
      assert nodes(funnel_paths(fx, "after")) == [{1, "fs_b", 3}, {2, "z", 1}]
      assert nodes(funnel_paths(fx, "before")) == nodes(funnel_paths(fx, "between"))
    end

    test "validation" do
      base = %{
        "kind" => "paths",
        "date_range" => %{"from" => "-7d"},
        "series" => [%{"event" => "a"}, %{"event" => "b"}]
      }

      opts = [env_id: F.env(), now: @now]

      for {over, msg} <- [
            {%{"paths" => %{"funnel_step" => 2}}, "funnel_step must be 1..1"},
            {%{"paths" => %{}}, "no series"},
            {%{"paths" => %{"funnel_step" => 1}, "series" => [%{"event" => "a"}]},
             "need its steps"}
          ] do
        assert {:error, %Ket.Error{message: m}} = Insights.run(Map.merge(base, over), opts)
        assert m =~ msg
      end
    end
  end
end
