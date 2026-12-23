defmodule Ket.Cloudflare.MetricsStorageTest do
  # #585 (28 §15.2–§15.4) on every shared-suite backend (ClickHouse, DuckDB; Doris through the goldens below): a
  # backfill fills the 1 h and 1 d rollups, a late minute replaces the stored point, exceptions and security events
  # are counted from the stored rows, and the alert metrics fire and resolve.
  use Ket.AnalyticsCase, repo: true

  alias Ket.{AlertRules, Integrations, Tenancy}
  alias Ket.AlertRules.{Incident, Rule}
  alias Ket.Cloudflare.{Destinations, Events, Poller, Workers, WorkersLogs}
  alias Ket.Compliance.PII.Policy
  alias Ket.Ingest.Rows
  alias Ket.Integrations.Integration
  alias Ket.Integrations.Obs.Otlp
  alias Ket.Krm.{IngestState, Monitor, Read, Rollup}
  alias Ket.Obs.{Federation, Query}
  alias Ket.Otel.{Decode, Normalize, Settings}
  alias Ket.QueryFixture, as: F
  alias Ket.Test.FakeCloudflare

  @m 60_000
  @hour 3_600_000
  @day 86_400_000

  setup_all do
    fx = F.setup_db()
    on_exit(fn -> F.drop(fx) end)
    %{fx: fx}
  end

  setup %{fx: fx} do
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
    suffix = Base.encode16(:crypto.strong_rand_bytes(4), case: :lower)
    token = "cfut_storage_" <> suffix
    FakeCloudflare.put_token(fake, token)
    {:ok, org} = Tenancy.create_org(%{slug: "cf-" <> suffix, name: "Acme"})
    {:ok, prj} = Tenancy.create_project(%{org_id: org.id, slug: "app", name: "App"})

    {:ok, env} =
      Tenancy.create_environment(%{project_id: prj.id, slug: "prod", name: "P", kind: :custom})

    {:ok, i, _} =
      Integrations.create(
        %{org_id: org.id},
        %{
          kind: "cloudflare",
          name: "cloudflare",
          config: %{"account_ids" => ["acc-1"], "env_id" => env.id, "token_kind" => "user"},
          credentials: %{"token" => token}
        },
        "test"
      )

    :ok = AlertRules.seed(org.id)

    %{
      fx: fx,
      fake: fake,
      i: i,
      org: org.id,
      prj: prj.id,
      env: env.id,
      now: div(System.system_time(:millisecond), @m) * @m,
      opts: [conn: fx.w, database: fx.db]
    }
  end

  defp insert!(c, entries) do
    for {table, es} <- Enum.group_by(entries, &Rows.table/1) do
      {_n, data} = Rows.encode(table, c.env, es)

      :ok =
        Ket.Analytics.insert_encoded("#{c.fx.db}.#{table}", data,
          columns: Rows.columns(table),
          conn: c.fx.w
        )
    end

    :ok
  end

  defp poll!(c, now) do
    sink = fn env, entries -> insert!(%{c | env: env}, entries) end
    {:ok, r} = Poller.poll(c.i.id, now, [sink: sink, force: true] ++ c.opts)
    assert r.errors == %{}
  end

  # one request a minute, `per` at a time; failed ones in the minutes `bad` says
  defp respond(c, per, bad \\ fn _ -> 0 end) do
    rows = fn vars, step, time ->
      {:ok, since, _} = DateTime.from_iso8601(vars["since"])
      {:ok, until, _} = DateTime.from_iso8601(vars["until"])
      [since, until] = Enum.map([since, until], &DateTime.to_unix(&1, :millisecond))

      since..(until - 1)//@m
      |> Enum.group_by(&(div(&1, step) * step))
      |> Enum.sort()
      |> Enum.map(fn {at, minutes} ->
        iso = at |> div(1000) |> DateTime.from_unix!() |> DateTime.to_iso8601()

        %{
          "dimensions" => %{time => iso, "scriptName" => "shop-api", "status" => "success"},
          "sum" => %{
            "requests" => per * length(minutes),
            "errors" => minutes |> Enum.map(bad) |> Enum.sum(),
            "subrequests" => 0
          },
          "quantiles" => %{"cpuTimeP50" => 800, "cpuTimeP99" => 4000}
        }
      end)
    end

    for {name, step, time} <- [
          {"KetWorkers", @m, "datetimeMinute"},
          {"KetWorkersLatency", @m, "datetimeMinute"},
          {"KetWorkersHourly", @hour, "datetimeHour"},
          {"KetWorkersLatencyHourly", @hour, "datetimeHour"}
        ],
        do: FakeCloudflare.respond(c.fake, name, &rows.(&1, step, time))
  end

  defp track!(c, days) do
    attrs = %{script: "shop-api", backfill_days: days}
    {:ok, i, _, _} = Workers.track(Repo.get!(Integration, c.i.id), attrs, nil, c.now)
    i
  end

  defp increase(c, m, from, to, step) do
    q = %{
      metric: "cloudflare.worker.requests",
      monitor_id: m.id,
      from: from,
      to: to,
      step: step,
      agg: "increase",
      now: c.now
    }

    {:ok, %{series: [s]}} = Read.query(c.env, q, c.opts)
    Map.new(s.points, fn [ts, v] -> {ts, v} end)
  end

  test "a backfill fills the 1 h and 1 d rollups; the live minutes go on after it", c do
    respond(c, 2)
    track!(c, 2)
    poll!(c, c.now)
    m = Repo.get_by!(Monitor, env_id: c.env, name: "cf.shop-api")
    {:ok, _} = Rollup.reroll(c.env, m.id, c.now - 3 * @day, c.now, c.opts)

    from = div(c.now - 2 * @day, @hour) * @hour
    hour = div(c.now, @hour) * @hour
    hours = increase(c, m, from, c.now, 3600)

    # every hour before the live part has its 120 requests
    for ts <- from..(hour - 2 * @hour)//@hour, do: assert(hours[ts] == 120.0, "hour #{ts}")
    # with the live minutes nothing is counted twice and nothing is lost
    expected = 2 * div(c.now - 2 * @m - from, @m)
    total = hours |> Map.values() |> Enum.sum()
    assert total == expected

    days = increase(c, m, div(from, @day) * @day, c.now, 86_400)
    assert days |> Map.values() |> Enum.sum() == total

    # Cloudflare corrects the last minutes: the stored points are replaced
    respond(c, 5)
    poll!(c, c.now)
    to = c.now - 2 * @m
    minutes = increase(c, m, to - 10 * @m, to, 30)
    assert minutes |> Map.values() |> Enum.reject(&(&1 in [nil, 0.0])) |> Enum.uniq() == [5.0]
  end

  # --- stored exceptions and firewall events

  defp write!(c, signal, item, changes) do
    {:ok, msg} =
      Decode.decode(signal, :json, Jason.encode!(Otlp.request(Atom.to_string(signal), [item])))

    ctx = %{
      env_id: c.env,
      format: :json,
      verified: 1,
      policy: Policy.default(),
      settings: Settings.defaults(),
      retention: %{otel: 14, otel_metrics: 90},
      now_ms: System.os_time(:millisecond)
    }

    %{entries: entries} = Normalize.run(signal, msg, ctx)
    insert!(c, for({kind, cols} <- entries, do: {kind, Map.merge(cols, changes)}))
  end

  defp span!(c, script, outcome, at) do
    id = Base.encode16(:crypto.strong_rand_bytes(16), case: :lower)

    item = %{
      "trace_id" => id,
      "span_id" => binary_part(id, 0, 16),
      "parent_span_id" => nil,
      "name" => "fetch",
      "kind" => 2,
      "status_code" => 2,
      "status_message" => "",
      "service" => script,
      "start_ns" => at * 1_000_000,
      "end_ns" => (at + 5) * 1_000_000,
      "attributes" => %{"cloudflare.script_name" => script, "cloudflare.outcome" => outcome},
      "resource" => %{},
      "events" => []
    }

    write!(c, :traces, item, %{source: "cloudflare"})
  end

  defp log!(c, service, attrs, at, changes) do
    item = %{
      "time_ns" => at * 1_000_000,
      "service" => service,
      "severity_number" => 17,
      "severity_text" => "",
      # equal rows are one row to ClickHouse
      "body" => "event #{System.unique_integer([:positive])}",
      "attributes" => attrs
    }

    write!(c, :logs, item, changes)
  end

  defp firewall!(c, action, at) do
    attrs = %{
      "cloudflare.ZoneName" => "example.com",
      "cloudflare.Action" => action,
      "cloudflare.Source" => "waf"
    }

    changes = %{source: "cloudflare:logpush", event_name: "cloudflare.firewall_events"}
    log!(c, "cloudflare-security", attrs, at, changes)
  end

  defp rule!(c, name, changes) do
    rule = Repo.get_by!(Rule, org_id: c.org, name: name)
    refute rule.enabled

    rule
    |> Ecto.Changeset.change(Map.merge(%{enabled: true, for_s: 0}, changes))
    |> Repo.update!()
  end

  defp eval(c, rule, at),
    do:
      AlertRules.evaluate_rule(
        Repo.get!(Rule, rule.id),
        DateTime.from_unix!(at, :millisecond),
        c.opts
      )

  defp open(rule),
    do:
      Repo.all(
        from i in Incident, where: i.rule_id == ^rule.id and i.state in [:pending, :firing]
      )

  test "exceptions per script: the largest of a Worker's paths; the shipped rule fires and resolves",
       c do
    # a Logpush batch arrives minutes after its events
    at = c.now - 10 * @m
    for _ <- 1..3, do: span!(c, "shop-api", "exception", at)
    span!(c, "shop-api", "ok", at)
    script = %{"cloudflare.script_name" => "shop-api"}
    tail = %{source: "cloudflare:tail", event_name: "exception"}
    for _ <- 1..5, do: log!(c, "shop-api", script, at, tail)

    invocation = %{
      "$cloudflare.$metadata.type" => "cf-worker-event",
      "cloudflare.outcome" => "exception",
      "cloudflare.script_name" => "cron"
    }

    log!(c, "cron", invocation, at, %{source: "cloudflare"})
    # not an exception, and one before the window
    log!(c, "cron", %{invocation | "cloudflare.outcome" => "ok"}, at, %{source: "cloudflare"})
    log!(c, "shop-api", script, c.now - 20 * @m, tail)

    assert Events.exceptions(c.env, {c.now - 15 * @m, c.now}, c.opts) ==
             {:ok, %{"shop-api" => 5, "cron" => 1}}

    # 5 in 15 minutes are a third a minute
    rule = rule!(c, "Cloudflare Worker exceptions", %{threshold: 0.3, resolve_after: 1})
    :ok = eval(c, rule, c.now)
    assert [%{state: :firing, labels: %{"script" => "shop-api"}, value: value}] = open(rule)
    assert_in_delta value, 1 / 3, 0.001
    :ok = eval(c, rule, c.now + 10 * @m)
    assert open(rule) == []
  end

  test "a cron run that does not come is missed: the monitor, cloudflare_crons.list and the alert",
       c do
    boot = Application.get_env(:ket, :boot, [])
    on_exit(fn -> Application.put_env(:ket, :boot, boot) end)
    Application.put_env(:ket, :boot, Keyword.put(boot, :cloudflare_cron_grace_s, 120))
    respond(c, 1)
    schedules = [%{cron: "* * * * *"}]
    row = &Map.put(&1, "schedules", schedules)
    [token] = for {"authorization", "Bearer " <> t} <- [auth(c)], do: t
    FakeCloudflare.update_row(c.fake, token, :scripts, "shop-api", row)
    track!(c, 0)
    run = %{"cloudflare.script_name" => "shop-api", "faas.cron" => "* * * * *"}
    ran = &log!(c, "shop-api", run, &1, %{source: "cloudflare:tail"})

    # the schedule is read first, then the runs of each minute
    poll!(c, c.now)
    ran.(c.now)
    poll!(c, c.now + @m)
    crons = fn -> Poller.crons(c.env) end
    assert [%{script: "shop-api", cron: "* * * * *", status: "ok", missed: []}] = crons.()

    rule = rule!(c, "Cloudflare cron run missed", %{resolve_after: 1})
    :ok = eval(c, rule, c.now + @m)
    assert open(rule) == []

    # no run for six minutes; the grace is two
    late = c.now + 6 * @m
    poll!(c, late)
    assert [%{status: "missed", missed: [_ | _]}] = crons.()
    assert %{state: "degraded"} = Repo.get_by!(Monitor, env_id: c.env, name: "cf.shop-api")
    :ok = eval(c, rule, late)

    assert [%{state: :firing, labels: %{"script" => "shop-api", "cron" => "* * * * *"}}] =
             open(rule)

    ran.(late)
    poll!(c, late + @m)
    assert [%{status: "ok"}] = crons.()
    :ok = eval(c, rule, late + @m)
    assert open(rule) == []

    # the Tail Worker's destination samples: from now on a run that is not there proves nothing
    {:ok, _} =
      Destinations.create_named(
        %{org_id: c.org, project_id: c.prj, env_id: c.env},
        :logs,
        "ket-tail",
        %{mode: :tail, sample_ratio: 0.2}
      )

    poll!(c, late + 8 * @m)
    assert [%{status: "sampled"}] = crons.()
  end

  defp auth(c) do
    {:ok, i} = Integrations.resolved(Repo.get!(Integration, c.i.id), c.env)
    {"authorization", "Bearer " <> i.credentials["token"]}
  end

  test "Workers Logs at Cloudflare merge into a log search, by text and by ray id", c do
    at = c.now - 5 * @m
    log!(c, "shop-api", %{"cloudflare.ray_id" => "8f3a1c2d4e5f6071"}, at, %{source: "cloudflare"})

    event = fn id, message, ray, ms ->
      %{
        "$metadata" => %{
          "id" => id,
          "service" => "shop-api",
          "level" => "error",
          "message" => message,
          "rayId" => ray
        },
        "$workers" => %{"scriptName" => "shop-api", "outcome" => "ok"},
        "source" => %{"message" => message, "cart" => 7},
        "timestamp" => ms,
        "dataset" => "cloudflare-workers"
      }
    end

    rows = [
      event.("e2", "at cloudflare", "8f3a1c2d4e5f6071", at + 1000),
      event.("e1", "event of another", "aaaaaaaaaaaaaaaa", at - 1000)
    ]

    me = self()

    FakeCloudflare.telemetry(c.fake, fn "query", body ->
      send(me, {:asked, body})

      rays =
        for %{"key" => "$metadata.rayId", "value" => v} <- body["parameters"]["filters"], do: v

      Enum.filter(rows, &(rays == [] or &1["$metadata"]["rayId"] in rays))
    end)

    target = %{org_id: c.org, project_id: c.prj, env_id: c.env}
    window = %{"from_ms" => c.now - 3 * 60 * @m, "to_ms" => c.now}

    search = fn q ->
      {:ok, q} = Query.new("log_search", Map.merge(window, q))
      {:ok, r} = Federation.query(target, q, read_opts: c.opts, cache: false)
      assert r["partial"] == false, inspect(r["sources"])
      r["result"]["logs"]
    end

    assert [
             %{"source" => "cloudflare", "body" => "at cloudflare"} = first,
             %{"source" => "local"},
             _
           ] =
             search.(%{})

    assert %{"cloudflare.script_name" => "shop-api", "cart" => 7} = first["attributes"]
    assert_received {:asked, %{"view" => "events", "dry" => true}}

    # one ray, with its data center or without, finds Ket's line and Cloudflare's
    for ray <- ["8f3a1c2d4e5f6071", "8f3a1c2d4e5f6071-AMS"] do
      logs = search.(%{"attributes" => %{"cloudflare.ray_id" => ray}})
      assert Enum.any?(logs, &(&1["source"] == "cloudflare")), ray
      refute Enum.any?(logs, &(&1["body"] == "event of another")), ray
    end

    # a month of retention there does not exist: the page is what the import stores
    {:ok, inst} = Integrations.resolved(Repo.get!(Integration, c.i.id), c.env)
    page = %{signal: "logs", from_ms: at - 2000, to_ms: at + 2000, limit: 100, cursor: nil}
    assert {:ok, %{full: false, count: 2, request: request}} = WorkersLogs.page(inst, page)
    assert [_, _] = Otlp.logs(request)
  end

  test "items per destination of the last hour", c do
    for {id, n} <- [{"cfd_a", 3}, {"cfd_b", 1}], _ <- 1..n do
      item = %{
        "time_ns" => (c.now - @m) * 1_000_000,
        "service" => "shop-api",
        "severity_number" => 9,
        "severity_text" => "",
        "body" => "line #{System.unique_integer([:positive])}",
        "attributes" => %{},
        "resource" => %{"ket.cf.destination" => id}
      }

      write!(c, :logs, item, %{source: "cloudflare"})
    end

    assert Events.delivered(c.env, {c.now - @hour, c.now}, c.opts) ==
             {:ok, %{"cfd_a" => 3, "cfd_b" => 1}}
  end

  test "security events per action: the poller's series and the alert metric", c do
    at = c.now - 5 * @m
    for _ <- 1..4, do: firewall!(c, "block", at)
    firewall!(c, "log", at)

    {:ok, _, _} =
      Integrations.update(%{org_id: c.org}, c.i.id, %{config: %{"traffic_zones" => ["zone-1"]}})

    FakeCloudflare.respond(c.fake, "KetZoneRequests", fn _ -> [] end)
    poll!(c, c.now)
    m = Repo.get_by!(Monitor, env_id: c.env, name: "cf.zone.example.com")

    q = %{
      metric: "cloudflare.security.events",
      monitor_id: m.id,
      from: c.now - 15 * @m,
      to: c.now,
      step: 900,
      agg: "increase",
      raw: true,
      group_by: ["cloudflare.action"]
    }

    {:ok, %{series: series}} = Read.query(c.env, q, c.opts)

    sums =
      Map.new(series, fn s ->
        values = for [_, v] <- s.points, v != nil, do: v
        {s.labels["cloudflare.action"], Enum.sum(values)}
      end)

    assert sums == %{"block" => 4.0, "log" => 1.0}

    {:ok, rule} =
      AlertRules.create_rule(
        %{org_id: c.org, project_id: c.prj, env_id: c.env},
        %{
          "name" => "blocked",
          "metric" => "cloudflare.security",
          "aggregation" => "count",
          "filters" => %{"action" => "bl*"},
          "group_by" => ["action"],
          "op" => ">",
          "threshold" => 3,
          "window_s" => 600,
          "resolve_after" => 1
        },
        "test"
      )

    :ok = eval(c, rule, c.now)
    assert [%{state: :firing, labels: %{"action" => "block"}, value: 4.0}] = open(rule)
    :ok = eval(c, rule, c.now + 20 * @m)
    assert open(rule) == []
  end

  test "the error ratio rule fires over 2 % and resolves when requests succeed again", c do
    bad_until = c.now - 5 * @m
    respond(c, 10, fn ts -> if ts < bad_until, do: 1, else: 0 end)
    track!(c, 0)
    poll!(c, c.now)
    assert %{state: "degraded"} = Repo.get_by!(Monitor, env_id: c.env, name: "cf.shop-api")

    rule = rule!(c, "Cloudflare Worker errors", %{resolve_after: 1})
    :ok = eval(c, rule, c.now)
    assert [%{state: :firing, labels: %{"script" => "shop-api"}, value: v}] = open(rule)
    assert v > 0.02 and v < 0.1

    later = c.now + 15 * @m
    poll!(c, later)
    :ok = eval(c, rule, later)
    assert open(rule) == []
  end
end

defmodule Ket.Cloudflare.MetricsGoldenTest do
  # #585 (11 §8): the statements over stored Cloudflare rows and a backfill day's re-roll, pinned per dialect in
  # test/support/golden/<dialect>/cloudflare (KET_GOLDEN_UPDATE=1 rewrites them). Doris has no server in the tests
  # (R-25), so these goldens are its proof.
  use ExUnit.Case, async: true

  alias Ket.Analytics
  alias Ket.Analytics.Dialect
  alias Ket.Analytics.Doris.Compat
  alias Ket.Cloudflare.Events
  alias Ket.Krm.Rollup
  alias Ket.Test.Golden

  @env "00000000-0000-0000-0000-000000000001"
  @mon "00000000-0000-0000-0000-000000000003"
  @range {1_797_760_800_000, 1_797_847_200_000}

  defp check(key, fun) do
    Golden.check!("cloudflare", key, fn -> List.wrap(fun.()) end)

    rewrite = fn ->
      for s <- List.wrap(fun.()), do: Dialect.rewrite(Analytics.dialect(), s.sql)
    end

    for sql <- Analytics.with_backend(:doris, rewrite),
        do: assert(Compat.unsupported(IO.iodata_to_binary(sql)) == [], inspect(key))
  end

  test "exceptions, security events, deliveries, cron runs and the backfill's re-roll" do
    check(:exceptions, fn -> Events.exception_statements(@env, @range, database: "ket") end)
    check(:security, fn -> Events.security_statement(@env, @range, database: "ket") end)
    check(:delivered, fn -> Events.delivered_statements(@env, @range, database: "ket") end)
    check(:cron_runs, fn -> Events.cron_statements(@env, @range, database: "ket") end)

    for src <- [60, 3600] do
      check({:reroll, src}, fn ->
        Rollup.statement(src, @range, %{db: "ket", filter: {@env, @mon}}, nil)
      end)
    end
  end
end
