defmodule Ket.Ops.DashboardRunTest do
  # 15 §5.8 (#284): batched tile runs. One request per view, one insights.web call for its web widgets, identical
  # calls shared, inline results within wait_ms and handles for the rest, stale-while-revalidate, the warm-up.
  # The tile Ops are replaced by a recording `call` (no ClickHouse); the widget calls are checked against every
  # Op's input schema instead.
  use Ket.RepoCase, async: false

  alias Ket.{Actor, Ops, Tenancy}
  alias Ket.Insights.{Async, TileCache, Views, Widgets}
  alias Ket.Ops.Dashboards.{Jobs, Run, Runner}
  alias Ket.Tenancy.{Member, Membership, ProjectGrant}

  setup do
    TileCache.clear()
    {:ok, org} = Tenancy.create_org(%{slug: "acme", name: "Acme"})
    {:ok, p} = Tenancy.create_project(%{org_id: org.id, slug: "app", name: "App"})

    {:ok, env} =
      Tenancy.create_environment(%{project_id: p.id, slug: "prod", name: "P", kind: :custom})

    actor = fn role, level ->
      mem = Repo.insert!(%Member{email: "m#{System.unique_integer([:positive])}@b.c"})

      if level == :org,
        do: Repo.insert!(%Membership{org_id: org.id, member_id: mem.id, role: role}),
        else: Repo.insert!(%ProjectGrant{project_id: p.id, member_id: mem.id, role: role})

      %Actor{kind: :member, id: mem.id, org_id: org.id, request_id: "req-1"}
    end

    %{
      org: org,
      p: p,
      env: env,
      owner: actor.("owner", :org),
      padmin: actor.("project_admin", :project)
    }
  end

  # records every tile call in the test process and answers with the call
  defp recorder(test \\ self()) do
    fn op, _actor, input ->
      send(test, {:called, op, input})
      {:ok, %{"op" => op}}
    end
  end

  defp run(c, who, params, opts) do
    Ops.run(
      "dashboards.run",
      Map.fetch!(c, who),
      Map.merge(%{"env_id" => c.env.id}, params),
      opts
    )
  end

  defp calls(acc \\ []) do
    receive do
      {:called, op, input} -> calls([{op, input} | acc])
    after
      0 -> Enum.reverse(acc)
    end
  end

  defp age_all,
    do:
      for(
        {k, r, at, size} <- :ets.tab2list(:ket_tile_cache),
        do: :ets.insert(:ket_tile_cache, {k, r, at - 61_000, size})
      )

  defp target(c),
    do: %{org_id: c.org.id, project_id: c.p.id, env_id: c.env.id, env: c.env}

  test "a 15-tile view runs in one request with one insights.web call", c do
    web = fn id, w, conf ->
      %{"id" => id, "type" => "widget", "widget" => w, "config" => conf, "w" => 6, "h" => 3}
    end

    tiles = [
      web.("kpis", "kpi_strip", %{"metrics" => ~w(visitors pageviews events ai_spend)}),
      web.("visitors", "kpi", %{"metric" => "visitors"}),
      web.("events", "kpi", %{"metric" => "events"}),
      web.("pages", "web.pages", %{"limit" => 10}),
      web.("entry", "web.entry_exit", %{"by" => "entry", "limit" => 20}),
      web.("exit", "web.entry_exit", %{"by" => "exit", "limit" => 10}),
      web.("sources", "web.sources", %{"by" => "referrers"}),
      web.("devices", "web.devices", %{"by" => "device"}),
      web.("locations", "web.locations", %{"by" => "country", "limit" => 50}),
      web.("vitals", "web.vitals", %{}),
      web.("goals", "web.goals", %{}),
      web.("live", "web.live", %{}),
      web.("top_events", "events.top", %{"limit" => 10}),
      web.("issues", "issues.top_unresolved", %{"limit" => 5}),
      %{"id" => "note", "type" => "text", "text" => "hi", "w" => 12, "h" => 1}
    ]

    assert {:ok, _} =
             Ops.run("dashboards.view_save", c.owner, %{
               "project_id" => c.p.id,
               "view_key" => "web",
               "scope" => "project",
               "tiles" => tiles
             })

    assert {:ok, out} = run(c, :owner, %{"id" => "web", "wait_ms" => 5000}, call: recorder())
    assert length(out.tiles) == 15
    made = calls()

    assert [{"insights.web", w}] = Enum.filter(made, &(elem(&1, 0) == "insights.web"))
    assert w["sections"] == ~w(goals overview pages series tables vitals)
    assert w["limit"] == 25
    assert w["compare"] == "previous_period"
    assert w["date_range"] == %{"from" => "-7d"}

    # the KPI strip's events and the events KPI share their two volume calls (current and previous period)
    assert length(Enum.filter(made, &(elem(&1, 0) == "events.volume"))) == 3
    assert length(made) == map_size(out.groups)
    assert Enum.all?(Map.values(out.groups), &(&1.status == "done"))

    by_id = Map.new(out.tiles, &{&1.id, &1.groups})
    web_gid = Enum.find_value(out.groups, fn {g, r} -> r.op == "insights.web" && g end)

    for id <- ~w(pages entry exit sources devices locations vitals goals visitors),
        do: assert(web_gid in by_id[id])

    assert web_gid in by_id["kpis"]
    # each group carries its call's input (the dashboard tells this period from the previous one)
    assert out.groups[web_gid].input["sections"] == w["sections"]
    assert by_id["note"] == []
    assert out.view_key == "web" and out.variables == %{"range" => "7d"}

    # tile_ids: only those tiles
    assert {:ok, %{tiles: [%{id: "issues"}]}} =
             run(c, :owner, %{"id" => "web", "tile_ids" => ["issues"], "refresh" => true},
               call: recorder()
             )

    assert [{"issues.list", %{"status" => "unresolved", "limit" => 5}}] = calls()
  end

  test "cache hit KPIs read ai_spend.cache, provider errors ai_status.get, recent flag changes a page",
       c do
    t = target(c)

    {_tiles, groups} =
      Runner.plan(
        [
          %{
            "id" => "hit",
            "type" => "widget",
            "widget" => "kpi",
            "config" => %{"metric" => "ai_cache_hit"},
            "w" => 3,
            "h" => 2
          },
          %{
            "id" => "errs",
            "type" => "widget",
            "widget" => "ai.errors_by_provider",
            "w" => 6,
            "h" => 4
          },
          %{
            "id" => "flags",
            "type" => "widget",
            "widget" => "flags.recent_changes",
            "config" => %{"limit" => 3},
            "w" => 6,
            "h" => 2
          }
        ],
        %{"range" => "7d"},
        t,
        DateTime.utc_now()
      )

    assert [
             %{op: "ai_spend.cache", input: cur},
             %{op: "ai_spend.cache", input: prev},
             %{op: "ai_status.get"},
             %{op: "flags.list", input: %{"limit" => 100}}
           ] = groups

    assert prev["to"] == cur["from"]
  end

  test "variables, locks and saved insights become each Op's input", c do
    {:ok, ins} =
      Ops.run("insights.create", c.owner, %{
        "project_id" => c.p.id,
        "name" => "Signups",
        "query" => %{
          "kind" => "trends",
          "series" => [%{"event" => "signup"}],
          "date_range" => %{"from" => "-30d"}
        }
      })

    {:ok, gone} =
      Ops.run("insights.create", c.owner, %{
        "project_id" => c.p.id,
        "name" => "Gone",
        "query" => %{
          "kind" => "trends",
          "series" => [%{"event" => "x"}],
          "date_range" => %{"from" => "-7d"}
        }
      })

    {:ok, d} =
      Ops.run("dashboards.create", c.owner, %{
        "project_id" => c.p.id,
        "name" => "Growth",
        "variables" => %{"range" => "30d"},
        "tiles" => [
          %{"id" => "a", "type" => "insight", "insight_id" => ins.id},
          %{
            "id" => "b",
            "type" => "insight",
            "insight_id" => ins.id,
            "lock" => %{"range" => "24h"}
          },
          %{"id" => "c", "type" => "insight", "insight_id" => ins.id},
          %{"id" => "gone", "type" => "insight", "insight_id" => gone.id}
        ]
      })

    # the insight is deleted after the dashboard was saved: its tile cannot run
    Repo.delete_all(from i in Ket.Insights.Saved, where: i.id == ^gone.id)

    filter = %{"scope" => "event", "prop" => "$os", "op" => "eq", "value" => "iOS"}

    assert {:ok, out} =
             run(c, :owner, %{"id" => d.id, "variables" => %{"filters" => [filter]}},
               call: recorder()
             )

    # groups run concurrently: find each call by its range
    assert [{"insights.query", _}, {"insights.query", _}] = made = calls()
    {_, a} = Enum.find(made, fn {_, i} -> i["date_range"]["from"] == "-30d" end)
    {_, b} = Enum.find(made, fn {_, i} -> i["date_range"]["from"] == "-24h" end)
    assert a["date_range"] == %{"from" => "-30d"} and a["interval"] == "day"
    assert a["filters"] == [filter] and a["env_id"] == c.env.id
    assert b["date_range"] == %{"from" => "-24h"} and b["interval"] == "hour"

    [ta, tb, tc, gone] = out.tiles
    assert ta.groups == tc.groups and ta.groups != tb.groups
    assert %{groups: [], error: %{code: :not_found}} = gone
    # a dashboard defaults to no swr and is not a view open
    assert out.view_key == nil
    assert Views.opened_since(~U[2000-01-01 00:00:00Z]) == []
  end

  test "groups not done within wait_ms come back as insights.query_result handles", c do
    test = self()

    slow = fn
      "issues.list", _actor, _input ->
        send(test, {:waiting, self()})

        receive do
          :go -> {:ok, %{"issues" => []}}
        end

      op, _actor, _input ->
        {:ok, %{"op" => op}}
    end

    assert {:ok, out} =
             run(c, :owner, %{"id" => "overview", "wait_ms" => 0, "refresh" => true}, call: slow)

    assert_receive {:waiting, pid}, 5000
    issues = Enum.find(Map.values(out.groups), &(&1.op == "issues.list"))
    assert %{status: "running", query_id: "qry_" <> _ = qid} = issues

    Phoenix.PubSub.subscribe(Ket.PubSub, "query:" <> qid)
    send(pid, :go)
    assert_receive {:query_done, ^qid, :done}, 5000

    assert {:ok, %{status: "done", result: %{"issues" => []}}} =
             Ops.run("insights.query_result", c.owner, %{"env_id" => c.env.id, "query_id" => qid})
  end

  test "a view returns stale results at once and refreshes them; hidden tiles stay out", c do
    assert {:ok, first} = run(c, :owner, %{"id" => "overview"}, call: recorder())
    assert first.hidden_tiles == 0
    n = length(calls())
    assert n > 0

    # fresh: nothing runs again
    assert {:ok, again} = run(c, :owner, %{"id" => "overview"}, call: recorder())
    assert calls() == []
    assert Enum.all?(Map.values(again.groups), &(&1.cached and not &1.stale))

    # without swr an entry past the 60 s freshness runs again and waits
    age_all()
    assert {:ok, nos} = run(c, :owner, %{"id" => "overview", "swr" => false}, call: recorder())
    assert Enum.all?(Map.values(nos.groups), &(not &1.stale and not &1.cached))
    assert length(calls()) == n

    # a view (swr by default) returns it at once as stale and refreshes it in the background
    age_all()
    assert {:ok, stale} = run(c, :owner, %{"id" => "overview"}, call: recorder())
    assert Enum.all?(Map.values(stale.groups), &(&1.status == "done" and &1.stale))
    for _ <- 1..n, do: assert_receive({:called, _, _}, 5000)

    # a project admin lacks audit:read: the activity tile is left out and nothing of it runs
    assert {:ok, pa} = run(c, :padmin, %{"id" => "overview", "refresh" => true}, call: recorder())
    assert pa.hidden_tiles == 1
    refute Enum.any?(pa.tiles, &(&1.id == "activity"))
    refute Enum.any?(calls(), &(elem(&1, 0) == "audit.list"))
  end

  test "callers with other permissions never share cache entries", c do
    assert {:ok, _} = run(c, :owner, %{"id" => "overview"}, call: recorder())
    assert calls() != []

    # the project admin lacks audit:read: another fingerprint, so nothing the owner cached is served to them
    assert {:ok, pa} = run(c, :padmin, %{"id" => "overview"}, call: recorder())
    assert map_size(pa.groups) > 0
    refute Enum.any?(Map.values(pa.groups), & &1.cached)
    assert length(calls()) == map_size(pa.groups)
  end

  test "a cached raw SQL tile still writes the caller's sensitive-read audit row", c do
    {:ok, d} =
      Ops.run("dashboards.create", c.owner, %{
        "project_id" => c.p.id,
        "name" => "Raw",
        "tiles" => [
          %{"id" => "s", "type" => "query", "query" => %{"kind" => "sql", "query" => "SELECT 1"}}
        ]
      })

    assert {:ok, _} = run(c, :owner, %{"id" => d.id}, call: recorder())
    assert [{"sql.query", _}] = calls()
    assert {:ok, again} = run(c, :owner, %{"id" => d.id}, call: recorder())
    assert calls() == []
    assert [%{op: "sql.query", cached: true}] = Map.values(again.groups)

    assert [entry] =
             Repo.all(from e in Ket.Audit.Entry, where: e.op == "read:sql.query")

    assert entry.actor_id == c.owner.id and entry.env_id == c.env.id
    assert entry.changes["outcome"] == [nil, "cached"]

    assert entry.changes["query_sha256"] ==
             [nil, :crypto.hash(:sha256, "SELECT 1") |> Base.encode16(case: :lower)]
  end

  test "handles open only for groups still running at wait_ms, so a full handle cap does not fail fast groups",
       c do
    ids = for _ <- 1..200, do: elem(Async.open(c.env.id, :insights), 1)
    on_exit(fn -> Enum.each(ids, &Async.drop/1) end)

    assert {:ok, out} =
             run(c, :owner, %{"id" => "overview", "wait_ms" => 5000, "refresh" => true},
               call: recorder()
             )

    assert map_size(out.groups) > 0
    assert Enum.all?(Map.values(out.groups), &(&1.status == "done"))
  end

  test "warm-up: views opened in the last 7 days are run as the system, staggered", c do
    assert {:ok, _} = run(c, :owner, %{"id" => "overview"}, call: recorder())
    _ = calls()

    assert [{p, env, "overview"}] =
             Views.opened_since(DateTime.add(DateTime.utc_now(), -7 * 86_400))

    assert {p, env} == {c.p.id, c.env.id}

    opts = Ket.Jobs.options(false, Ket.Application.jobs())
    start_supervised!({Oban, Keyword.put(opts, :testing, :manual)})
    assert Jobs.WarmViews.enqueue(DateTime.utc_now()) == 1
    assert [%{worker: "Ket.Ops.Dashboards.Jobs.WarmView", queue: "rollups"}] = Repo.all(Oban.Job)
    # 8 days later the open is too old
    assert Jobs.WarmViews.enqueue(DateTime.add(DateTime.utc_now(), 8 * 86_400)) == 0

    TileCache.clear()
    system = %Actor{kind: :system, id: "views:warm", org_id: c.org.id, request_id: "warm"}
    assert {:ok, groups} = Run.warm(system, c.p.id, c.env.id, "overview", recorder())
    assert map_size(groups) > 0
    for _ <- 1..map_size(groups), do: assert_receive({:called, _, _}, 5000)
  end

  test "insights.web sections run only their statements and shape only their parts" do
    assert Ket.Query.Web.kinds(%{goals: [], sections: nil}) |> length() == 8

    assert Ket.Query.Web.kinds(%{goals: [], sections: ["pages", "vitals"]}) == [
             :web_pages,
             :web_vitals
           ]

    assert Ket.Query.Web.kinds(%{goals: [%{name: "g", event: "x"}], sections: ["goals"]}) ==
             [:web_overview, :web_goals]

    pages = %Ket.Query.Compiled{kind: :web_pages, period: :current, plans: [:raw]}
    res = %Ket.Query.Result{rows: [["/", 3, 5]], meta: %{query_ms: 4}}

    shaped =
      Ket.Insights.Web.shape(%{compare: nil, goals: []}, %{interval: "day", timezone: "UTC"}, [
        {pages, res}
      ])

    assert shaped.overview == %{} and shaped.series == []
    assert shaped.tables == %{pages: [%{value: "/", visitors: 3, pageviews: 5}]}
    refute Map.has_key?(shaped, :vitals) or Map.has_key?(shaped, :engagement)
  end

  test "every catalog widget's calls fit their Op's input", c do
    t = target(c)
    w = Runner.window(%{"range" => "7d"}, %{}, DateTime.utc_now())

    configs = %{
      "kpi" => %{"metric" => "events"},
      "ai.spend_by" => %{"by" => "model"},
      "web.entry_exit" => %{"by" => "exit", "limit" => 50}
    }

    calls =
      for %{key: key} <- Widgets.all(),
          call <- Runner.widget_calls(key, configs[key] || %{}, w, {%{}, t}),
          do: {key, call}

    keys = calls |> Enum.map(&elem(&1, 0)) |> Enum.uniq()
    assert Enum.sort(keys) == Widgets.all() |> Enum.map(& &1.key) |> Enum.sort()

    for {key, {op, input}} <- calls do
      assert {:ok, %{input: mod}} = Ops.fetch(op), "#{key}: #{op} is not an Op"

      assert {:ok, _} = OpenApiSpex.cast_value(input, mod.schema()),
             "#{key}: #{op} input #{inspect(input)} does not fit"
    end

    # a dashboard may be in minutes or years, imported numbers may not
    for {i, expected} <- [{"minute", "hour"}, {"year", "month"}],
        key <- ["cap.overview", "uptime.monitors"] do
      calls = Runner.widget_calls(key, %{}, %{w | interval: i}, {%{}, t})
      assert [^expected] = for({_, %{"interval" => got}} <- calls, do: got)
    end

    # the KPI strip of every metric
    for m <- Widgets.kpis() do
      assert [_ | _] = Runner.widget_calls("kpi", %{"metric" => m}, w, {%{}, t}),
             "kpi #{m} has no calls"
    end
  end
end
