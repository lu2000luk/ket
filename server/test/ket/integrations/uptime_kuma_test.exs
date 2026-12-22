defmodule Ket.Integrations.UptimeKumaTest do
  # The `uptime_kuma` and `alertmanager_receiver` kinds (12 §10.1, §10.3, roadmap #247): recorded webhooks pass the
  # edge with their credentials and open and resolve incidents, a status page is imported on every backend and heals a
  # lost "up", and Ket's readiness reaches a fake push monitor. App env and Oban are node-global: not async.
  use Ket.AnalyticsCase, repo: true

  import Ecto.Query, only: [from: 2]
  import Plug.Conn
  import Plug.Test

  alias Ket.AlertRules.Incident
  alias Ket.Ingest.RateLimit
  alias Ket.{Integrations, Ops, Repo}
  alias Ket.Integrations.Imports.Aggregates
  alias Ket.Integrations.{Integration, Run}
  alias Ket.Integrations.Jobs.{Heartbeat, Receive}
  alias Ket.Integrations.Kinds.{AlertmanagerReceiver, UptimeKuma}
  alias Ket.QueryFixture, as: F
  alias Ket.Test.ConnectorsFixture
  alias Ket.Test.FakeStatusTools, as: Fake
  alias Ket.Webhooks.Dispatch
  alias KetWeb.PathDispatch

  @now ~U[2026-12-22 10:00:30.000Z]
  @range {~U[2026-12-22 09:00:00.000Z], ~U[2026-12-22 11:00:00.000Z]}

  setup_all do
    fx = F.setup_db()
    on_exit(fn -> F.drop(fx) end)
    %{fx: fx}
  end

  setup %{fx: fx} do
    c = ConnectorsFixture.tenancy()
    opts = Ket.Jobs.options(false, Ket.Application.jobs())
    start_supervised!({Oban, Keyword.put(opts, :testing, :manual)})
    :ets.delete_all_objects(RateLimit.table())
    Application.put_env(:ket, Aggregates, conn: F.db_conn(fx), database: fx.db)
    on_exit(fn -> Application.delete_env(:ket, Aggregates) end)
    Map.put(c, :fake, Fake.start())
  end

  defp create(c, kind, config \\ %{}, creds \\ %{}, name \\ "status") do
    {:ok, i} =
      Ops.run("integrations.create", c.admin, %{
        org_id: c.org,
        project_id: c.project,
        env_id: c.env,
        kind: kind,
        name: name,
        config: config,
        credentials: creds
      })

    i
  end

  defp post(i, auth, body) do
    [_, path] = String.split(i.inbound.url, "/i/v1/hooks/", parts: 2)

    conn =
      conn(:post, "/i/v1/hooks/" <> path, body)
      |> put_req_header("content-type", "application/json")
      |> put_req_header("authorization", auth)
      |> PathDispatch.call(PathDispatch.init([]))

    for job <- Oban.Testing.all_enqueued(repo: Repo.impl(), worker: Receive) do
      assert :ok = Oban.Testing.perform_job(Receive, job.args, repo: Repo.impl())
      Repo.delete_all(from j in Oban.Job, where: j.id == ^job.id)
    end

    conn.status
  end

  defp incidents, do: Repo.all(from i in Incident, order_by: i.title)

  test "Kuma: down opens, up resolves, maintenance silences, pending and test change nothing",
       c do
    i = create(c, "uptime_kuma", %{"severity" => "error"})
    assert i.inbound.scheme == "basic"
    auth = "Basic " <> Base.encode64(i.inbound_secret)
    send = &post(i, auth, Fake.fixture("uptime_kuma/#{&1}.json"))

    assert post(i, "Basic " <> Base.encode64("ket:wrong"), Fake.fixture("uptime_kuma/down.json")) ==
             401

    assert incidents() == []

    for f <- ~w(test pending up), do: assert(send.(f) in 200..299)
    assert incidents() == []

    assert send.("down") in 200..299
    assert [%{source: "uptime_kuma", state: :firing, severity: "error"} = inc] = incidents()
    assert inc.title == "Checkout API is down"
    assert inc.summary =~ "ECONNREFUSED"
    assert inc.dedup_key == "uptime_kuma:#{i.id}:7"
    assert %{"monitor_id" => "7", "url.monitor" => "https://api.example.com/health"} = inc.labels

    assert send.("up") in 200..299
    assert [%{state: :resolved}] = incidents()

    send.("down")
    send.("maintenance")
    assert [%{state: :resolved}, %{state: :resolved}] = incidents()
  end

  test "Alertmanager: v4 alerts become incidents keyed by fingerprint; the prometheus kind takes them too",
       c do
    i = create(c, "alertmanager_receiver")
    auth = "Bearer " <> i.inbound_secret
    firing = Fake.fixture("alertmanager/firing.json")

    assert post(i, "Bearer nope", firing) == 401
    assert post(i, auth, firing) in 200..299
    # the second replica of a highly available pair, or repeat_interval
    assert post(i, auth, String.replace(firing, "http://alertmanager:9093", "http://am-2:9093")) in 200..299

    assert [disk, load] = incidents()
    assert %{severity: "critical", value: 2.0} = load
    assert load.dedup_key == "alertmanager:#{i.id}:b3c2a4f0e1d29f77"
    assert load.summary == "HighLoad on db-1"
    assert load.labels["instance"] == "db-1:9100"
    assert load.labels["annotation.description"] =~ "above 8"
    assert load.labels["url.generator"] =~ "prometheus:9090"
    assert disk.severity == "warning"

    assert post(i, auth, Fake.fixture("alertmanager/resolved.json")) in 200..299
    assert [%{state: :firing}, %{state: :resolved}] = incidents()

    # another Alertmanager with the same labels, so the same fingerprints: incidents of its own
    other = create(c, "alertmanager_receiver", %{}, %{}, "staging")
    assert post(other, "Bearer " <> other.inbound_secret, firing) in 200..299
    assert length(incidents()) == 4

    v3 = firing |> Jason.decode!() |> Map.put("version", "3")

    assert {:error, "Alertmanager payload version \"3\"" <> _} =
             AlertmanagerReceiver.receive(%{}, %{body: Jason.encode!(v3)}, [])
  end

  test "an install made before its kind received requests gets its endpoint when saved", c do
    target = %{org_id: c.org, project_id: c.project, env_id: c.env}

    {:ok, i, _} =
      Integrations.create(
        target,
        %{kind: "prometheus", name: "prom", config: %{"base_url" => "http://prometheus:9090"}},
        "test"
      )

    Repo.delete!(Repo.get!(Ket.Webhooks.Incoming, i.whk_id))
    i |> Ecto.Changeset.change(whk_id: nil) |> Repo.update!()

    assert {:ok, %{whk_id: "whk_" <> _}, _} =
             Integrations.update(target, "prom", %{config: %{"forward" => true}})
  end

  test "a status page becomes ping and uptime per monitor and heals a lost up", c do
    i = create(c, "uptime_kuma", %{"url" => c.fake.url, "status_page" => "main"})

    for {id, at} <- [{7, ~U[2026-12-22 09:58:01.000000Z]}, {8, ~U[2026-12-22 10:05:00.000000Z]}] do
      {:ok, inc} =
        Ket.AlertRules.open_external(%{
          source: "uptime_kuma",
          org_id: c.org,
          integration_id: i.id,
          dedup_key: "uptime_kuma:#{i.id}:#{id}",
          title: "#{id}"
        })

      inc |> Ecto.Changeset.change(last_eval_at: at) |> Repo.update!()
    end

    sync = fn ->
      row = Repo.get!(Integration, i.id)
      {:ok, inst} = Integrations.resolved(row, row.env_id)

      {:ok, stats, cursor} =
        UptimeKuma.sync(inst, %{kind: :sync, params: %{}, cursor: row.cursor}, now: @now)

      Integrations.save_cursor(i.id, cursor)
      {stats, cursor}
    end

    # 7: up, down, (pending), up; 8: (maintenance), up; up checks have a ping
    assert {%{"rows" => 7, "monitors" => 2, "resolved" => 1}, cursor} = sync.()
    assert cursor["names"] == %{"monitor" => %{"7" => "Checkout API", "8" => "Website"}}
    # 8 went down after the page's last check
    assert [%{state: :resolved}, %{state: :firing}] = incidents()

    assert {%{"rows" => 0, "resolved" => 0}, _} = sync.()

    assert {:ok, series} =
             Aggregates.query(c.env, ["uptime.up", "uptime.ping"], @range, group_by: ["monitor"])

    assert [
             {"uptime.up", "8", 1.0},
             {"uptime.up", "7", up},
             {"uptime.ping", "7", 90.0},
             {"uptime.ping", "8", 20.0}
           ] = for(s <- series, do: {s.metric, s.labels["monitor"], s.value})

    assert_in_delta up, 2 / 3, 1.0e-9
  end

  test "Ket's health is pushed up or down when due, and a refused push shows on the install", c do
    i =
      create(c, "uptime_kuma", %{}, %{
        "push_url" => c.fake.url <> "/api/push/pushtoken?status=up&msg=OK&ping="
      })

    beat = %{up?: true, text: "OK", ping_ms: 12}
    assert Integrations.push_heartbeats(beat) == 1
    # not due again within the interval
    assert Integrations.push_heartbeats(beat) == 0

    again = fn beat ->
      Integrations.save_cursor(i.id, %{})
      Integrations.push_heartbeats(beat)
    end

    again.(%{up?: false, text: "ket@a: clickhouse", ping_ms: 2003})
    pushes = for {_, "/api/push/pushtoken?" <> q} <- Fake.log(c.fake), do: URI.decode_query(q)

    assert pushes == [
             %{"status" => "up", "msg" => "OK", "ping" => "12"},
             %{"status" => "down", "msg" => "ket@a: clickhouse", "ping" => "2003"}
           ]

    # the job reads this node's readiness (no run row per minute)
    Integrations.save_cursor(i.id, %{})
    assert :ok = Oban.Testing.perform_job(Heartbeat, %{}, repo: Repo.impl())
    {_, "/api/push/pushtoken?" <> q} = List.last(Fake.log(c.fake))
    assert %{"status" => s, "msg" => msg, "ping" => _} = URI.decode_query(q)
    {ready?, _, _} = Ket.Health.report()
    assert s == if(ready?, do: "up", else: "down")
    assert ready? or msg =~ to_string(node())
    assert Repo.all(Run) == []

    Fake.put(
      c.fake,
      "/api/push/pushtoken",
      {404, %{ok: false, msg: "Monitor not found or not active."}}
    )

    again.(beat)
    row = Integrations.check(Repo.get!(Integration, i.id))
    assert row.last_error == "Uptime Kuma: Monitor not found or not active."

    assert %{status: :failing} = row |> Integrations.check() |> Integrations.check()

    # the push is gone from the settings: nothing is left to fail
    target = %{org_id: c.org, project_id: c.project, env_id: c.env}
    no_push = %{credentials: %{"push_url" => nil}}
    assert {:ok, row, _} = Integrations.update(target, i.id, no_push)
    assert %{status: :unknown, failures: 0, last_error: nil} = Integrations.check(row)
    assert recovered?()
  end

  test "a refused push degrades an install whose status page is still imported", c do
    i =
      create(c, "uptime_kuma", %{"url" => c.fake.url, "status_page" => "main"}, %{
        "push_url" => c.fake.url <> "/api/push/gone"
      })

    now = System.system_time(:millisecond)
    Integrations.save_cursor(i.id, %{"pulled_at" => now})
    Integrations.push_heartbeats(%{up?: true, text: "OK", ping_ms: 1})
    check = fn -> Integrations.check(Repo.get!(Integration, i.id)) end

    for _ <- 1..3, do: assert(%{status: :degraded, failures: 0} = check.())
    assert check.().last_error =~ "Monitor not found"
    assert Integrations.start_due_pulls(now + 600_000) == 1

    # the push is no longer one of its uses: the old refusal does not count
    target = %{org_id: c.org, project_id: c.project, env_id: c.env}
    {:ok, _, _} = Integrations.update(target, i.id, %{provides: ["event_source"]})
    assert %{status: :ok, last_error: nil} = check.()

    Fake.put(c.fake, "/api/status-page/heartbeat/main", {404, %{ok: false}})
    assert %{status: :failing} = Enum.reduce(1..3, nil, fn _, _ -> check.() end)
  end

  test "a tick orphaned by a dead node does not hold up the next one" do
    {:ok, orphan} = Oban.insert(Heartbeat.new(%{}))
    Repo.update_all(from(j in Oban.Job, where: j.id == ^orphan.id), set: [state: "executing"])

    assert {:ok, %{conflict?: false, id: id}} = Oban.insert(Heartbeat.new(%{}))
    assert {:ok, %{conflict?: true, id: ^id}} = Oban.insert(Heartbeat.new(%{}))
  end

  test "a draining node counts as down only when no other node is ready" do
    ready = {:a@h, {:ok, {true, %{app_db: :ok}, %{}}}}
    draining = {:b@h, {:ok, {false, %{draining: :down, app_db: :ok}, %{}}}}
    broken = {:c@h, {:ok, {false, %{clickhouse: :down, app_db: :ok}, %{}}}}

    assert Integrations.unready([ready, draining]) == []
    assert Integrations.unready([draining]) == ["b@h: draining"]
    assert Integrations.unready([draining, broken]) == ["b@h: draining", "c@h: clickhouse"]

    assert Integrations.unready([ready, broken, {:d@h, {:error, {:erpc, :timeout}}}]) ==
             ["c@h: clickhouse", "d@h: no answer"]
  end

  defp recovered? do
    [repo: Repo.impl(), worker: Dispatch]
    |> Oban.Testing.all_enqueued()
    |> Enum.any?(&(&1.args["type"] == "integration.recovered"))
  end
end
