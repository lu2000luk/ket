defmodule Ket.Agent.AnomaliesTest do
  # #115 (07 §8.2, §8.3, OD-69): an anomaly injected into ClickHouse fixtures is detected with its contributors,
  # recorded once as a finding (a re-fire updates it), triaged through the findings Ops, notified only once the
  # project turns notifications on; the weekly digest builds its fact sheet and a number-validated narrative.
  use Ket.RepoCase, async: false

  alias Ket.{Actor, Ops, Tenancy}
  alias Ket.Agent.{Anomalies, Digests, Findings}
  alias Ket.QueryFixture, as: F
  alias Ket.Tenancy.{Member, Membership}

  @week 604_800
  # a Monday, 10:30 UTC: the scan checks 09:00..10:00
  @now ~U[2026-11-23 10:30:00Z]

  setup_all do
    fx = F.setup_db()
    on_exit(fn -> F.drop(fx) end)
    %{fx: fx}
  end

  setup %{fx: fx} do
    {:ok, org} = Tenancy.create_org(%{slug: "acme", name: "Acme"})
    {:ok, prj} = Tenancy.create_project(%{org_id: org.id, slug: "app", name: "App"})

    {:ok, env} =
      Tenancy.create_environment(%{
        project_id: prj.id,
        slug: "prod",
        name: "Prod",
        kind: :production
      })

    {:ok, raw} = Ket.ID.decode(env.id, "env")
    mem = Repo.insert!(%Member{email: "a#{System.unique_integer([:positive])}@b.c"})
    Repo.insert!(%Membership{org_id: org.id, member_id: mem.id, role: "admin"})
    admin = %Actor{kind: :member, id: mem.id, org_id: org.id, request_id: "req-a"}

    %{fx: fx, prj: prj, env: env, ch_env: Ecto.UUID.load!(raw), admin: admin}
  end

  defmodule Hook do
    @moduledoc false
    import Plug.Conn

    def init(opts), do: opts

    def call(conn, _opts) do
      send(Application.get_env(:ket, :anomalies_test_pid), {:http, conn.request_path})
      send_resp(conn, if(conn.request_path == "/fail", do: 500, else: 204), "")
    end
  end

  defp hook_base do
    bandit = start_supervised!({Bandit, plug: Hook, port: 0, ip: :loopback, startup_log: false})
    {:ok, {_, port}} = ThousandIsland.listener_info(bandit)
    Application.put_env(:ket, :anomalies_test_pid, self())
    prev = Application.get_env(:ket, Ket.Alerts)
    Application.put_env(:ket, Ket.Alerts, allow_hosts: ["127.0.0.1"])

    on_exit(fn ->
      if prev,
        do: Application.put_env(:ket, Ket.Alerts, prev),
        else: Application.delete_env(:ket, Ket.Alerts)
    end)

    "http://127.0.0.1:#{port}"
  end

  defp attrs(event, severity) do
    %{
      family: :event_volume,
      metric: %{"event" => event},
      window_start: ~U[2026-11-23 09:00:00.000000Z],
      window_end: ~U[2026-11-23 10:00:00.000000Z],
      observed: 400.0,
      baseline: 100.0,
      score: 20.0,
      severity: severity,
      facts: %{}
    }
  end

  defp burst(c, event, at, n, opts \\ []) do
    Ch.query!(
      c.fx.w,
      """
      INSERT INTO #{c.fx.db}.events (env_id, ts, event, uuid, distinct_id, user_id, is_bot, retention_days,
        received_at, os, country_code)
      SELECT toUUID({env:String}), toDateTime64({at:UInt32} + number % 3000, 3, 'UTC'), {event:String},
        generateUUIDv4(), toString(number), generateUUIDv4(), 0, 3650, now64(3), {os:String}, {country:String}
      FROM numbers({n:UInt32})
      """,
      %{
        "env" => c.ch_env,
        "at" => at,
        "event" => event,
        "n" => n,
        "os" => opts[:os] || "Android",
        "country" => opts[:country] || "US"
      },
      settings: [insert_deduplicate: 0]
    )
  end

  # 6 weeks of a steady `checkout` (~100 per hour-of-week) and `view` (100), then 400 checkouts in the checked
  # hour, 300 of them from iOS in DE
  defp inject(c) do
    ws = div(DateTime.to_unix(@now), 3600) * 3600 - 3600

    for {k, n} <- Enum.zip(1..6, [95, 100, 105, 98, 102, 100]) do
      burst(c, "checkout", ws - k * @week, n)
      burst(c, "view", ws - k * @week, 100)
    end

    burst(c, "checkout", ws, 100)
    burst(c, "checkout", ws, 300, os: "iOS", country: "DE")
    burst(c, "view", ws, 100)
  end

  defp scan(c),
    do:
      Anomalies.scan(c.env,
        conn: c.fx.r,
        database: c.fx.db,
        now: @now,
        families: [:event_volume]
      )

  test "scoring gates: z, relative change and the volume floor" do
    base = [95, 100, 105, 98, 102, 100]
    s = Anomalies.score(400, base)
    assert s.baseline == 100.0
    assert s.z > 30
    assert Anomalies.anomaly?(s, 5)
    assert Anomalies.severity(s, 5) == :critical

    # a drop is an anomaly too
    assert Anomalies.anomaly?(Anomalies.score(5, base), 5)
    # within noise
    refute Anomalies.anomaly?(Anomalies.score(112, base), 5)
    # below the volume floor: 40 vs 10 is a big z, but max(x, med) < 50
    refute Anomalies.anomaly?(Anomalies.score(40, [10, 10, 11, 9, 10, 10]), 5)
    # the MAD floor of 3 keeps a flat tiny series from exploding
    assert Anomalies.score(60, [50, 50, 50, 50, 50, 50]).z < 5
    assert Anomalies.median([3, 1, 2, 4]) == 2.5
  end

  test "an injected anomaly is detected with its contributors, recorded once, triaged through Ops",
       c do
    inject(c)

    assert {:ok, [f]} = scan(c)
    assert f.family == :event_volume
    assert f.metric == %{"event" => "checkout"}
    assert f.observed == 400.0
    assert f.baseline == 100.0
    assert f.severity == :critical
    assert DateTime.compare(f.window_start, ~U[2026-11-23 09:00:00Z]) == :eq
    assert f.facts["history"] == [95, 100, 105, 98, 102, 100]

    assert %{"dimension" => "os", "value" => "iOS", "share" => 1.0} =
             Enum.find(f.facts["contributors"], &(&1["dimension"] == "os"))

    assert Enum.any?(f.facts["contributors"], &(&1["value"] == "DE"))
    # no model mapped: the fact template explains it; notifications are off by default (OD-69)
    assert f.summary =~ "rose to 400"
    assert f.notified_at == nil

    # a re-fire within 24 h updates the same row
    assert {:ok, [again]} = scan(c)
    assert again.id == f.id
    assert Repo.aggregate(Ket.Agent.Finding, :count) == 1

    assert {:ok, %{findings: [%{id: id, status: :open}], next: nil}} =
             Ops.run("findings.list", c.admin, %{"env_id" => c.env.id, "status" => "open"})

    assert {:ok, %{findings: []}} =
             Ops.run("findings.list", c.admin, %{"env_id" => c.env.id, "family" => "crash"})

    assert {:ok, %{id: ^id}} =
             Ops.run("findings.get", c.admin, %{"env_id" => c.env.id, "id" => id})

    assert {:ok, %{status: :dismissed}} =
             Ops.run("findings.update", c.admin, %{
               "env_id" => c.env.id,
               "id" => id,
               "status" => "dismissed"
             })

    assert Findings.z_threshold(c.env.id, :event_volume) == 5
  end

  test "the scan Op; notifications only once the project enables them", c do
    inject(c)

    assert {:ok, %{anomalies_enabled: true, anomalies_source: "default", notify: false}} =
             Ops.run("findings.settings_get", c.admin, %{"env_id" => c.env.id})

    assert {:error, %Ket.Error{code: :invalid_input}} =
             Ops.run("findings.settings_update", c.admin, %{
               "env_id" => c.env.id,
               "channels" => [%{"type" => "email", "to" => ["not an address"]}]
             })

    assert {:ok, %{notify: true, min_severity: "info", channels: [%{"type" => "email"}]}} =
             Ops.run("findings.settings_update", c.admin, %{
               "env_id" => c.env.id,
               "notify" => true,
               "min_severity" => "info",
               "channels" => [%{"type" => "email", "to" => ["team@example.com"]}]
             })

    # email needs KET_SMTP_URL: no channel took it, so the finding is not marked notified
    assert {:ok, %{findings: [%{family: :event_volume, notified_at: nil}]}} =
             Ops.run("findings.scan", c.admin, %{"env_id" => c.env.id},
               conn: c.fx.r,
               database: c.fx.db,
               now: @now
             )

    # off for a development env unless enabled
    assert {:ok, %{anomalies_enabled: false, anomalies_source: "env"}} =
             Ops.run("findings.settings_update", c.admin, %{
               "env_id" => c.env.id,
               "anomalies_enabled" => false
             })

    refute Findings.enabled?(Tenancy.get_environment(c.env.id))
  end

  test "the weekly digest: fact sheet, validated narrative, delivery results", c do
    period_end = ~U[2026-11-23 00:00:00Z]
    burst(c, "signup", DateTime.to_unix(period_end) - 2 * 86_400, 40)
    burst(c, "signup", DateTime.to_unix(period_end) - 9 * 86_400, 20)

    assert {:ok, d} =
             Digests.generate(Tenancy.get_project(c.prj.id),
               period_end: period_end,
               conn: c.fx.r,
               database: c.fx.db
             )

    [env] = d.facts["envs"]
    assert env["env"] == "prod"
    assert env["users"]["wau"] == 40
    assert env["users"]["wau_prev"] == 20
    assert env["users"]["wau_change_pct"] == 100.0
    assert [%{"event" => "signup", "count" => 40, "count_prev" => 20}] = env["events"]["top"]
    assert env["crashes"]["new_issues"] == 0
    # no model mapped: the fact template, which always passes the validator
    assert d.validator["source"] == "template"
    assert d.validator["unmatched"] == []
    assert d.validator["checked"] > 0
    assert d.narrative =~ "WAU 40"

    assert {:ok, %{enabled: true, channels: []}} =
             Ops.run("digests.settings_get", c.admin, %{"project_id" => c.prj.id})

    assert {:ok, %{channels: [_]}} =
             Ops.run("digests.settings_update", c.admin, %{
               "project_id" => c.prj.id,
               "channels" => [%{"type" => "email", "to" => ["team@example.com"]}]
             })

    # a rerun for the same period replaces the row; email needs KET_SMTP_URL, so it is recorded as failed
    assert {:ok, %{id: id, delivered: %{"channels" => [%{"type" => "email", "ok" => false}]}}} =
             Ops.run(
               "digests.generate",
               c.admin,
               %{
                 "project_id" => c.prj.id,
                 "period_end" => "2026-11-23T00:00:00Z",
                 "deliver" => true
               },
               conn: c.fx.r,
               database: c.fx.db
             )

    assert id == d.id

    assert {:ok, %{digests: [%{id: ^id}]}} =
             Ops.run("digests.list", c.admin, %{"project_id" => c.prj.id})

    assert {:ok, %{narrative: _}} =
             Ops.run("digests.get", c.admin, %{"project_id" => c.prj.id, "id" => id})

    # the weekly sweep: Monday 08:xx in the project's timezone, once per period
    assert Date.day_of_week(~D[2026-11-23]) == 1
    assert Digests.due(~U[2026-11-23 08:15:00Z]) == []
    Repo.delete_all(Ket.Agent.Digest)
    assert [{%{id: pid}, ^period_end}] = Digests.due(~U[2026-11-23 08:15:00Z])
    assert pid == c.prj.id
    assert Digests.due(~U[2026-11-23 09:15:00Z]) == []
  end

  test "the number validator" do
    facts = %{"dau" => 1204, "change" => -12.47, "note" => "release 2.3.0", "spend" => 0.5}

    assert %{"unmatched" => [], "checked" => 5} =
             Digests.validate(
               "DAU 1,204 (1.2k), down 12.5% on 2026-11-16, release 2.3.0 spent $0.50",
               facts
             )

    assert %{"unmatched" => ["37", "13%"]} =
             Digests.validate("37 new users, down 13% from 1204", facts)
  end

  test "notifications: failed channels do not stamp notified_at; an escalation within 24 h notifies",
       c do
    base = hook_base()

    set = fn url ->
      {:ok, _} =
        Ops.run("findings.settings_update", c.admin, %{
          "env_id" => c.env.id,
          "notify" => true,
          "channels" => [%{"type" => "webhook", "url" => base <> url}]
        })
    end

    set.("/fail")
    assert {:ok, %{notified_at: nil}} = Findings.record(c.env, attrs("a", :critical))
    assert_receive {:http, "/fail"}

    set.("/hook")
    # below min_severity (warning): nothing sent
    assert {:ok, %{notified_at: nil} = f} = Findings.record(c.env, attrs("b", :info))
    refute_received {:http, _}

    # the re-fire escalates to critical: the channels hear about it
    assert {:ok, %{id: id, severity: :critical, notified_at: %DateTime{}}} =
             Findings.record(c.env, attrs("b", :critical))

    assert id == f.id
    assert_receive {:http, "/hook"}

    # a re-fire at the same severity does not notify again
    assert {:ok, _} = Findings.record(c.env, attrs("b", :critical))
    refute_received {:http, _}
  end

  test "young series (fewer than 4 non-empty baseline weeks) are not scored", c do
    ws = div(DateTime.to_unix(@now), 3600) * 3600 - 3600
    for k <- 1..2, do: burst(c, "fresh", ws - k * @week, 100)
    burst(c, "fresh", ws, 400)
    assert {:ok, []} = scan(c)
  end

  test "an env-restricted actor cannot read digests or change project-wide settings", c do
    {:ok, stg} =
      Tenancy.create_environment(%{
        project_id: c.prj.id,
        slug: "stg",
        name: "Staging",
        kind: :staging
      })

    stg_only = %{c.admin | env_ids: [stg.id]}

    for {op, input} <- [
          {"digests.list", %{"project_id" => c.prj.id}},
          {"digests.settings_get", %{"project_id" => c.prj.id}},
          {"digests.settings_update", %{"project_id" => c.prj.id, "enabled" => false}},
          {"findings.settings_update", %{"env_id" => stg.id, "notify" => true}}
        ] do
      assert {:error, %Ket.Error{code: :forbidden}} = Ops.run(op, stg_only, input), op
    end

    # its own env's detection toggle stays in reach
    assert {:ok, %{anomalies_enabled: false}} =
             Ops.run("findings.settings_update", stg_only, %{
               "env_id" => stg.id,
               "anomalies_enabled" => false
             })
  end

  test "validator tokens with more than 15 decimals do not crash" do
    assert %{"unmatched" => []} =
             Digests.validate("Total shows 0.30000000000000004", %{"t" => 0.30000000000000004})

    assert %{"unmatched" => ["0.1234567890123456"]} =
             Digests.validate("x 0.1234567890123456", %{})
  end
end
