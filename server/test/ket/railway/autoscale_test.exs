defmodule Ket.Railway.AutoscaleTest do
  # Railway autoscaling and more (#574, 27 §16 ideas 7, 8 and 11): railway_autoscale.* rules scaling out, in and on
  # a schedule on fixture metrics within their bounds and cooldown (each action an rsc_ change and an audit row),
  # the dry run, writes to another tracked service refused until allow_writes, and RailQL through
  # integrations.query. Against Ket.Test.FakeRailway; node-global app env and Oban: not async.
  use Ket.RepoCase, async: false

  import Ecto.Query, only: [from: 2]

  alias Ket.{Actor, Integrations, Ops, Railway, Tenancy}
  alias Ket.Audit.Entry
  alias Ket.Railway.{Autoscale, AutoscaleRule, Env, Scale, ScaleChange}
  alias Ket.Tenancy.{Member, Membership, ProjectGrant}
  alias Ket.Test.FakeRailway

  @fixtures Path.expand("../../fixtures/railway", __DIR__)
  @eu "europe-west4-drams3a"
  @pg [app_db_url: "postgres://k@db/ket", analytics_db: :clickhouse, storage_url: "s3://ket"]
  @minute 60_000

  setup do
    saved = Application.get_env(:ket, Ket.Railway)
    saved_boot = Application.get_env(:ket, :boot)
    fake = FakeRailway.start()
    rw = Path.join(@fixtures, "env/new.json") |> File.read!() |> Jason.decode!() |> Env.read()

    Application.put_env(:ket, Ket.Railway,
      env: rw,
      adaptations: [],
      api_url: fake.url,
      allow_hosts: ["127.0.0.1"]
    )

    Application.put_env(:ket, :boot, Keyword.merge(saved_boot || [], @pg))
    opts = Ket.Jobs.options(false, Ket.Application.jobs())
    start_supervised!({Oban, Keyword.put(opts, :testing, :manual)})

    on_exit(fn ->
      FakeRailway.stop(fake)
      Application.put_env(:ket, Ket.Railway, saved || [])
      Application.put_env(:ket, :boot, saved_boot || [])
    end)

    suffix = Base.encode16(:crypto.strong_rand_bytes(4), case: :lower)
    token = "rw-project-" <> suffix

    FakeRailway.put_token(fake, token, %{
      kind: :project,
      project_id: rw.project_id,
      environment_id: rw.environment_id,
      service_id: rw.service_id,
      workspace_id: "ws-acme"
    })

    {:ok, org} = Tenancy.create_org(%{slug: "as-" <> suffix, name: "Acme"})
    {:ok, prj} = Tenancy.create_project(%{org_id: org.id, slug: "app", name: "App"})

    {:ok, env} =
      Tenancy.create_environment(%{
        project_id: prj.id,
        slug: "prod",
        name: "P",
        kind: :production
      })

    m = Repo.insert!(%Member{email: "o-#{suffix}@b.c"})
    Repo.insert!(%Membership{org_id: org.id, member_id: m.id, role: "owner"})
    owner = %Actor{kind: :member, id: m.id, org_id: org.id}

    assert {:ok, _} =
             Ops.run("railway.connect", owner, %{
               "org_id" => org.id,
               "token" => token,
               "env_id" => env.id,
               "services" => ["svc-pg"]
             })

    %{fake: fake, rw: rw, org: org.id, owner: owner, env: env, i: Railway.connection()}
  end

  # a KRM reader answering `value_at.(ts)` every minute up to `upto` (ms)
  # (no service monitor in these tests: the rule falls back to the railway.service_id label)
  defp reader(value_at, upto) do
    fn _env_id, q ->
      labels = %{"railway.service_id" => Env.current().service_id}

      points =
        for ts <-
              Stream.iterate(q.from, &(&1 + @minute)) |> Enum.take_while(&(&1 <= min(q.to, upto))),
            do: [ts, value_at.(ts)]

      other = %{labels: %{"railway.service_id" => "x"}, points: [[q.from, 99.0]]}
      {:ok, %{series: [%{labels: labels, points: points}, other]}}
    end
  end

  defp now, do: div(System.system_time(:millisecond), @minute) * @minute

  defp rule(c, attrs) do
    assert {:ok, r} =
             Ops.run("railway_autoscale.create", c.owner, Map.merge(%{"org_id" => c.org}, attrs))

    r
  end

  defp cpu(c, extra \\ %{}) do
    rule(
      c,
      Map.merge(
        %{
          "name" => "cpu",
          "kind" => "metric",
          "enabled" => true,
          "metric" => %{"metric" => "railway.cpu"},
          "scale_out_above" => 0.8,
          "scale_in_below" => 0.3,
          "max" => 3,
          "cooldown_s" => 600
        },
        extra
      )
    )
  end

  defp scale_state(c, n) do
    Path.join(@fixtures, "KetScaleState.json")
    |> File.read!()
    |> String.replace("{{service_id}}", c.rw.service_id)
    |> String.replace("{{project_id}}", c.rw.project_id)
    |> String.replace("{{environment_id}}", c.rw.environment_id)
    |> Jason.decode!()
    |> put_in(["serviceInstance", "numReplicas"], n)
    |> put_in(["environment", "config", "services", c.rw.service_id, "deploy", "numReplicas"], n)
  end

  defp changes, do: Repo.all(from x in ScaleChange, order_by: x.id)

  defp done!(id),
    do: Repo.update_all(from(x in ScaleChange, where: x.id == ^id), set: [state: :done])

  defp stored(c, name), do: Repo.get_by!(AutoscaleRule, integration_id: c.i.id, name: name)

  describe "rules" do
    test "create, get, list, update and delete; bad rules are invalid_input", c do
      r = cpu(c)

      assert %{name: "cpu", kind: "metric", enabled: true, min: 1, max: 3, step: 1, for_s: 300} =
               r

      assert r.metric["agg"] == "avg" and r.metric["combine"] == "avg"

      assert {:error, %Ket.Error{code: :conflict, details: %{reason: "taken"}}} =
               Ops.run("railway_autoscale.create", c.owner, %{
                 "org_id" => c.org,
                 "name" => "cpu",
                 "kind" => "metric"
               })

      for {bad, why} <- [
            {%{"min" => 5, "max" => 3}, "max"},
            {%{"max" => nil}, "max: required"},
            {%{"cooldown_s" => 30}, "cooldown_s"},
            {%{"scale_out_above" => 0.2, "scale_in_below" => 0.5}, "below"},
            {%{"metric" => nil, "scale_out_above" => 1}, "metric"},
            {%{"regions" => ["Not A Region"]}, "regions"}
          ] do
        attrs =
          Map.merge(
            %{
              "name" => "bad",
              "kind" => "metric",
              "metric" => %{"metric" => "m"},
              "scale_out_above" => 1,
              "max" => 4
            },
            bad
          )

        assert {:error, %Ket.Error{code: :invalid_input} = e} =
                 Ops.run("railway_autoscale.create", c.owner, Map.put(attrs, "org_id", c.org))

        assert inspect(e) =~ why
      end

      assert {:error, %Ket.Error{code: :invalid_input, message: "schedule.windows.from" <> _}} =
               Ops.run("railway_autoscale.create", c.owner, %{
                 "org_id" => c.org,
                 "name" => "nights",
                 "kind" => "schedule",
                 "schedule" => %{
                   "default" => 1,
                   "windows" => [%{"from" => "25:00", "to" => "06:00", "replicas" => 2}]
                 }
               })

      assert {:ok, %{items: [%{name: "cpu"}], next: nil}} =
               Ops.run("railway_autoscale.list", c.owner, %{"org_id" => c.org})

      # a metric rule that scales out keeps a max
      assert {:error, %Ket.Error{code: :invalid_input, message: "max: required" <> _}} =
               Ops.run("railway_autoscale.update", c.owner, %{
                 "org_id" => c.org,
                 "name" => "cpu",
                 "max" => nil
               })

      assert {:ok, %{max: 5, cooldown_s: 900, scale_out_above: 0.8}} =
               Ops.run("railway_autoscale.update", c.owner, %{
                 "org_id" => c.org,
                 "name" => "cpu",
                 "max" => 5,
                 "cooldown_s" => 900
               })

      assert [%Entry{changes: %{"cooldown_s" => [600, 900], "max" => [3, 5]}}] =
               Repo.all(from e in Entry, where: e.op == "railway_autoscale.update")

      assert {:ok, %{name: "cpu", deleted: true}} =
               Ops.run("railway_autoscale.delete", c.owner, %{"org_id" => c.org, "name" => "cpu"})

      assert {:error, %Ket.Error{code: :not_found}} =
               Ops.run("railway_autoscale.get", c.owner, %{"org_id" => c.org, "name" => "cpu"})
    end
  end

  describe "metric rules" do
    test "scale out above the threshold, then cooldown, then out again up to max", c do
      cpu(c)
      t = now()
      read = reader(fn _ -> 0.93 end, t)

      assert %{"cpu" => "scale_out"} = Autoscale.tick(now: t, read: read)
      assert [ch] = changes()
      assert "rsc_" <> _ = ch.id
      assert ch.before == %{@eu => 2} and ch.after == %{@eu => 3}
      assert ch.actor == "railway_autoscale:cpu"
      assert ch.reason =~ "autoscale cpu: scale_out (railway.cpu avg 0.93)"

      assert [%Entry{actor_kind: "system", resource_id: "cpu"} = e] =
               Repo.all(from e in Entry, where: e.op == "railway_autoscale.action")

      assert e.changes["change_id"] == [nil, ch.id]
      assert stored(c, "cpu").last_change_id == ch.id

      # the change is open: nothing more is sent
      assert %{"cpu" => "in_flight"} =
               Autoscale.tick(now: t + @minute, read: reader(fn _ -> 0.93 end, t + @minute))

      done!(ch.id)

      # within the cooldown
      later = t + 5 * @minute

      assert %{"cpu" => "cooldown"} =
               Autoscale.tick(now: later, read: reader(fn _ -> 0.95 end, later))

      # after it (Railway still reports 2 replicas in the fixture: 3 again, never above max)
      later = t + 11 * @minute

      assert %{"cpu" => "scale_out"} =
               Autoscale.tick(now: later, read: reader(fn _ -> 0.95 end, later))

      assert [_, ch2] = changes()
      assert ch2.after == %{@eu => 3}

      done!(ch2.id)

      Ops.run("railway_autoscale.update", c.owner, %{
        "org_id" => c.org,
        "name" => "cpu",
        "max" => 2
      })

      later = t + 30 * @minute

      assert %{"cpu" => "hold"} =
               Autoscale.tick(now: later, read: reader(fn _ -> 0.99 end, later))

      assert length(changes()) == 2
    end

    test "scale in below the threshold down to min; a short or stale window holds", c do
      cpu(c, %{"min" => 1})
      t = now()

      # one minute below the threshold in a 5-minute window is not enough
      read = reader(fn ts -> if ts >= t - @minute, do: 0.1, else: 0.5 end, t)
      assert %{"cpu" => "hold"} = Autoscale.tick(now: t, read: read)

      # the newest point is 10 minutes old
      assert %{"cpu" => "no_data"} =
               Autoscale.tick(now: t, read: reader(fn _ -> 0.1 end, t - 10 * @minute))

      assert changes() == []

      assert %{"cpu" => "scale_in"} = Autoscale.tick(now: t, read: reader(fn _ -> 0.1 end, t))
      assert [%{before: %{@eu => 2}, after: %{@eu => 1}}] = changes()
    end

    test "disabled rules are not evaluated; the dry run replays the last hour", c do
      r = cpu(c, %{"enabled" => false, "cooldown_s" => 900})
      t = now()
      assert Autoscale.tick(now: t, read: reader(fn _ -> 0.99 end, t)) == %{}

      # high for the last 20 minutes: out once the window fills, again after the 15-minute cooldown, then max
      read = reader(fn ts -> if ts > t - 20 * @minute, do: 0.95, else: 0.5 end, t)
      {:ok, rule} = Autoscale.fetch(c.i, r.name)
      assert {:ok, d} = Autoscale.dry_run(c.i, rule, now: t, read: read, layout: %{@eu => 1})
      assert d.layout == %{@eu => 1} and d.final == %{@eu => 3} and d.actions == 2
      assert [%{decision: "scale_out", acted: true} | _] = d.steps
      assert Enum.any?(d.steps, &(&1.decision == "cooldown"))
      assert changes() == []

      # the Op starts from Railway's layout (2 in the fixture) or the one given
      rule(c, %{
        "name" => "three",
        "kind" => "schedule",
        "schedule" => %{
          "default" => 3,
          "windows" => [%{"from" => "00:00", "to" => "00:00", "replicas" => 3}]
        }
      })

      assert {:ok, %{layout: %{@eu => 2}, final: %{@eu => 3}, actions: 1}} =
               Ops.run("railway_autoscale.evaluate", c.owner, %{
                 "org_id" => c.org,
                 "name" => "three"
               })

      assert {:ok, %{layout: %{@eu => 3}, actions: 0, steps: []}} =
               Ops.run("railway_autoscale.evaluate", c.owner, %{
                 "org_id" => c.org,
                 "name" => "three",
                 "layout" => %{@eu => 3}
               })

      assert changes() == []
    end

    test "two rules on one service share the cooldown", c do
      cpu(c)
      t = now()
      read = reader(fn _ -> 0.93 end, t)
      assert %{"cpu" => "scale_out"} = Autoscale.tick(now: t, read: read)
      [ch] = changes()
      done!(ch.id)

      # a schedule on the same service, past its own (never started) cooldown, waits for the cpu rule's
      rule(c, %{
        "name" => "nights",
        "kind" => "schedule",
        "enabled" => true,
        "schedule" => %{
          "default" => 1,
          "windows" => [%{"from" => "00:00", "to" => "00:00", "replicas" => 1}]
        }
      })

      later = t + 5 * @minute

      assert %{"nights" => "cooldown"} =
               Autoscale.tick(now: later, read: reader(fn _ -> 0.5 end, later))

      assert length(changes()) == 1
    end
  end

  describe "schedule rules" do
    test "follow the window in force, bounded by max, and hold without a Railway call", c do
      # a window covering every day around the clock: 08:00 to 08:00 is in force all day
      rule(c, %{
        "name" => "hours",
        "kind" => "schedule",
        "enabled" => true,
        "max" => 4,
        "schedule" => %{
          "timezone" => "Europe/Rome",
          "default" => 1,
          "windows" => [%{"from" => "08:00", "to" => "08:00", "replicas" => 6}]
        }
      })

      t = now()
      assert %{"hours" => "schedule"} = Autoscale.tick(now: t)
      assert [%{before: %{@eu => 2}, after: %{@eu => 4}} = ch] = changes()
      done!(ch.id)

      assert %{"hours" => "cooldown"} = Autoscale.tick(now: t + @minute)

      # past the cooldown, Railway at 4 now: hold, and the next minutes hold without a Railway read
      FakeRailway.put_answers(c.fake, "KetScaleState", [scale_state(c, 4)])
      assert %{"hours" => "hold"} = Autoscale.tick(now: t + 11 * @minute)
      assert stored(c, "hours").last_evaluation["read_at"] == t + 11 * @minute
      reads = length(FakeRailway.calls(c.fake))
      assert %{"hours" => "hold"} = Autoscale.tick(now: t + 12 * @minute)
      assert length(FakeRailway.calls(c.fake)) == reads
      assert length(changes()) == 1
    end

    test "target/2 picks the window by local time, overnight windows wrap" do
      s = %{
        "timezone" => "Europe/Rome",
        "default" => 2,
        "windows" => [
          %{"days" => [1, 2, 3, 4, 5], "from" => "08:00", "to" => "20:00", "replicas" => 4},
          %{"days" => [5], "from" => "22:00", "to" => "02:00", "replicas" => 3}
        ]
      }

      at = fn iso ->
        iso |> DateTime.from_iso8601() |> elem(1) |> DateTime.to_unix(:millisecond)
      end

      # Wednesday 9 December 2026, 10:00 in Rome (09:00 UTC)
      assert Autoscale.target(s, at.("2026-12-09T09:00:00Z")) == 4
      assert Autoscale.target(s, at.("2026-12-09T19:30:00Z")) == 2
      # Friday 23:00 and Saturday 01:00 in Rome
      assert Autoscale.target(s, at.("2026-12-11T22:00:00Z")) == 3
      assert Autoscale.target(s, at.("2026-12-12T00:00:00Z")) == 3
      assert Autoscale.target(s, at.("2026-12-12T02:00:00Z")) == 2
    end
  end

  describe "another service" do
    test "writes are refused until allow_writes; reads work while tracked", c do
      assert {:ok, %{own: false, service_id: "svc-pg", replicas: [_, _] = replicas}} =
               Ops.run("railway_scale.get", c.owner, %{
                 "org_id" => c.org,
                 "service_id" => "svc-pg"
               })

      assert Enum.all?(replicas, &(&1.clustered == nil and &1.node == nil))

      assert {:error, %Ket.Error{code: :not_found}} =
               Ops.run("railway_scale.get", c.owner, %{
                 "org_id" => c.org,
                 "service_id" => "svc-other"
               })

      for {op, input} <- [
            {"railway_scale.preview", %{"layout" => %{@eu => 2}}},
            {"railway_scale.apply", %{"layout" => %{@eu => 2}, "accept_warnings" => true}},
            {"railway_settings.apply_recommended", %{}},
            {"railway_limits.update", %{"vcpus" => 2}},
            {"railway_autoscale.create",
             %{
               "name" => "pg",
               "kind" => "metric",
               "metric" => %{"metric" => "m"},
               "scale_out_above" => 1,
               "max" => 4
             }}
          ] do
        assert {:error, %Ket.Error{code: :conflict, details: %{reason: "writes_off"}}} =
                 Ops.run(
                   op,
                   c.owner,
                   Map.merge(input, %{"org_id" => c.org, "service_id" => "svc-pg"})
                 ),
               op
      end

      # allow_writes needs integrations:admin
      dev = member(c, "developer")

      assert {:error, %Ket.Error{code: :forbidden}} =
               Ops.run("railway_services.update", dev, %{
                 "org_id" => c.org,
                 "id" => "railway",
                 "service_id" => "svc-pg",
                 "allow_writes" => true
               })

      assert {:ok, %{allow_writes: true}} =
               Ops.run("railway_services.update", c.owner, %{
                 "org_id" => c.org,
                 "id" => "railway",
                 "service_id" => "svc-pg",
                 "allow_writes" => true
               })

      assert {:ok, %{after: %{@eu => 3}}} =
               Ops.run("railway_scale.apply", c.owner, %{
                 "org_id" => c.org,
                 "service_id" => "svc-pg",
                 "layout" => %{@eu => 3},
                 "accept_warnings" => true
               })

      assert [%{service_id: "svc-pg"}] = changes()

      assert {:ok, %{items: [%{service_id: "svc-pg"}]}} =
               Ops.run("railway_scale.changes", c.owner, %{
                 "org_id" => c.org,
                 "service_id" => "svc-pg"
               })

      assert {:ok, %{items: []}} =
               Ops.run("railway_scale.changes", c.owner, %{
                 "org_id" => c.org,
                 "service_id" => c.rw.service_id
               })

      assert {:ok, %{service_id: "svc-pg"}} =
               Ops.run("railway_autoscale.create", c.owner, %{
                 "org_id" => c.org,
                 "name" => "pg",
                 "kind" => "metric",
                 "service_id" => "svc-pg",
                 "metric" => %{"metric" => "m"},
                 "scale_out_above" => 1,
                 "max" => 4
               })
    end
  end

  describe "RailQL" do
    test "off by default; on, integrations.query passes the query through and returns the rows",
         c do
      q = %{
        "org_id" => c.org,
        "id" => "railway",
        "query" => %{"query" => "http | where status >= 500"}
      }

      assert {:error, %Ket.Error{message: msg}} = Ops.run("integrations.query", c.owner, q)
      assert msg =~ "RailQL is off"

      {:ok, _, _} = Integrations.update(%{org_id: c.org}, c.i.id, %{config: %{"railql" => true}})

      assert {:ok, %{result: r}} = Ops.run("integrations.query", c.owner, q)
      assert r["kind"] == "rows" and r["cursor"] == "c-0001" and r["more"] == true
      assert [%{"name" => "timestamp"} | _] = r["columns"]
      assert [["2026-12-09T10:00:01Z", "api", "/checkout", 502, 1830] | _] = r["rows"]
      assert length(r["rows"]) == 3

      assert [%{vars: %{"query" => "http | where status >= 500", "startDate" => _}}] =
               c.fake |> FakeRailway.calls() |> Enum.filter(&(&1.op == "KetRailql"))

      assert {:error, _} =
               Ops.run("integrations.query", c.owner, put_in(q, ["query", "step_s"], 0))
    end
  end

  # an org member with project role `role` on the install's project
  defp member(c, role) do
    m = Repo.insert!(%Member{email: "#{role}-#{System.unique_integer([:positive])}@b.c"})
    Repo.insert!(%Membership{org_id: c.org, member_id: m.id, role: "member"})
    Repo.insert!(%ProjectGrant{project_id: c.env.project_id, member_id: m.id, role: role})
    %Actor{kind: :member, id: m.id, org_id: c.org}
  end

  test "Scale.list filters by service", c do
    assert {:ok, t} = Railway.own_service()
    assert {:ok, {[], false}} = Scale.list(t, service_id: "svc-pg")
    assert c.i.id == t.install.id
  end
end
