defmodule Ket.Cloudflare.MetricsTest do
  # #585 (28 §15.1–§15.3): tracked workers and zones, their monitors and states, the poller's windows, budget and
  # limits, and the Ops, against Ket.Test.FakeCloudflare. Node-global app env: not async.
  use Ket.RepoCase, async: false

  alias Ket.{Actor, Error, Integrations, Ops, Tenancy}
  alias Ket.Cloudflare.{Poller, Workers}
  alias Ket.Integrations.Integration
  alias Ket.Krm.{IngestState, Monitor}
  alias Ket.Tenancy.{Member, Membership}
  alias Ket.Test.FakeCloudflare

  @m 60_000
  @hour 3_600_000
  @day 86_400_000

  setup do
    saved = Application.get_env(:ket, Ket.Cloudflare, [])
    fake = FakeCloudflare.start()

    Application.put_env(
      :ket,
      Ket.Cloudflare,
      Keyword.merge(saved, api_url: fake.url, allow_hosts: ["127.0.0.1"])
    )

    on_exit(fn ->
      FakeCloudflare.stop(fake)
      Application.put_env(:ket, Ket.Cloudflare, saved)
    end)

    IngestState.reset()
    token = "cfut_" <> Base.encode16(:crypto.strong_rand_bytes(20), case: :lower)
    FakeCloudflare.put_token(fake, token, accounts: [{"acc-1", "Shop"}, {"acc-2", "Lab"}])

    {:ok, org} = Tenancy.create_org(%{slug: "acme", name: "Acme"})
    {:ok, prj} = Tenancy.create_project(%{org_id: org.id, slug: "app", name: "App"})
    [env, env2] = for s <- ~w(prod stage), do: env!(prj, s)
    m = Repo.insert!(%Member{email: "o@b.c"})
    Repo.insert!(%Membership{org_id: org.id, member_id: m.id, role: "owner"})

    # {script or zone, minute} => %{status => requests}
    world = start_supervised!({Agent, fn -> %{} end})
    minutes = &rows(world, &1, @m, "datetimeMinute")
    hours = &rows(world, &1, @hour, "datetimeHour")

    for {name, fun} <- [
          {"KetWorkers", minutes},
          {"KetWorkersHourly", hours},
          {"KetWorkersLatency", &latency(minutes.(&1))},
          {"KetWorkersLatencyHourly", &latency(hours.(&1))},
          {"KetZoneRequests", minutes}
        ],
        do: FakeCloudflare.respond(fake, name, fun)

    c = %{
      fake: fake,
      token: token,
      org: org.id,
      env: env.id,
      env2: env2.id,
      world: world,
      owner: %Actor{kind: :member, id: m.id, org_id: org.id, request_id: "r1"},
      now: div(System.system_time(:millisecond), @m) * @m
    }

    {:ok, %{connection: conn}} =
      op(c, "cloudflare.connect", %{token: token, env_id: env.id, account_ids: ["acc-1"]})

    Map.put(c, :id, conn.id)
  end

  defp env!(prj, slug) do
    {:ok, e} =
      Tenancy.create_environment(%{project_id: prj.id, slug: slug, name: slug, kind: :custom})

    e
  end

  defp op(c, name, input), do: Ops.run(name, c.owner, Map.put(input, :org_id, c.org))

  defp track(c, attrs \\ %{}) do
    op(
      c,
      "cloudflare_workers.track",
      Map.merge(%{id: "cloudflare", script: "shop-api", backfill_days: 0}, attrs)
    )
  end

  # --- the fake world

  defp put(c, name, ago, statuses),
    do: Agent.update(c.world, &Map.put(&1, {name, div(c.now, @m) - ago}, statuses))

  defp rows(world, vars, step, time) do
    {:ok, since, _} = DateTime.from_iso8601(vars["since"])
    {:ok, until, _} = DateTime.from_iso8601(vars["until"])
    names = vars["scripts"] || [vars["zone"]]

    for {{name, minute}, statuses} <- Agent.get(world, & &1),
        name in names,
        ts = minute * @m,
        ts >= DateTime.to_unix(since, :millisecond) and ts < DateTime.to_unix(until, :millisecond),
        {status, n} <- statuses,
        reduce: %{} do
      acc -> Map.update(acc, {name, div(ts, step) * step, status}, n, &(&1 + n))
    end
    |> Enum.map(fn {{name, ts, status}, n} ->
      failed = if status == "scriptThrewException", do: n, else: 0
      at = ts |> div(1000) |> DateTime.from_unix!() |> DateTime.to_iso8601()

      %{
        "count" => n,
        "dimensions" => %{
          time => at,
          "scriptName" => name,
          "status" => status,
          "edgeResponseStatus" => status
        },
        "sum" => %{"requests" => n, "errors" => failed, "subrequests" => 0}
      }
    end)
  end

  defp latency(rows) do
    for r <- Enum.uniq_by(rows, & &1["dimensions"]["scriptName"]) do
      quantiles = %{
        "cpuTimeP50" => 900,
        "cpuTimeP99" => 4000,
        "wallTimeP50" => 5000,
        "wallTimeP99" => 90_000
      }

      Map.put(r, "quantiles", quantiles)
    end
  end

  # --- polls

  defp poll(c, after_s \\ 0, opts \\ []) do
    me = self()

    sink = fn env_id, entries ->
      send(me, {:wal, env_id, entries})
      :ok
    end

    Poller.poll(c.id, c.now + after_s * 1000, Keyword.merge([sink: sink, force: true], opts))
  end

  # the stored points: the last write of a series' minute wins, as the replace key does
  defp stored(acc \\ %{}) do
    receive do
      {:wal, env_id, entries} ->
        for({:krm_sample, s} <- entries, do: {{env_id, s.metric, s.labels, s.ts}, s.value})
        |> Enum.into(acc)
        |> stored()
    after
      0 -> acc
    end
  end

  defp total(stored, metric, labels \\ %{}) do
    stored
    |> Enum.filter(fn {{_, m, l, _}, _} ->
      m == metric and Map.take(l, Map.keys(labels)) == labels
    end)
    |> Enum.group_by(fn {{e, m, l, _}, _} -> {e, m, l} end)
    |> Enum.map(fn {_, points} ->
      points |> Enum.max_by(fn {{_, _, _, ts}, _} -> ts end) |> elem(1)
    end)
    |> Enum.sum()
  end

  defp monitor(c, name \\ "cf.shop-api"),
    do: Repo.one(from m in Monitor, where: m.name == ^name and m.org_id == ^c.org)

  defp install(c), do: Repo.get!(Integration, c.id)
  defp state(c), do: install(c).cursor["metrics"]

  # --------------------------------------------------------------------------------------------------------------------

  describe "tracked workers" do
    test "a tracked worker gets a monitor and its metrics; the view shows both", c do
      assert {:ok, %{account_id: "acc-1", script: "shop-api", monitor_id: nil, backfill: nil}} =
               track(c)

      put(c, "shop-api", 5, %{"success" => 90, "scriptThrewException" => 1})
      put(c, "shop-api", 4, %{"success" => 9})
      assert {:ok, %{errors: errors, stopped: false}} = poll(c)
      assert errors == %{}

      m = monitor(c)

      assert %{
               platform: "cloudflare",
               state: "online",
               env_id: env,
               group_key: "cloudflare:acc-1"
             } = m

      assert env == c.env

      assert %{"script_name" => "shop-api", "account_id" => "acc-1", "kind" => "worker"} =
               m.platform_ref

      s = stored()
      assert total(s, "cloudflare.worker.requests") == 100
      assert total(s, "cloudflare.worker.requests", %{"cloudflare.status" => "success"}) == 99
      assert total(s, "cloudflare.worker.errors") == 1
      assert total(s, "cloudflare.worker.cpu_time", %{"quantile" => "0.99"}) == 4000

      assert {:ok, view} = op(c, "cloudflare_metrics.streams", %{id: c.id})
      assert [%{monitor: "cf.shop-api", present: true, error_ratio: 0.01} = w] = view.workers
      assert w.monitor_id == m.id and w.watermark != nil
      assert Enum.map(view.streams, & &1.name) == ["workers", "scripts", "usage"]
      # two queries each five minutes and one an hour
      assert %{limit: 300, share: 0.3, planned: 2.1} = view.budget
      refute view.throttled

      # a stream is not due again before its interval
      assert {:ok, %{ran: []}} = poll(c, 60, force: false)
      assert {:ok, %{ran: ["workers"]}} = poll(c, 300, force: false)
    end

    test "a minute Cloudflare corrects replaces the earlier point", c do
      {:ok, _} = track(c)
      put(c, "shop-api", 3, %{"success" => 10})
      {:ok, _} = poll(c)
      before = stored()
      assert total(before, "cloudflare.worker.requests") == 10

      put(c, "shop-api", 3, %{"success" => 25})
      put(c, "shop-api", 1, %{"success" => 5})
      {:ok, _} = poll(c, 300)
      s = stored(before)
      assert total(s, "cloudflare.worker.requests") == 30
      # one point per minute: the late one took the place of the old one
      ts = for {{_, "cloudflare.worker.requests", _, ts}, _} <- s, do: ts
      assert ts == Enum.uniq(ts)
    end

    test "tracking checks the name, the account and the limit; again changes the settings", c do
      assert {:error, %Error{code: :not_found, details: %{reason: "unknown_worker"}} = e} =
               track(c, %{script: "shop-apo"})

      assert e.message =~ "Close names: shop-api"

      # two accounts: which one?
      {:ok, _} =
        op(c, "cloudflare.connect", %{id: c.id, token: c.token, account_ids: ["acc-1", "acc-2"]})

      assert {:error, %Error{details: %{reason: "account_needed"}}} = track(c)

      assert {:error, %Error{details: %{reason: "unknown_account"}}} =
               track(c, %{account_id: "acc-9"})

      assert {:ok, %{error_ratio_limit: 0.05}} = track(c, %{account_id: "acc-1"})

      assert {:ok, %{error_ratio_limit: 0.2, backfill: nil}} =
               track(c, %{account_id: "acc-1", error_ratio: 0.2, backfill_days: 7})

      saved = Application.get_env(:ket, :boot, [])
      on_exit(fn -> Application.put_env(:ket, :boot, saved) end)
      Application.put_env(:ket, :boot, Keyword.put(saved, :cloudflare_max_workers, 1))

      assert {:error, %Error{code: :conflict, details: %{reason: "max_workers"}}} =
               track(c, %{account_id: "acc-2"})

      # without the scripts permission the name is taken as given
      Application.put_env(:ket, :boot, saved)
      can = FakeCloudflare.permissions() -- [:scripts]
      accounts = [{"acc-1", "Shop"}, {"acc-2", "Lab"}]
      FakeCloudflare.put_token(c.fake, c.token, can: can, accounts: accounts)
      assert {:ok, %{script: "other"}} = track(c, %{account_id: "acc-2", script: "other"})
    end

    test "calls made with an install read before another change lose nothing", c do
      stale = install(c)

      for {script, ratio} <- [{"a", 0.1}, {"b", 0.2}, {"c", 0.3}] do
        attrs = %{script: script, error_ratio: ratio, backfill_days: 1}
        assert {:ok, _, _, _} = Workers.track(stale, attrs, nil, c.now)
      end

      two = install(c)
      assert {:ok, _, _, _} = Workers.untrack(two, %{script: "a"})
      assert {:ok, _, _, _} = Workers.untrack(two, %{script: "b"})
      assert [%{id: "acc-1/c", error_ratio: 0.3}] = Workers.tracked(install(c))
      assert Map.keys(state(c)["backfill"]) == ["acc-1/c"]

      # the limit counts what is stored, not what the caller read
      saved = Application.get_env(:ket, :boot, [])
      on_exit(fn -> Application.put_env(:ket, :boot, saved) end)
      Application.put_env(:ket, :boot, Keyword.put(saved, :cloudflare_max_workers, 1))

      assert {:error, %Error{details: %{reason: "max_workers"}}} =
               Workers.track(stale, %{script: "d"}, nil, c.now)
    end

    test "the zone limit and the script list's interval are settings", c do
      {:ok, _} = track(c)
      saved = Application.get_env(:ket, :boot, [])
      on_exit(fn -> Application.put_env(:ket, :boot, saved) end)

      boot = [cloudflare_max_traffic_zones: 1, cloudflare_scripts_every_s: 60]
      Application.put_env(:ket, :boot, Keyword.merge(saved, boot))
      zones = &%{config: %{"traffic_zones" => &1}}

      assert {:error, %Error{}} =
               Integrations.update(%{org_id: c.org}, c.id, zones.(["z1", "z2"]))

      assert {:ok, _, _} = Integrations.update(%{org_id: c.org}, c.id, zones.([]))

      {:ok, _} = poll(c)
      assert {:ok, %{ran: ["scripts"]}} = poll(c, 60, force: false)
    end

    test "another environment: the old monitor retires, the new one starts at 0", c do
      {:ok, _} = track(c)
      put(c, "shop-api", 3, %{"success" => 10})
      {:ok, _} = poll(c)
      old = monitor(c)
      assert {:ok, %{env_id: env2, state: nil}} = track(c, %{env_id: c.env2})
      assert env2 == c.env2
      assert Repo.reload(old).state == "retired"
      _ = stored()

      {:ok, _} = poll(c, 60)
      assert %{state: "online"} = Repo.get_by!(Monitor, env_id: c.env2, name: "cf.shop-api")
      requests = for {{env, "cloudflare.worker." <> _, _, _}, _} <- stored(), do: env
      assert Enum.uniq(requests) == [c.env2]

      # an environment of another organization is refused, also when set past the Op
      {:ok, org} = Tenancy.create_org(%{slug: "other", name: "Other"})
      {:ok, prj} = Tenancy.create_project(%{org_id: org.id, slug: "app", name: "App"})
      foreign = env!(prj, "prod").id
      assert {:error, %Error{}} = track(c, %{env_id: foreign})

      config = %{"worker_envs" => %{"acc-1/shop-api" => foreign}}
      {:ok, _, _} = Integrations.update(%{org_id: c.org}, c.id, %{config: config})
      assert {:ok, %{errors: %{"workers" => message}}} = poll(c, 120)
      assert message =~ "is not one of this organization"
      refute Repo.exists?(from m in Monitor, where: m.env_id == ^foreign)
    end

    test "untracking retires the monitor, stops the backfill and wins over a running poll", c do
      {:ok, _} = track(c, %{backfill_days: 2})
      {:ok, _} = poll(c)
      put(c, "shop-api", 3, %{"success" => 1})

      # untracked while the poll is writing
      sink = fn _env, _entries ->
        {:ok, %{tracked: false}} =
          op(c, "cloudflare_workers.untrack", %{id: c.id, script: "shop-api"})

        :ok
      end

      assert {:ok, _} = poll(c, 60, sink: sink)
      assert state(c)["acc"] == %{} and state(c)["backfill"] == %{} and state(c)["live"] == %{}
      assert Workers.tracked(install(c)) == []

      :ok = Poller.dispatch(DateTime.utc_now())
      assert monitor(c).state == "retired"

      assert {:error, %Error{code: :not_found}} =
               op(c, "cloudflare_workers.untrack", %{id: c.id, script: "shop-api"})

      assert {:error, %Error{code: :not_found}} =
               op(c, "cloudflare_metrics.backfill", %{id: c.id})
    end
  end

  describe "monitor states" do
    test "degraded above the error ratio, online again below it", c do
      {:ok, _} = track(c)
      put(c, "shop-api", 3, %{"success" => 90, "scriptThrewException" => 10})
      {:ok, _} = poll(c)
      assert monitor(c).state == "degraded"

      # its own limit
      {:ok, _} = track(c, %{error_ratio: 0.1})
      {:ok, _} = poll(c, 60)
      assert monitor(c).state == "online"
      {:ok, _} = track(c, %{error_ratio: 0.05})
      {:ok, _} = poll(c, 120)
      assert monitor(c).state == "degraded"

      # the bad minute leaves the 15-minute window; no traffic is not an error
      {:ok, _} = poll(c, 20 * 60)
      assert monitor(c).state == "online"
    end

    test "gone from the script list for a day: retired, then deleted; back again: online", c do
      {:ok, _} = track(c)
      {:ok, _} = poll(c)
      assert monitor(c).state == "online"

      accounts = [{"acc-1", "Shop"}]
      FakeCloudflare.put_token(c.fake, c.token, accounts: accounts, scripts: [%{id: "x"}])
      {:ok, _} = poll(c, 3600)
      assert monitor(c).state == "online"
      {:ok, _} = poll(c, 25 * 3600)
      assert monitor(c).state == "retired"

      FakeCloudflare.put_token(c.fake, c.token, accounts: accounts)
      {:ok, _} = poll(c, 26 * 3600)
      assert monitor(c).state == "online"

      # the connection is deleted: retired at the next minute, deleted after the keep time
      {:ok, _} = op(c, "integrations.delete", %{id: c.id})
      :ok = Poller.dispatch(DateTime.utc_now())
      assert monitor(c).state == "retired"
      :ok = Poller.dispatch(DateTime.add(DateTime.utc_now(), 29, :day))
      assert monitor(c)
      :ok = Poller.dispatch(DateTime.add(DateTime.utc_now(), 31, :day))
      refute monitor(c)
    end
  end

  describe "budget and limits" do
    test "over the share the streams stretch, the workers last", c do
      {:ok, _} = track(c)
      zones = for i <- 1..40, do: "zone-#{i}"

      {:ok, _, _} =
        Integrations.update(%{org_id: c.org}, c.id, %{
          config: %{"traffic_zones" => zones, "budget_share" => 0.1}
        })

      # 42 queries per 5 minutes, 30 allowed
      {:ok, view} = op(c, "cloudflare_metrics.streams", %{id: c.id})
      by = Map.new(view.streams, &{&1.name, &1})
      assert %{stretch: 1, queries: 2} = by["workers"]
      assert %{stretch: 2, queries: 40} = by["zones"]
      assert view.throttled and view.budget.planned == 22.0
    end

    test "Cloudflare's GraphQL limit pauses the install, not the token", c do
      {:ok, _} = track(c)
      FakeCloudflare.graphql_limit(c.fake, 1)
      assert {:ok, %{stopped: true, errors: %{"workers" => message}}} = poll(c)
      assert message =~ "GraphQL limit"
      n = length(FakeCloudflare.calls(c.fake))
      assert {:ok, %{stopped: true, ran: []}} = poll(c, 200)
      assert length(FakeCloudflare.calls(c.fake)) == n
      {:ok, %{paused_until: until}} = op(c, "cloudflare_metrics.streams", %{id: c.id})
      assert until != nil
      assert {:ok, %{stopped: false, errors: errors}} = poll(c, 301)
      assert errors == %{}
    end

    test "a missing permission is named; the other streams go on", c do
      {:ok, _} = track(c, %{backfill_days: 7})
      can = FakeCloudflare.permissions() -- [:analytics]
      FakeCloudflare.put_token(c.fake, c.token, can: can)
      assert {:ok, %{ran: ["scripts"], errors: %{"workers" => message}}} = poll(c)
      assert message =~ "Account Analytics"
      # the worker exists, so its monitor does too, and its history waits for the first read
      assert monitor(c).state == "online"
      assert %{"days" => 7} = state(c)["backfill"]["acc-1/shop-api"]
    end

    test "after a pause it catches up in hours, not further back than allowed", c do
      {:ok, _} = track(c)
      {:ok, _} = poll(c)
      later = 30 * 3600
      {:ok, _} = poll(c, later)

      since =
        for {"KetWorkers", v} <- FakeCloudflare.queries(c.fake), do: v["since"]

      # the first poll, then 4 hours per run from 24 h back
      assert length(since) == 5
      {:ok, oldest, _} = since |> Enum.at(1) |> DateTime.from_iso8601()
      assert DateTime.to_unix(oldest, :millisecond) == c.now + later * 1000 - 24 * @hour
    end
  end

  describe "zones" do
    test "opt-in traffic and the stored firewall events of a zone", c do
      {:ok, _, _} =
        Integrations.update(%{org_id: c.org}, c.id, %{config: %{"traffic_zones" => ["zone-1"]}})

      put(c, "zone-1", 4, %{200 => 40, 503 => 2})
      # the security stream reads the analytics store: MetricsStorageTest covers it
      assert {:ok, %{ran: ran, errors: errors}} = poll(c)
      assert "zones" in ran
      assert Map.delete(errors, "security") == %{}

      s = stored()
      assert total(s, "cloudflare.zone.requests", %{"http.response.status_class" => "5xx"}) == 2
      assert total(s, "cloudflare.zone.requests", %{"cloudflare.zone" => "example.com"}) == 42

      assert %{state: "online", platform_ref: %{"zone" => "example.com"}} =
               monitor(c, "cf.zone.example.com")

      assert Enum.any?(FakeCloudflare.queries(c.fake), fn {name, vars} ->
               name == "KetZoneRequests" and vars["source"] == "eyeball"
             end)
    end
  end

  describe "backfill" do
    test "reads days in steps up to the first live minute, then ends", c do
      {:ok, %{backfill: %{days: 3, progress: +0.0}}} = track(c, %{backfill_days: 3})
      for h <- 1..70, do: put(c, "shop-api", h * 60, %{"success" => 1})
      put(c, "shop-api", 3, %{"success" => 5})
      {:ok, _} = poll(c)

      assert {:ok, %{workers: [%{backfill: nil}]}} =
               op(c, "cloudflare_metrics.streams", %{id: c.id})

      windows = for {"KetWorkersHourly", v} <- FakeCloudflare.queries(c.fake), do: v
      # a part of the first and last hour may add a step
      assert length(windows) in 3..4
      live = c.now - 12 * @m

      assert List.last(windows)["until"] ==
               live |> div(1000) |> DateTime.from_unix!() |> DateTime.to_iso8601()

      for [a, b] <- Enum.chunk_every(windows, 2, 1, :discard),
          do: assert(a["until"] == b["since"])

      # again, for one worker or all of them
      assert {:ok, %{days: 7, workers: [%{backfill: %{days: 7}}]}} =
               op(c, "cloudflare_metrics.backfill", %{id: c.id})

      assert {:ok, %{days: 31}} =
               op(c, "cloudflare_metrics.backfill", %{id: c.id, script: "shop-api", days: 31})

      assert {:error, %Error{code: :invalid_input}} =
               op(c, "cloudflare_metrics.backfill", %{id: c.id, days: 32})

      # 31 days: 8 steps per run
      {:ok, _} = poll(c, 60)

      assert {:ok, %{workers: [%{backfill: b}]}} =
               op(c, "cloudflare_metrics.streams", %{id: c.id})

      assert b.progress > 0.2 and b.progress < 0.35
      assert state(c)["backfill"]["acc-1/shop-api"]["next"] - c.now > -31 * @day
    end
  end
end
