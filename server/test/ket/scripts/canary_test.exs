defmodule Ket.Scripts.CanaryTest do
  # Canary monitor (03 §9.5): a bad canary is rolled back automatically from real ClickHouse invocation rows, a
  # healthy one steps up and is promoted, the verdict rules, the monitor job and its sweep, the manual share and the
  # scripts.canary_status Op. The registry tables, Oban and the PubSub topics are node-global: not async.
  use Ket.AnalyticsCase, repo: true

  alias Ket.{Actor, Ops, Tenancy}
  alias Ket.Audit.Entry
  alias Ket.QueryFixture, as: F
  alias Ket.Scripts.{Bundles, Canary, Deployment, Dispatch, Hook, Store, Version}
  alias Ket.Scripts.Jobs.CanaryMonitor
  alias Ket.Tenancy.{Member, Membership}

  # the rollback alert is a warning log
  @moduletag :capture_log

  setup_all do
    fx = F.setup_db()
    on_exit(fn -> F.drop(fx) end)
    %{fx: fx}
  end

  setup do
    root = Path.join(System.tmp_dir!(), "ket-can-#{System.unique_integer([:positive])}")
    Application.put_env(:ket, Ket.Storage, root: root)

    on_exit(fn ->
      Application.delete_env(:ket, Ket.Storage)
      File.rm_rf(root)
    end)

    {:ok, org} = Tenancy.create_org(%{slug: "acme", name: "Acme"})
    {:ok, prj} = Tenancy.create_project(%{org_id: org.id, slug: "app", name: "App"})

    {:ok, env} =
      Tenancy.create_environment(%{
        project_id: prj.id,
        slug: "dev",
        name: "dev",
        kind: :development
      })

    m = Repo.insert!(%Member{email: "a@b.c"})
    Repo.insert!(%Membership{org_id: org.id, member_id: m.id, role: "admin"})
    admin = %Actor{kind: :member, id: m.id, org_id: org.id}

    {:ok, s} =
      Store.create_script(%{
        project_id: prj.id,
        slug: "welcome",
        name: "Welcome",
        runtime: :js,
        origin: :dashboard,
        created_by: m.id
      })

    c = %{prj: prj, env: env, admin: admin, script: s}
    v1 = version(c, 1)
    v2 = version(c, 2)
    {:ok, %{deployment: stable}} = deploy(c, v1)
    Map.merge(c, %{v1: v1, v2: v2, stable: stable})
  end

  defp version(c, n) do
    {:ok, src} = Bundles.put(:source, Bundles.encode_source(%{"index.ts" => "// v#{n}\n"}, nil))

    v =
      Repo.insert!(%Version{
        script_id: c.script.id,
        project_id: c.prj.id,
        number: n,
        status: :ready,
        api_version: "2026-11",
        compat_date: "2026-11-01",
        bundle_sha256: :crypto.hash(:sha256, "bundle #{n}"),
        source_sha256: src,
        manifest: %{
          "hooks" => [%{"id" => "crash.report", "options" => %{}}],
          "capabilities" => %{"kv" => "write"},
          "schedules" => []
        },
        deps: %{},
        created_by: c.admin.id
      })

    Repo.insert!(%Hook{
      script_version_id: v.id,
      hook_id: "crash.report",
      durable: false,
      timeout_ms: 50,
      priority: 100,
      options: %{}
    })

    v
  end

  defp deploy(c, v, extra \\ %{}),
    do:
      Ops.run(
        "scripts.deploy",
        c.admin,
        Map.merge(%{env_id: c.env.id, script_id: "welcome", version_id: v.id}, extra)
      )

  defp canary(c, auto) do
    {:ok, %{deployment: d}} =
      deploy(c, c.v2, %{track: "canary", rollout_bp: 500, auto_rollback: auto})

    Repo.get!(Deployment, d.id)
  end

  defp handlers(c), do: Dispatch.handlers(c.env.id, "crash.report")

  defp uuid(id, prefix) do
    {:ok, bin} = Ket.ID.decode(id, prefix)
    Ecto.UUID.load!(bin)
  end

  # n invocations of version `v` at `at`, the first `bad` failing, each taking `wall` us
  defp invocations(fx, c, v, at, n, bad, wall, status \\ nil) do
    F.exec!(
      fx,
      """
      INSERT INTO #{fx.db}.script_invocations
        (env_id, ts, inv_id, script_id, version_id, hook, hook_class, runtime, trigger_id, status, wall_us)
      SELECT {env:UUID}, fromUnixTimestamp64Milli({ts:Int64}, 'UTC'), generateUUIDv4(number), {scr:UUID},
        {ver:UUID}, 'crash.report', 'sync', 'js', toString(number),
        if({st:String} != '', {st:String}, if(number < {bad:UInt32}, 'error', 'ok')), {wall:UInt32}
      FROM numbers({n:UInt32})
      """,
      %{
        "env" => uuid(c.env.id, "env"),
        "ts" => DateTime.to_unix(at, :millisecond),
        "scr" => uuid(c.script.id, "scr"),
        "ver" => uuid(v.id, "scv"),
        "st" => status || "",
        "bad" => bad,
        "wall" => wall,
        "n" => n
      }
    )
  end

  defp telemetry do
    pid = self()
    ref = make_ref()

    :telemetry.attach(
      ref,
      [:ket, :scripts, :canary],
      fn _e, _m, meta, _ -> send(pid, {:canary_event, meta}) end,
      nil
    )

    on_exit(fn -> :telemetry.detach(ref) end)
  end

  test "a bad canary is rolled back automatically from its ClickHouse invocations",
       %{fx: fx} = c do
    d = canary(c, %{min_invocations: 100})
    did0 = d.id
    k2 = Version.version_key(c.v2, c.env.id)
    assert [%{canary: %{version_key: ^k2}, canary_bp: 500}] = handlers(c)
    o = [conn: fx.r, database: fx.db]
    now = DateTime.add(d.inserted_at, 60)

    # rows from before the canary started (an earlier run of the version) never count
    invocations(fx, c, c.v2, DateTime.add(d.inserted_at, -5), 500, 500, 100)
    assert {:ok, %{action: :hold, canary: %{n: 0}}} = Canary.status(d, [now: now] ++ o)

    at = DateTime.add(d.inserted_at, 10)
    invocations(fx, c, c.v1, at, 1_000, 5, 900)
    # filtered rows are per-minute aggregates, not invocations
    invocations(fx, c, c.v2, at, 1_000, 0, 0, "filtered")
    invocations(fx, c, c.v2, at, 80, 20, 900)

    # 80 of 100: no verdict yet
    assert {:ok, :hold} = Canary.check(d.id, [now: now] ++ o)
    assert Repo.get!(Deployment, d.id).status == :active

    invocations(fx, c, c.v2, at, 70, 10, 900)

    assert {:ok, %{deployment: %{id: id}, action: "rollback", canary: cs, stable: ss} = st} =
             Ops.run(
               "scripts.canary_status",
               c.admin,
               %{env_id: c.env.id, script_id: "welcome"},
               o
             )

    assert id == d.id
    assert {cs.n, cs.errors, cs.version_id} == {150, 30, c.v2.id}
    assert {ss.n, ss.errors, ss.version_id} == {1_000, 5, c.v1.id}
    assert st.reason =~ "error rate 20.0 % over 1.5 %"

    Phoenix.PubSub.subscribe(Ket.PubSub, "deploy:" <> c.env.id)
    telemetry()
    start_supervised!({Oban, Keyword.put(Ket.Jobs.options(false, []), :testing, :manual)})

    assert {:ok, :rolled_back} = Canary.check(d.id, [now: now] ++ o)

    # the alert: a webhook event of the env
    assert [%{"type" => "script.canary_rolled_back", "env_id" => env_id, "object" => obj}] =
             webhook_jobs()

    assert env_id == c.env.id
    assert %{"deployment_id" => ^did0, "outcome" => "rolled_back", "rollout_bp" => 500} = obj
    assert obj["reason"] =~ "error rate"

    assert %{
             status: :rolled_back,
             ended_at: %DateTime{},
             reason: "auto-rollback: error rate" <> _
           } =
             Repo.get!(Deployment, d.id)

    assert [%{canary: nil, canary_bp: 0}] = handlers(c)
    assert Repo.get!(Deployment, c.stable.id).status == :active
    did = d.id
    assert_receive {:script_canary, :rolled_back, _, ^did, "error rate" <> _}
    assert_receive {:canary_event, %{outcome: :rolled_back, deployment_id: ^did}}

    assert %{actor_kind: "system", actor_id: "system", resource_id: ^did, changes: ch} =
             Repo.one(from(a in Entry, where: a.op == "scripts.canary_rollback"))

    assert ch["status"] == ["active", "rolled_back"]

    # nothing left to watch
    assert {:ok, :done} = Canary.check(d.id, [now: now] ++ o)

    assert {:error, %{code: :not_found}} =
             Ops.run(
               "scripts.canary_status",
               c.admin,
               %{env_id: c.env.id, script_id: "welcome"},
               o
             )
  end

  test "a healthy canary steps up on its clock and is promoted at 100 %", c do
    d = canary(c, %{steps: [5, 25, 100], step_every_s: 600, min_invocations: 10})
    ok = %{n: 500, errors: 1, err: 0.002, p99_us: 1_000}
    stats = %{c.v1.id => ok, c.v2.id => ok}
    at = fn s -> [now: DateTime.add(d.inserted_at, s), stats: stats] end
    telemetry()

    assert {:ok, :hold} = Canary.check(d.id, at.(30))
    assert {:ok, {:stepped, 2_500}} = Canary.check(d.id, at.(601))
    assert %{rollout_bp: 2_500, rollout_at: stepped} = Repo.get!(Deployment, d.id)
    assert stepped == DateTime.add(d.inserted_at, 601)
    assert [%{canary_bp: 2_500}] = handlers(c)
    assert_receive {:canary_event, %{outcome: :stepped}}

    # the clock restarts at the step
    assert {:ok, :hold} = Canary.check(d.id, at.(900))
    assert {:ok, :promoted} = Canary.check(d.id, at.(1_202))

    assert %{
             track: :stable,
             rollout_bp: 10_000,
             previous_id: prev,
             reason: "auto-promoted: " <> _
           } =
             Repo.get!(Deployment, d.id)

    assert prev == c.stable.id
    assert Repo.get!(Deployment, c.stable.id).status == :superseded
    k2 = Version.version_key(c.v2, c.env.id)
    assert [%{stable: %{version_key: ^k2}, canary: nil}] = handlers(c)
    assert_receive {:canary_event, %{outcome: :promoted}}

    assert ["scripts.canary_promote", "scripts.canary_step"] =
             Repo.all(
               from(a in Entry,
                 where: a.op in ["scripts.canary_step", "scripts.canary_promote"],
                 order_by: a.op,
                 select: a.op
               )
             )

    assert {:ok, :done} = Canary.check(d.id, at.(1_300))
  end

  test "steps and the promotion send webhook events", c do
    start_supervised!({Oban, Keyword.put(Ket.Jobs.options(false, []), :testing, :manual)})
    d = canary(c, %{steps: [25, 100], step_every_s: 60, min_invocations: 10})
    ok = %{n: 500, errors: 1, err: 0.002, p99_us: 1_000}
    at = fn s -> [now: DateTime.add(d.inserted_at, s), stats: %{c.v1.id => ok, c.v2.id => ok}] end

    assert {:ok, {:stepped, 2_500}} = Canary.check(d.id, at.(61))
    assert {:ok, :promoted} = Canary.check(d.id, at.(122))

    assert [
             %{"type" => "script.canary_stepped", "object" => %{"rollout_bp" => 2_500}},
             %{"type" => "script.canary_promoted", "object" => %{"rollout_bp" => 10_000} = o}
           ] = webhook_jobs()

    assert o["script_version_id"] == c.v2.id
  end

  # without script.deployed, which every deployment write sends (22 §19)
  defp webhook_jobs,
    do:
      Repo.all(
        from(j in Oban.Job,
          where: j.worker == "Ket.Webhooks.Dispatch",
          order_by: j.id,
          select: j.args
        )
      )
      |> Enum.reject(&(&1["type"] == "script.deployed"))

  test "verdict rules: error floor, p99 with its floor, holds and the last step" do
    p = Canary.policy(%{"min_invocations" => 100})
    t0 = ~U[2026-11-20 10:00:00Z]
    now = DateTime.add(t0, 60)
    s = %{n: 1_000, err: 0.0, p99_us: 400}
    v = &Canary.verdict(&1, &2, &3, 500, t0, now)

    # no stable errors: 1 % is the floor
    assert {:hold, _} = v.(p, %{n: 200, err: 0.009, p99_us: 400}, s)
    assert {:rollback, "error rate" <> _} = v.(p, %{n: 200, err: 0.011, p99_us: 400}, s)
    # stable at 3 %: the limit is 6 %
    assert {:hold, _} = v.(p, %{n: 200, err: 0.05, p99_us: 400}, %{s | err: 0.03})
    assert {:rollback, _} = v.(p, %{n: 200, err: 0.07, p99_us: 400}, %{s | err: 0.03})
    # p99: more than 2x and more than 1 ms above stable
    assert {:hold, _} = v.(p, %{n: 200, err: 0.0, p99_us: 1_200}, s)
    assert {:rollback, "p99" <> _} = v.(p, %{n: 200, err: 0.0, p99_us: 1_500}, s)
    # p99 needs stable evidence; errors do not
    assert {:hold, _} = v.(p, %{n: 200, err: 0.0, p99_us: 9_000}, %{s | n: 10})
    assert {:rollback, _} = v.(p, %{n: 200, err: 0.5, p99_us: 0}, %{n: 0, err: 0.0, p99_us: 0})
    # below min_invocations nothing happens, not even a step
    steps = Map.merge(p, %{"steps" => [5, 50]})
    late = DateTime.add(t0, 3_600)
    assert {:hold, _} = Canary.verdict(steps, %{n: 99, err: 0.9, p99_us: 0}, s, 500, t0, late)
    good = %{n: 200, err: 0.0, p99_us: 400}
    assert {{:step, 5_000}, _} = Canary.verdict(steps, good, s, 500, t0, late)
    # past the last step that is not 100: stay there; a 100 % canary with steps is promoted
    assert {:hold, "healthy; at the last" <> _} = Canary.verdict(steps, good, s, 5_000, t0, late)
    assert {:promote, _} = Canary.verdict(steps, good, s, 10_000, t0, late)
    assert {:off, _} = Canary.verdict(Map.put(p, "enabled", false), good, s, 500, t0, late)
  end

  test "auto_rollback is validated; enabled: false turns the monitor off", c do
    assert {:error, %{code: :invalid_input}} =
             deploy(c, c.v2, %{track: "canary", auto_rollback: %{enabled: "yes"}})

    assert {:error, %{code: :invalid_input}} =
             deploy(c, c.v2, %{track: "canary", auto_rollback: %{p99_floor_us: -1}})

    d = canary(c, %{enabled: false})
    bad = %{n: 1_000, errors: 900, err: 0.9, p99_us: 0}
    assert {:ok, :off} = Canary.check(d.id, stats: %{c.v2.id => bad})
    assert Repo.get!(Deployment, d.id).status == :active
  end

  test "scripts.promote with rollout_bp sets the share by hand and restarts the step clock", c do
    d = canary(c, %{steps: [50, 100]})

    assert {:ok, %{deployment: %{track: :canary, rollout_bp: 3_000, rollout_at: %DateTime{}}}} =
             Ops.run("scripts.promote", c.admin, %{
               env_id: c.env.id,
               script_id: "welcome",
               rollout_bp: 3_000
             })

    assert [%{canary_bp: 3_000}] = handlers(c)
    assert Repo.get!(Deployment, c.stable.id).status == :active

    assert {:ok, %{deployment: %{track: :stable, id: id}}} =
             Ops.run("scripts.promote", c.admin, %{
               env_id: c.env.id,
               script_id: "welcome",
               rollout_bp: 10_000
             })

    assert id == d.id
  end

  test "a canary deploy starts its monitor job; the job holds and snoozes; the sweep restarts lost jobs",
       c do
    start_supervised!({Oban, Keyword.put(Ket.Jobs.options(false, []), :testing, :manual)})

    jobs = fn ->
      Repo.all(from(j in Oban.Job, where: j.worker == "Ket.Scripts.Jobs.CanaryMonitor"))
    end

    d = canary(c, %{})
    did = d.id
    assert [%{args: %{"dpl" => ^did}, state: "scheduled", queue: "default"}] = jobs.()

    # unique per deployment
    assert {:ok, %{conflict?: true}} = CanaryMonitor.start(d.id)
    assert [_] = jobs.()

    # no ClickHouse at the default database: hold and look again in 30 s
    assert {:snooze, 30} = CanaryMonitor.perform(%Oban.Job{args: %{"dpl" => d.id}})

    Repo.delete_all(Oban.Job)
    assert :ok = CanaryMonitor.perform(%Oban.Job{args: %{}})
    assert [%{args: %{"dpl" => ^did}}] = jobs.()

    {:ok, _} =
      Ops.run("scripts.rollback", c.admin, %{
        env_id: c.env.id,
        script_id: "welcome",
        track: "canary"
      })

    assert :ok = CanaryMonitor.perform(%Oban.Job{args: %{"dpl" => d.id}})
    Repo.delete_all(Oban.Job)
    assert :ok = CanaryMonitor.perform(%Oban.Job{args: %{}})
    assert [] = jobs.()
  end
end
