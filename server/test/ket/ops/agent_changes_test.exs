defmodule Ket.Ops.AgentChangesTest do
  # agent.changes_get (07 §5.13, quality pass): the agent's latest change to one object from the audit log, the
  # same run's consecutive changes merged, hidden once anyone else writes the object.
  use Ket.RepoCase, async: true

  alias Ket.{Actor, Ops, Tenancy}
  alias Ket.Agent.Store
  alias Ket.Audit.Entry
  alias Ket.Ops.Agent.ChangesGet
  alias Ket.Tenancy.{Member, Membership}

  @flag "flg_01h455vb4pex5vsknk084sn02q"

  setup do
    {:ok, org} = Tenancy.create_org(%{slug: "acme", name: "Acme"})
    {:ok, prj} = Tenancy.create_project(%{org_id: org.id, slug: "app", name: "App"})

    {:ok, env} =
      Tenancy.create_environment(%{
        project_id: prj.id,
        slug: "dev",
        name: "Dev",
        kind: :development
      })

    {:ok, other} =
      Tenancy.create_environment(%{project_id: prj.id, slug: "stg", name: "Stg", kind: :staging})

    admin = member(org, "admin")
    c = %{org: org, prj: prj, env: env, other: other, admin: admin}
    {:ok, run} = run(c, admin.id, "Roll new-checkout out to half")
    Map.put(c, :run, run)
  end

  defp member(org, role) do
    mem = Repo.insert!(%Member{email: "#{role}#{System.unique_integer([:positive])}@b.c"})
    Repo.insert!(%Membership{org_id: org.id, member_id: mem.id, role: role})
    %Actor{kind: :member, id: mem.id, org_id: org.id, request_id: "req-#{role}"}
  end

  defp run(c, member_id, title) do
    Store.insert_run(%{
      org_id: c.org.id,
      project_id: c.prj.id,
      env_id: c.env.id,
      member_id: member_id,
      status: :completed,
      model_alias: "ket.agent.smart",
      title: title,
      budget_micros: 2_000_000
    })
  end

  # `s` seconds after a fixed start, so the newest-first order never depends on insert timing
  defp entry(c, s, attrs) do
    Repo.insert!(
      struct(
        Entry,
        Map.merge(
          %{
            org_id: c.org.id,
            project_id: c.prj.id,
            env_id: c.env.id,
            actor_kind: "agent",
            actor_id: c.run.id,
            op: "flags.update",
            resource_type: "flags",
            resource_id: @flag,
            changes: %{},
            inserted_at: DateTime.add(~U[2026-03-01 10:00:00.000000Z], s)
          },
          attrs
        )
      )
    )
  end

  defp get(c, input),
    do: Ops.run("agent.changes_get", c.admin, Map.put(input, "env_id", c.env.id))

  defp flag(c), do: get(c, %{"resource_type" => "flags", "resource_id" => @flag})

  test "merges the run's consecutive changes: first before, last after, the fields as summary",
       c do
    entry(c, 0, %{changes: %{"rollout" => [10, 20]}})

    entry(c, 1, %{
      changes: %{"rollout" => [20, 50], "name" => ["A", "B"], "proposal" => [nil, "prp_1"]}
    })

    # an audited read by the agent is not a change
    entry(c, 2, %{op: "read:flags.get"})

    assert {:ok, %{change: ch}} = flag(c)
    assert ch.run_id == c.run.id
    assert ch.summary == "Changed rollout, name"
    assert ch.run_title == "Roll new-checkout out to half"
    assert ch.ops == ["flags.update"]
    assert ch.proposal_ids == ["prp_1"]

    assert ch.changes == [
             %{field: "rollout", before: 10, after: 50},
             %{field: "name", before: "A", after: "B"}
           ]

    assert DateTime.compare(ch.first_at, ch.at) == :lt
  end

  test "a later write by a member hides it; an older one does not", c do
    entry(c, 0, %{actor_kind: "member", actor_id: c.admin.id, changes: %{"rollout" => [0, 10]}})
    entry(c, 1, %{changes: %{"rollout" => [10, 50]}})
    assert {:ok, %{change: %{changes: [%{before: 10, after: 50}]}}} = flag(c)

    entry(c, 2, %{actor_kind: "member", actor_id: c.admin.id, changes: %{"rollout" => [50, 5]}})
    assert {:ok, %{change: nil}} = flag(c)
  end

  test "only the newest run's streak counts", c do
    {:ok, older} = run(c, c.admin.id, "Older run")
    entry(c, 0, %{actor_id: older.id, changes: %{"name" => ["A", "B"]}})
    entry(c, 1, %{changes: %{"rollout" => [10, 50]}})
    assert {:ok, %{change: %{run_id: id, changes: [%{field: "rollout"}]}}} = flag(c)
    assert id == c.run.id
  end

  test "an object the agent never touched has no change", c do
    assert {:ok, %{change: nil}} = flag(c)
  end

  test "a run the caller cannot see: no title; no fields: the Op summary", c do
    someone = member(c.org, "viewer")
    {:ok, private} = run(c, someone.id, "Their private run")
    entry(c, 0, %{actor_id: private.id, changes: %{"flag_id" => [nil, @flag]}})
    viewer = member(c.org, "viewer")

    assert {:ok, %{change: ch}} =
             Ops.run("agent.changes_get", viewer, %{
               "env_id" => c.env.id,
               "resource_type" => "flags",
               "resource_id" => @flag
             })

    assert ch.run_title == nil
    {:ok, op} = Ops.fetch("flags.update")
    assert ch.summary == op.summary
  end

  test "a settings singleton by op, ignoring other environments", c do
    attrs = %{resource_type: "crash_settings", resource_id: nil, op: "crash_settings.update"}
    entry(c, 0, Map.put(attrs, :changes, %{"sample_rate" => [1.0, 0.5]}))

    entry(
      c,
      1,
      Map.merge(attrs, %{
        env_id: c.other.id,
        actor_kind: "member",
        actor_id: c.admin.id,
        changes: %{"sample_rate" => [1.0, 0.1]}
      })
    )

    assert {:ok, %{change: %{changes: [%{field: "sample_rate", after: 0.5}]}}} =
             get(c, %{"resource_type" => "crash_settings", "op" => "crash_settings.*"})
  end

  test "summary: ids are references, long lists are cut" do
    f = &%{field: &1, before: nil, after: 1}
    assert ChangesGet.summary([f.("script_id")]) == nil
    assert ChangesGet.summary(Enum.map(~w(a b c d e), f)) == "Changed a, b, c and 2 more"
  end

  test "a script's child Ops (a new version, a deploy) count as its changes", c do
    scr = "scr_01h455vb4pex5vsknk084sn02q"

    entry(c, 0, %{
      op: "script_versions.create",
      resource_type: "script_versions",
      resource_id: "ver_1",
      changes: %{"script_id" => [nil, scr], "source" => [nil, "export default {}"]}
    })

    entry(c, 1, %{
      op: "scripts.deploy",
      resource_type: "scripts",
      resource_id: nil,
      changes: %{"script_id" => [nil, scr], "rollout_bp" => [nil, 500]}
    })

    # another script's version is not this one's
    entry(c, 2, %{
      op: "script_versions.create",
      resource_type: "script_versions",
      resource_id: "ver_2",
      changes: %{"script_id" => [nil, "scr_other"]}
    })

    assert {:ok, %{change: ch}} =
             get(c, %{"resource_type" => "scripts", "resource_id" => scr})

    assert ch.ops == ["script_versions.create", "scripts.deploy"]
    assert ch.summary == "Changed source, rollout_bp"
  end

  test "an object's change in another environment is not this page's", c do
    entry(c, 0, %{env_id: c.other.id, changes: %{"rollout" => [10, 50]}})
    assert {:ok, %{change: nil}} = flag(c)

    # project-wide entries (no env) count everywhere
    entry(c, 1, %{env_id: nil, changes: %{"name" => ["A", "B"]}})
    assert {:ok, %{change: %{changes: [%{field: "name"}]}}} = flag(c)
  end

  test "the agent's reads after a write do not push it out of the window", c do
    entry(c, 0, %{changes: %{"rollout" => [10, 50]}})
    for s <- 1..60, do: entry(c, s, %{op: "read:flags.get"})
    assert {:ok, %{change: %{changes: [%{field: "rollout"}]}}} = flag(c)
  end
end
