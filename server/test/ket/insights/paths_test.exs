defmodule Ket.Insights.PathsTest do
  # Executes compiled paths on ClickHouse (own migrated database, `readonly = 2` read pool) and checks the
  # exact per-level nodes and edges, hand-computed from the sessions below.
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

    F.events(fx, [
      # 2026-03-02. s1: /home /home signup /pricing (the repeat collapses)
      pv.("a1", 1, 1, "10:00:00", "/home"),
      pv.("a2", 1, 1, "10:01:00", "/home"),
      {"a3", 1, "signup", "2026-03-02 10:02:00", session: 1},
      pv.("a4", 1, 1, "10:03:00", "/pricing"),
      # s2: a loop /home /pricing /home /pricing
      pv.("b1", 2, 2, "10:00:00", "/home"),
      pv.("b2", 2, 2, "10:01:00", "/pricing"),
      pv.("b3", 2, 2, "10:02:00", "/home"),
      pv.("b4", 2, 2, "10:03:00", "/pricing"),
      # s3: /home signup, then a screen
      pv.("c1", 3, 3, "10:00:00", "/home"),
      {"c2", 3, "signup", "2026-03-02 10:01:00", session: 3},
      {"c3", 3, "$screen", "2026-03-02 10:02:00", session: 3, screen: "Main"},
      # s4: user 1 again, another session: signup only
      {"d1", 1, "signup", "2026-03-02 12:00:00", session: 4},
      # a bot session and another env's session
      {"e1", 4, "$pageview", "2026-03-02 10:00:00", session: 5, path: "/home", bot: 1},
      {"f1", 10, "$pageview", "2026-03-02 10:00:00",
       session: 6, path: "/home", env: F.other_env()},
      {"f2", 10, "signup", "2026-03-02 10:01:00", session: 6, env: F.other_env()},
      # 2026-03-04. no session: one path per canonical user; user 6 is merged into 5
      {"g1", 5, "a", "2026-03-04 10:00:00", []},
      {"g2", 5, "b", "2026-03-04 10:01:00", []},
      {"g3", 6, "c", "2026-03-04 10:02:00", []},
      # one user, two sessions: two paths
      {"h1", 7, "a", "2026-03-04 10:00:00", session: 20},
      {"h2", 7, "b", "2026-03-04 10:05:00", session: 21},
      # one session across two (unmerged) users: one path
      {"i1", 8, "x", "2026-03-04 10:00:00", session: 22},
      {"i2", 9, "y", "2026-03-04 10:01:00", session: 22}
    ])

    F.merge(fx, 6, 5)
    fx
  end

  defp run!(fx, paths, over \\ %{}, opts \\ []) do
    ast =
      Map.merge(
        %{
          "kind" => "paths",
          "date_range" => %{"from" => "2026-03-02", "to" => "2026-03-02", "timezone" => "UTC"},
          "paths" => paths
        },
        over
      )

    {:ok, r} =
      ast
      |> Insights.run(
        [env_id: F.env(), database: fx.db, canon_fn: fx.canon, conn: fx.r, now: @now] ++ opts
      )
      |> parity(ast)

    r
  end

  defp n(%{type: "event", name: x}), do: x
  defp n(%{type: "page", name: x}), do: "p" <> x
  defp n(%{type: "screen", name: x}), do: "s:" <> x
  defp n(%{type: "other"}), do: "$other"

  defp nodes(r), do: r.nodes |> Enum.map(&{&1.level, n(&1.node), &1.count}) |> Enum.sort()

  defp edges(r),
    do: r.edges |> Enum.map(&{&1.level, n(&1.source), n(&1.target), &1.count}) |> Enum.sort()

  test "branching, loops and repeats; screens and pages are nodes; bots and other envs excluded",
       fx do
    r = run!(fx, %{})
    assert r.kind == "paths" and r.steps == 5 and r.edge_limit == 50
    assert r.types == ~w(event page screen) and r.meta.plans == [:raw]

    assert nodes(r) == [
             {1, "p/home", 3},
             {1, "signup", 1},
             {2, "p/pricing", 1},
             {2, "signup", 2},
             {3, "p/home", 1},
             {3, "p/pricing", 1},
             {3, "s:Main", 1},
             {4, "p/pricing", 1}
           ]

    assert edges(r) == [
             {1, "p/home", "p/pricing", 1},
             {1, "p/home", "signup", 2},
             {2, "p/pricing", "p/home", 1},
             {2, "signup", "p/pricing", 1},
             {2, "signup", "s:Main", 1},
             {3, "p/home", "p/pricing", 1}
           ]

    assert {1, "p/home", 4} in nodes(run!(fx, %{}, %{"exclude_bots" => false}))

    other = run!(fx, %{}, %{}, env_id: F.other_env())
    assert nodes(other) == [{1, "p/home", 1}, {2, "signup", 1}]
    assert edges(other) == [{1, "p/home", "signup", 1}]
  end

  test "max steps cut the path; types drop nodes before repeats collapse", fx do
    r = run!(fx, %{"steps" => 2})
    assert Enum.all?(r.nodes, &(&1.level <= 2)) and Enum.all?(r.edges, &(&1.level == 1))
    assert length(r.edges) == 2

    r = run!(fx, %{"types" => ["page"]})
    # s1 /home /pricing, s2 the loop, s3 /home; s4 has no page
    assert nodes(r) == [
             {1, "p/home", 3},
             {2, "p/pricing", 2},
             {3, "p/home", 1},
             {4, "p/pricing", 1}
           ]

    assert edges(r) == [
             {1, "p/home", "p/pricing", 2},
             {2, "p/pricing", "p/home", 1},
             {3, "p/home", "p/pricing", 1}
           ]
  end

  test "start anchor: paths begin at the first start node", fx do
    r = run!(fx, %{"start" => %{"type" => "event", "name" => "signup"}})
    assert nodes(r) == [{1, "signup", 3}, {2, "p/pricing", 1}, {2, "s:Main", 1}]
    assert edges(r) == [{1, "signup", "p/pricing", 1}, {1, "signup", "s:Main", 1}]
  end

  test "end anchor: paths stop at the first end node; alone, the last steps up to it", fx do
    stop = %{"type" => "page", "name" => "/pricing"}
    r = run!(fx, %{"end" => stop})

    assert nodes(r) == [
             {1, "p/home", 2},
             {2, "p/pricing", 1},
             {2, "signup", 1},
             {3, "p/pricing", 1}
           ]

    assert edges(r) == [
             {1, "p/home", "p/pricing", 1},
             {1, "p/home", "signup", 1},
             {2, "signup", "p/pricing", 1}
           ]

    r = run!(fx, %{"end" => stop, "steps" => 2})
    assert nodes(r) == [{1, "p/home", 1}, {1, "signup", 1}, {2, "p/pricing", 2}]
    assert edges(r) == [{1, "p/home", "p/pricing", 1}, {1, "signup", "p/pricing", 1}]

    # start and end: s3 never reaches /pricing after signup, s4 neither
    r = run!(fx, %{"start" => %{"type" => "event", "name" => "signup"}, "end" => stop})
    assert nodes(r) == [{1, "signup", 1}, {2, "p/pricing", 1}]
  end

  test "edge limit folds the rest of each level into $other", fx do
    r = run!(fx, %{"edge_limit" => 1})

    assert nodes(r) == [
             {1, "$other", 1},
             {1, "p/home", 3},
             {2, "$other", 1},
             {2, "signup", 2},
             # ties break by node text: "p:/home" < "p:/pricing" < "s:Main"
             {3, "$other", 2},
             {3, "p/home", 1},
             {4, "p/pricing", 1}
           ]

    assert edges(r) == [
             {1, "$other", "$other", 1},
             {1, "p/home", "signup", 2},
             {2, "$other", "$other", 2},
             {2, "signup", "p/pricing", 1},
             {3, "p/home", "p/pricing", 1}
           ]
  end

  test "sessions bound paths; session-less events join per merged user", fx do
    r = run!(fx, %{}, %{"date_range" => %{"from" => "2026-03-04", "to" => "2026-03-04"}})

    # user 5 + merged 6: a b c; user 7: a | b (two sessions); session 22: x y (two users)
    assert nodes(r) == [
             {1, "a", 2},
             {1, "b", 1},
             {1, "x", 1},
             {2, "b", 1},
             {2, "y", 1},
             {3, "c", 1}
           ]

    assert edges(r) == [{1, "a", "b", 1}, {1, "x", "y", 1}, {2, "b", "c", 1}]
  end
end
