defmodule Ket.Messaging.BroadcastStatsTest do
  # Broadcast stats (#420, 22 §6): goldens from fixture deliveries and events on every analytics backend: machine
  # opens excluded by default (and included on request), clicks per link, hard and soft bounces, complaints,
  # unsubscribes attributed through tokens, suppressions, goal conversions and revenue in the window (the goal's KEX
  # applied per event), holdout lift, the series, broadcasts.stats and broadcasts.export_stats.
  use Ket.AnalyticsCase, repo: true

  alias Ket.Messaging.{AudienceLists, BroadcastRun, Journey}
  alias Ket.Messaging.Broadcasts.Stats
  alias Ket.Ops
  alias Ket.QueryFixture, as: F
  alias Ket.Test.ConnectorsFixture

  @day 86_400_000

  setup_all do
    fx = F.setup_db()
    cfg = [ch: fx.w, database: fx.db, canon_fn: fx.canon]
    Application.put_env(:ket, AudienceLists, cfg)

    on_exit(fn ->
      Application.delete_env(:ket, AudienceLists)
      F.drop(fx)
    end)

    %{fx: fx}
  end

  setup ctx do
    c = ConnectorsFixture.tenancy()
    previous = Application.get_env(:ket, Ket.Messaging.Journeys)

    Application.put_env(:ket, Ket.Messaging.Journeys,
      profiles: fn _env, _usr -> %{props: %{}, counts: %{}, cohorts: []} end
    )

    on_exit(fn ->
      if previous,
        do: Application.put_env(:ket, Ket.Messaging.Journeys, previous),
        else: Application.delete_env(:ket, Ket.Messaging.Journeys)
    end)

    at = DateTime.utc_now() |> DateTime.add(-2, :day) |> DateTime.truncate(:second)
    at = %{at | minute: 0, second: 0}

    j =
      Repo.insert!(%Journey{
        id: Ket.ID.generate("jrn"),
        project_id: c.project,
        env_id: c.env,
        key: "promo",
        name: "Promo",
        kind: "broadcast",
        status: "live",
        draft: %{}
      })

    Map.merge(c, %{fx: ctx.fx, at: at, j: j, envu: uuid(c.env, "env")})
  end

  defp uuid(id, prefix) do
    {:ok, bin} = Ket.ID.decode(id, prefix)
    Ecto.UUID.load!(bin)
  end

  defp run!(c, goal, n \\ 1) do
    Repo.insert!(%BroadcastRun{
      id: Ket.ID.generate("bcr"),
      env_id: c.env,
      journey_id: c.j.id,
      run: n,
      version: 1,
      status: "completed",
      at: %{c.at | microsecond: {0, 6}},
      completed_at: %{c.at | microsecond: {0, 6}},
      config: %{
        "variants" => [
          %{"key" => "a", "name" => "Short", "weight" => 50_000, "content" => %{}},
          %{"key" => "b", "name" => "Long", "weight" => 50_000, "content" => %{}}
        ],
        "ab" => %{"mode" => "split", "metric" => "click_rate"},
        "holdout" => %{"fraction" => 20_000},
        "goal" => goal
      },
      counts: %{
        "recipients" => 10,
        "phases" => %{"all" => 8, "holdout" => 2},
        "variants" => %{"a" => 4, "b" => 4}
      }
    })
  end

  # users 1–4 get variant a, 5–8 variant b, 9–10 are the holdout
  defp seed!(c, r) do
    seed_recipients!(c, r)
    seed_events!(c, r)
  end

  defp seed_recipients!(c, r) do
    run = Ecto.UUID.dump!(uuid(r.id, "bcr"))
    env = Ecto.UUID.dump!(c.envu)
    jrn = Ecto.UUID.dump!(uuid(c.j.id, "jrn"))

    recipients =
      for n <- 1..10 do
        {phase, variant} =
          cond do
            n <= 4 -> {"all", "a"}
            n <= 8 -> {"all", "b"}
            true -> {"holdout", ""}
          end

        [env, run, jrn, Ecto.UUID.dump!(F.uuid(n)), phase, variant, c.at, c.at, 400]
      end

    F.insert(
      c.fx,
      "broadcast_recipients",
      ~w(env_id run_id journey_id user_id phase variant slot_at planned_at
      retention_days),
      recipients
    )
  end

  defp seed_events!(c, r) do
    run = Ecto.UUID.dump!(uuid(r.id, "bcr"))
    env = Ecto.UUID.dump!(c.envu)

    # {user, variant, [{status, reason, minutes after the slot, link_index, machine_open}]}
    sends = [
      {1, "a",
       [{"sent", "", 0, 0, false}, {"delivered", "", 1, 0, false}, {"opened", "", 1, 0, true}]},
      {2, "a",
       [
         {"sent", "", 0, 0, false},
         {"delivered", "", 1, 0, false},
         {"opened", "", 5, 0, false},
         {"clicked", "", 6, 1, false},
         {"clicked", "", 7, 1, false},
         {"clicked", "", 8, 2, false}
       ]},
      {3, "a", [{"sent", "", 0, 0, false}, {"bounced", "hard", 1, 0, false}]},
      {4, "a",
       [
         {"sent", "", 0, 0, false},
         {"delivered", "", 1, 0, false},
         {"opened", "", 10, 0, false},
         {"opened", "", 20, 0, false},
         {"unsubscribed", "one_click", 30, 0, false}
       ]},
      {5, "b",
       [{"sent", "", 0, 0, false}, {"delivered", "", 1, 0, false}, {"clicked", "", 9, 1, false}]},
      {6, "b", [{"sent", "", 0, 0, false}, {"bounced", "soft", 1, 0, false}]},
      {7, "b",
       [
         {"sent", "", 0, 0, false},
         {"delivered", "", 1, 0, false},
         {"complained", "", 70, 0, false}
       ]},
      {8, "b", [{"suppressed", "consent", 0, 0, false}]}
    ]

    rows =
      for {n, v, steps} <- sends, {status, reason, min, link, machine} <- steps do
        dlv = :crypto.hash(:md5, "#{r.id}.#{n}")

        [
          env,
          DateTime.add(c.at, min, :minute),
          dlv,
          Ecto.UUID.dump!(F.uuid(n)),
          "email",
          status,
          reason,
          "news",
          "broadcast",
          run,
          v,
          link,
          machine,
          400
        ]
      end

    F.insert(
      c.fx,
      "deliveries",
      ~w(env_id ts delivery_id user_id channel status reason topic source run_id variant link_index machine_open
         retention_days),
      rows
    )

    ts = fn h ->
      c.at |> DateTime.add(h * 60, :minute) |> Calendar.strftime("%Y-%m-%d %H:%M:%S")
    end

    F.events(c.fx, [
      {"g1", 1, "purchase", ts.(-1), env: c.envu, props: %{"amount" => 5.5}},
      {"g2", 2, "purchase", ts.(1), env: c.envu, props: %{"amount" => 30.5}},
      {"g5", 5, "purchase", ts.(2), env: c.envu, props: %{"amount" => 50.5}},
      {"g5b", 5, "purchase", ts.(25), env: c.envu, props: %{"amount" => 99.5}},
      {"g9", 9, "purchase", ts.(3), env: c.envu, props: %{"amount" => 10.5}}
    ])
  end

  @goal %{"event" => "purchase", "within_ms" => @day, "revenue" => "properties.amount"}

  test "stats goldens: variants, machine opens, links, bounces, unsubscribes, goals and lift",
       c do
    r = run!(c, @goal)
    seed!(c, r)

    {:ok, s} = Stats.run(r)
    by = Map.new(s.groups, &{&1.key, &1})

    assert Map.take(by["a"], [
             :sent,
             :delivered,
             :opens,
             :machine_opens,
             :opens_total,
             :machine_opens_total,
             :clicks,
             :clicks_total,
             :bounces_hard,
             :bounces_soft,
             :complaints,
             :unsubscribes,
             :goals,
             :recipients
           ]) == %{
             sent: 4,
             delivered: 3,
             opens: 2,
             machine_opens: 1,
             opens_total: 3,
             machine_opens_total: 1,
             clicks: 1,
             clicks_total: 3,
             bounces_hard: 1,
             bounces_soft: 0,
             complaints: 0,
             unsubscribes: 1,
             goals: 1,
             recipients: 4
           }

    assert Map.take(by["b"], [
             :sent,
             :delivered,
             :opens,
             :clicks,
             :bounces_soft,
             :complaints,
             :goals
           ]) ==
             %{
               sent: 3,
               delivered: 2,
               opens: 1,
               clicks: 1,
               bounces_soft: 1,
               complaints: 1,
               goals: 1
             }

    assert by["a"].name == "Short" and by["a"].open_rate == Float.round(2 / 3, 6)
    assert by["a"].revenue == 30.5 and by["b"].revenue == 50.5
    assert by["a"].goal_rate == 0.25 and by["a"].revenue_per_recipient == 7.625
    assert by["a"].metric == "click_rate"
    assert_in_delta by["a"].prob_best + by["b"].prob_best, 1.0, 1.0e-6
    assert [lo, hi] = by["a"].open_rate_ci
    assert lo < by["a"].open_rate and by["a"].open_rate < hi

    assert Map.take(s.totals, [:sent, :delivered, :opens, :machine_opens, :clicks, :goals]) ==
             %{sent: 7, delivered: 5, opens: 3, machine_opens: 1, clicks: 2, goals: 2}

    assert s.recipients == 10 and s.holdout == 2
    assert s.suppressed == %{"consent" => 1}
    assert s.unsubscribes_by == [%{topic: "news", source: "one_click", count: 1}]

    links = Enum.map(s.links, &{&1.variant, &1.index, &1.clicks, &1.unique_clicks, &1.share})

    assert links == [
             {"a", 1, 2, 1, Float.round(2 / 3, 6)},
             {"a", 2, 1, 1, Float.round(1 / 3, 6)},
             {"b", 1, 1, 1, 1.0}
           ]

    # the holdout converted at 1/2, the sent recipients at 2/8
    assert %{
             holdout_goal_rate: 0.5,
             sent_goal_rate: 0.25,
             lift: -0.5,
             sent_goals: 2,
             holdout_goals: 1
           } =
             s.lift

    assert s.goal.where_applied

    assert [%{interval: "hour", sent: 7} | _] = s.series
    # clicks per bucket count deliveries: u2's three clicks and u5's one fall in the first hour
    assert Enum.sum(Enum.map(s.series, & &1.clicks)) == 2
    assert Enum.all?(s.series, &(&1.interval == "hour"))

    # machine opens on request; channel grouping
    {:ok, m} = Stats.run(r, machine_opens: true, group_by: "channel", series: false)
    assert [%{key: "email", opens: 4, sent: 7}] = m.groups
    assert m.machine_opens_included and m.series == []
  end

  test "the goal's KEX applies per event", c do
    r = run!(c, Map.put(@goal, "where", "event.props.amount > 40"))
    seed!(c, r)

    {:ok, s} = Stats.run(r, series: false)
    by = Map.new(s.groups, &{&1.key, &1})
    assert {by["a"].goals, by["b"].goals, by["b"].revenue} == {0, 1, 50.5}
    assert s.goal.where_applied and s.lift.holdout_goals == 0 and s.lift.lift == nil
  end

  test "broadcasts.stats and broadcasts.export_stats", c do
    r = run!(c, @goal)
    seed!(c, r)

    {:ok, out} = Ops.run("broadcasts.stats", c.admin, %{env_id: c.env, id: "promo", run: r.id})
    assert out.run_id == r.id and length(out.groups) == 2

    {:ok, x} =
      Ops.run("broadcasts.export_stats", c.admin, %{env_id: c.env, id: "promo", format: "csv"})

    assert x.name == "promo-run-1.csv" and x.content_type == "text/csv" and x.bytes > 0

    assert {:ok, %{source: %{"kind" => "broadcast_file"}}} =
             Ket.Pipelines.get_adhoc(target(c), x.export_id)

    {:ok, x} = Ops.run("broadcasts.export_stats", c.admin, %{env_id: c.env, id: "promo"})
    assert String.ends_with?(x.name, ".xlsx") and x.rows > 0

    assert {:error, %{code: :invalid_input}} =
             Ops.run("broadcasts.stats", c.admin, %{env_id: c.env, id: "promo", run: "nope"})
  end

  test "probability to be best over time and the list's light stats (#421)", c do
    r = run!(c, @goal)
    seed!(c, r)

    {:ok, s} = Stats.run(r)
    by = Map.new(s.groups, &{&1.key, &1})
    # one point per series bucket; the last one sees every count, like the groups' probabilities
    assert length(s.prob_series) == length(s.series)
    assert %{probs: %{"a" => pa, "b" => pb}} = List.last(s.prob_series)
    assert_in_delta pa + pb, 1.0, 1.0e-6
    assert_in_delta pa, by["a"].prob_best, 1.0e-6

    {:ok, ch} = Stats.run(r, group_by: "channel")
    assert ch.prob_series == []

    assert {:ok, %{} = none} = Stats.summaries(c.env, [])
    assert none == %{}

    {:ok, sum} = Stats.summaries(c.env, [r.id])
    assert sum[r.id] == %{delivered: 5, clicks: 2, click_rate: 0.4, goals: 2, goal_rate: 0.25}

    # review g421 #1: several runs' goals in one query (each with its own event window), a KEX goal on its own;
    # the numbers match the run page's
    short = run!(c, %{@goal | "within_ms" => 5_400_000}, 2)
    kex = run!(c, Map.put(@goal, "where", "event.props.amount > 40"), 3)
    none = run!(c, nil, 4)
    Enum.each([short, kex, none], &seed_recipients!(c, &1))

    {:ok, many} = Stats.summaries(c.env, [r.id, short.id, kex.id, none.id])
    assert many[r.id] == sum[r.id]

    assert many[short.id] == %{
             delivered: 0,
             clicks: 0,
             click_rate: 0.0,
             goals: 1,
             goal_rate: 0.125
           }

    assert many[kex.id] == %{delivered: 0, clicks: 0, click_rate: 0.0, goals: 1, goal_rate: 0.125}
    assert many[none.id] == %{delivered: 0, clicks: 0, click_rate: 0.0}

    for x <- [short, kex] do
      {:ok, s} = Stats.run(x, series: false)
      assert s.totals.goals == many[x.id].goals
    end

    # broadcasts.list with stats: the latest send_broadcast run's numbers on the row
    Repo.update!(Ecto.Changeset.change(c.j, last_run: %{"run" => 1, "run_id" => r.id}))
    {:ok, out} = Ops.run("broadcasts.list", c.admin, %{env_id: c.env, stats: true})
    assert [%{run: %{"stats" => %{delivered: 5, goal_rate: 0.25}}}] = out.broadcasts
    {:ok, plain} = Ops.run("broadcasts.list", c.admin, %{env_id: c.env})
    refute Map.has_key?(hd(plain.broadcasts).run, "stats")

    # the run page reads one run by id
    run_id = r.id
    {:ok, one} = Ops.run("broadcasts.runs", c.admin, %{env_id: c.env, id: c.j.id, run: r.id})
    assert %{runs: [%{id: ^run_id}], next: nil} = one
  end

  defp target(c), do: %{org_id: c.org, project_id: c.project, env_id: c.env}
end
