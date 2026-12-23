defmodule Ket.AlertRules.KrmStateTest do
  # #556 (26 §14): the KRM monitor-state metrics of ops alert rules (krm.offline, krm.buffer, krm.config; app DB, no
  # analytics) fire and resolve with filters and group_by, route and honour quiet hours as every #232 rule does,
  # the KRM rules are seeded disabled (also into orgs seeded before them, once), and the metric checks refuse
  # malformed KRM rules.
  use Ket.RepoCase

  alias Ket.AlertRules
  alias Ket.AlertRules.{Delivery, Incident, Rule}
  alias Ket.Krm.{Monitor, Profile}
  alias Ket.Ops
  alias Ket.Tenancy
  alias Ket.Test.ConnectorsFixture

  @t0 ~U[2026-12-07 10:00:00Z]

  setup do
    c = ConnectorsFixture.tenancy()
    opts = Ket.Jobs.options(false, Ket.Application.jobs())
    start_supervised!({Oban, Keyword.put(opts, :testing, :manual)})
    Application.put_env(:ket, Ket.Alerts, allow_hosts: ["127.0.0.1"])
    on_exit(fn -> Application.delete_env(:ket, Ket.Alerts) end)
    :ok = AlertRules.seed(c.org)
    c
  end

  defp monitor!(c, name, attrs \\ %{}) do
    Repo.insert!(
      struct(
        %Monitor{
          org_id: c.org,
          project_id: c.project,
          env_id: c.env,
          name: name,
          state: "online"
        },
        attrs
      )
    )
  end

  defp set!(m, changes),
    do: Repo.update_all(from(x in Monitor, where: x.id == ^m.id), set: changes)

  defp rule!(c, scope, attrs) do
    {:ok, r} = Ops.run("alert_rules.create", c.admin, Map.merge(scope, attrs))
    Repo.get!(Rule, r.id)
  end

  defp env(c), do: %{org_id: c.org, project_id: c.project, env_id: c.env}
  defp eval(rule, at \\ @t0), do: AlertRules.evaluate_rule(Repo.get!(Rule, rule.id), at)

  defp open(rule),
    do:
      Repo.all(
        from i in Incident,
          where: i.rule_id == ^rule.id and i.state in [:pending, :firing],
          order_by: i.dedup_key
      )

  test "krm.offline: per monitor, by profile and label, an org rule labels the env; resolves on contact",
       c do
    {:ok, p} =
      Repo.insert(%Profile{
        org_id: c.org,
        project_id: c.project,
        env_id: c.env,
        name: "linux-web"
      })

    web = monitor!(c, "web-1", %{labels: %{"role" => "web"}, profile_ids: [p.id]})
    db = monitor!(c, "db-1", %{labels: %{"role" => "db"}, state: "offline"})
    _off = monitor!(c, "old-1", %{state: "offline", enabled: false})
    _new = monitor!(c, "new-1", %{state: "pending"})

    per =
      rule!(c, env(c), %{
        name: "o",
        metric: "krm.offline",
        op: ">",
        threshold: 0,
        group_by: ["monitor"]
      })

    web_only =
      rule!(c, env(c), %{
        name: "w",
        metric: "krm.offline",
        op: ">",
        threshold: 0,
        filters: %{"profile" => "linux-*", "role" => "web"}
      })

    org = rule!(c, %{org_id: c.org}, %{name: "g", metric: "krm.offline", op: ">", threshold: 0})

    for r <- [per, web_only, org], do: :ok = eval(r)

    # the disabled monitor and the pending one never count
    assert [%{labels: %{"monitor" => "db-1"}, value: 1.0, state: :firing}] = open(per)
    assert open(web_only) == []
    assert [%{labels: %{"env" => env_id}, value: 1.0, env_id: env_id}] = open(org)
    assert env_id == c.env

    set!(web, state: "offline")
    :ok = eval(web_only)
    assert [%{value: 1.0}] = open(web_only)

    # contact: both back online, every rule resolves (resolve_after 2 by default)
    set!(web, state: "online")
    set!(db, state: "degraded")

    for at <- [@t0, DateTime.add(@t0, 60)], r <- [per, web_only, org], do: :ok = eval(r, at)
    assert Enum.flat_map([per, web_only, org], &open/1) == []
  end

  test "krm.buffer: dropping, oldest_age_s and bytes of reachable monitors", c do
    a =
      monitor!(c, "web-1", %{
        buffer: %{"dropping" => true, "oldest_age_s" => 900},
        buffer_bytes: 4096
      })

    _b = monitor!(c, "web-2", %{buffer: %{"dropping" => true}, state: "offline"})

    drop =
      rule!(c, env(c), %{
        name: "d",
        metric: "krm.buffer",
        op: ">",
        threshold: 0,
        group_by: ["monitor"]
      })

    age =
      rule!(c, env(c), %{
        name: "a",
        metric: "krm.buffer",
        filters: %{"measure" => "oldest_age_s"},
        op: ">",
        threshold: 600
      })

    bytes =
      rule!(c, env(c), %{
        name: "b",
        metric: "krm.buffer",
        aggregation: "sum",
        filters: %{"measure" => "bytes"},
        op: ">=",
        threshold: 4096
      })

    for r <- [drop, age, bytes], do: :ok = eval(r)
    # web-2 is offline: krm.offline covers it, its stale buffer stats do not page
    assert [%{labels: %{"monitor" => "web-1"}}] = open(drop)
    assert [%{value: 900.0}] = open(age)
    assert [%{value: 4096.0}] = open(bytes)

    set!(a, buffer: %{"dropping" => false, "oldest_age_s" => 5}, buffer_bytes: 0)
    for at <- [@t0, DateTime.add(@t0, 60)], r <- [drop, age, bytes], do: :ok = eval(r, at)
    assert Enum.flat_map([drop, age, bytes], &open/1) == []
  end

  test "krm.config: a rejected version fires until an ack clears it", c do
    m = monitor!(c, "web-1", %{config_error: "unknown key collectors.foo"})
    _ok = monitor!(c, "web-2")

    rule =
      rule!(c, env(c), %{
        name: "c",
        metric: "krm.config",
        op: ">",
        threshold: 0,
        group_by: ["monitor"],
        resolve_after: 1
      })

    :ok = eval(rule)
    assert [%{labels: %{"monitor" => "web-1"}, value: 1.0}] = open(rule)

    set!(m, config_error: nil)
    :ok = eval(rule, DateTime.add(@t0, 60))
    assert open(rule) == []
  end

  test "routes and quiet hours behave as for every rule", c do
    {:ok, _} =
      Ops.run(
        "integrations.create",
        c.admin,
        Map.merge(env(c), %{
          kind: "ntfy",
          name: "ops-ntfy",
          config: %{"url" => "http://127.0.0.1:9/ntfy", "topic" => "ops"}
        })
      )

    monitor!(c, "web-1", %{state: "offline"})

    loud =
      rule!(c, env(c), %{
        name: "l",
        metric: "krm.offline",
        op: ">",
        threshold: 0,
        severity: "error",
        routes: [%{integration: "ops-ntfy"}]
      })

    quiet =
      rule!(c, env(c), %{
        name: "q",
        metric: "krm.offline",
        op: ">",
        threshold: 0,
        severity: "warning",
        routes: [
          %{integration: "ops-ntfy", quiet_hours: %{from: "09:00", to: "11:00", mode: "suppress"}}
        ]
      })

    for r <- [loud, quiet], do: :ok = eval(r)
    [l] = open(loud)
    [q] = open(quiet)
    assert [%{status: :pending}] = Repo.all(from d in Delivery, where: d.incident_id == ^l.id)
    assert [%{status: :suppressed}] = Repo.all(from d in Delivery, where: d.incident_id == ^q.id)
  end

  test "the KRM rules are seeded disabled, also once into an org seeded before them", c do
    # the Railway rules on krm.metric (27 §8.3) are their own set
    krm =
      Repo.all(
        from r in Rule,
          where:
            r.org_id == ^c.org and r.seeded and like(r.metric, "krm.%") and
              not like(r.name, "Railway %")
      )

    assert length(krm) == 7
    refute Enum.any?(krm, & &1.enabled)
    assert Enum.all?(krm, &(&1.routes == []))
    assert %{no_data: :keep} = Enum.find(krm, &(&1.name == "TLS certificate expiring"))
    assert %{no_data: :alert} = Enum.find(krm, &(&1.name == "Node disk almost full"))

    assert %{
             no_data: :keep,
             group_by: ["monitor", "watch"],
             filters: %{"alert_if_absent" => "true"}
           } =
             Enum.find(krm, &(&1.name == "Watched process down"))

    # an org seeded before #556: no marker, no KRM rules; the next tick seeds them, the one after does not
    Repo.delete_all(
      from r in Rule,
        where:
          like(r.metric, "krm.%") or like(r.name, "Railway %") or like(r.name, "Cloudflare %")
    )

    Repo.update_all(from(r in Rule, where: r.seeded), set: [enabled: false])
    org = Tenancy.get_org(c.org)
    {:ok, _} = Tenancy.update_org(org, %{settings: %{}})
    :ok = AlertRules.evaluate(@t0)
    :ok = AlertRules.evaluate(@t0)

    assert Repo.aggregate(
             from(r in Rule, where: like(r.metric, "krm.%") and not like(r.name, "Railway %")),
             :count
           ) == 7

    assert Repo.aggregate(from(r in Rule, where: like(r.name, "Railway %")), :count) == 5

    # and the Cloudflare rules (28 §15.4, §19 idea 9): delivery, errors, exceptions and missed cron runs
    cloudflare = Repo.all(from(r in Rule, where: like(r.name, "Cloudflare %")))
    assert length(cloudflare) == 4
    refute Enum.any?(cloudflare, & &1.enabled)
  end

  test "the metric checks refuse malformed KRM rules", c do
    bad = fn attrs ->
      assert {:error, %Ket.Error{code: :invalid_input, message: msg}} =
               Ops.run(
                 "alert_rules.create",
                 c.admin,
                 Map.merge(env(c), Map.put(attrs, :name, "x"))
               )

      msg
    end

    base = %{metric: "krm.metric", op: ">", threshold: 1}
    assert bad.(base) =~ "needs filter metric"
    assert bad.(Map.put(base, :filters, %{"metric" => "system.*"})) =~ "no *"
    assert bad.(Map.merge(base, %{filters: %{"metric" => "m", "bad key" => "x"}})) =~ "keys"

    assert bad.(Map.merge(base, %{filters: %{"metric" => "m"}, group_by: ["profile"]})) =~
             "group_by"

    assert bad.(Map.merge(base, %{filters: %{"metric" => "m"}, aggregation: "ratio"})) =~
             "aggregates"

    assert bad.(%{metric: "krm.buffer", op: ">", threshold: 0, filters: %{"measure" => "x"}}) =~
             "measure"

    assert bad.(%{metric: "krm.offline", op: ">", threshold: 0, filters: %{"measure" => "bytes"}}) =~
             "measure"

    # any label is a valid key; no_data defaults to alert only for krm.metric
    r =
      rule!(c, env(c), %{
        name: "ok",
        metric: "krm.metric",
        filters: %{"metric" => "system.cpu.utilization", "host.name" => "web-*"},
        group_by: ["monitor", "host.name"],
        op: ">",
        threshold: 0.9
      })

    assert r.no_data == :alert

    assert rule!(c, env(c), %{name: "o", metric: "krm.offline", op: ">", threshold: 0}).no_data ==
             :keep
  end
end
