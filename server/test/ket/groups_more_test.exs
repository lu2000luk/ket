defmodule Ket.GroupsMoreTest do
  # `$groupidentify` set_once / unset, PostHog `$group_set`, group_activity (MV) and the group Ops:
  # groups.list (last seen, properties, filters, search, paging), groups.users and groups.of_user (merged
  # identities), groups.property_definitions and groups.update_type (display names, audit). Both app DBs, real
  # ClickHouse; envs isolated.
  use Ket.AnalyticsCase, repo: true

  alias Ket.{Actor, Error, Groups, Ops, Tenancy}
  alias Ket.Audit.Entry
  alias Ket.Ingest.{Compat, Rows}
  alias Ket.QueryFixture, as: F
  alias Ket.Tenancy.{Member, ProjectGrant}

  @host System.get_env("KET_DEPS_HOST", "127.0.0.1")

  setup_all do
    fx = F.setup_db()
    boot = Application.get_env(:ket, :boot, [])

    Application.put_env(
      :ket,
      :boot,
      Keyword.put(boot, :ch_url, "http://ket:ket@#{@host}:18123/#{fx.db}")
    )

    on_exit(fn ->
      Application.put_env(:ket, :boot, boot)
      F.drop(fx)
    end)

    %{fx: fx}
  end

  setup %{fx: fx} do
    {:ok, org} = Tenancy.create_org(%{slug: "acme", name: "Acme"})
    {:ok, p} = Tenancy.create_project(%{org_id: org.id, slug: "app", name: "App"})

    env = fn slug ->
      {:ok, e} =
        Tenancy.create_environment(%{project_id: p.id, slug: slug, name: slug, kind: :custom})

      {:ok, bin} = Ket.ID.decode(e.id, "env")
      {:ok, uuid} = Ecto.UUID.load(bin)
      %{id: e.id, uuid: uuid}
    end

    {:ok, 0} = Groups.register(p.id, "company")
    {:ok, 1} = Groups.register(p.id, "team")

    viewer = Repo.insert!(%Member{email: "v@b.c"})
    admin = Repo.insert!(%Member{email: "a@b.c"})
    nobody = Repo.insert!(%Member{email: "n@b.c"})
    Repo.insert!(%ProjectGrant{project_id: p.id, member_id: viewer.id, role: "viewer"})
    Repo.insert!(%ProjectGrant{project_id: p.id, member_id: admin.id, role: "project_admin"})
    actor = fn m -> %Actor{kind: :member, id: m.id, org_id: org.id, request_id: "req-1"} end

    %{
      fx: fx,
      project: p,
      env: env.("prod"),
      other: env.("dev"),
      viewer: actor.(viewer),
      admin: actor.(admin),
      nobody: actor.(nobody)
    }
  end

  defp ev(name, ts, opts) do
    {name, ts, "anon-1", nil, nil, nil, 0, :crypto.strong_rand_bytes(16),
     ~s({"$group_type":"company","$group_key":"acme"}), opts[:set], opts[:set_once],
     opts[:unset] || [], [], false}
  end

  defp identify(c, events) do
    {enriched, %{}} = Groups.enrich(c.env.id, events)
    {_, data} = Rows.encode(:group_properties, c.env.id, enriched)

    :ok =
      Ket.Analytics.insert_encoded(
        "#{c.fx.db}.group_properties",
        data,
        columns: Rows.columns(:group_properties),
        conn: c.fx.w
      )
  end

  defp run(c, op, actor \\ nil, input) do
    Ops.run(op, actor || c.viewer, Map.put_new(input, "env_id", c.env.id),
      conn: c.fx.r,
      canon_fn: c.fx.canon
    )
  end

  defp usr(n), do: Ket.ID.encode("usr", Ecto.UUID.dump!(F.uuid(n)))

  test "set_once keeps the earliest value and loses to set; unset deletes", c do
    t = 1_793_000_000_000

    identify(c, [
      ev("$groupidentify", t, set_once: ~s({"source":"ads","tier":"a"}), set: ~s({"seats":1})),
      ev("$groupidentify", t + 1000, set_once: ~s({"source":"seo","founded":2001})),
      ev("$groupidentify", t + 2000, set: ~s({"tier":"b"}), unset: ["seats"]),
      ev("$groupidentify", t + 3000, set_once: ~s({"tier":"c"}))
    ])

    assert {:ok, %{properties: p}} =
             run(c, "groups.get", %{"group_type" => "company", "group_key" => "acme"})

    assert p == %{"source" => "ads", "tier" => "b", "founded" => 2001}

    assert {:ok, defs} = run(c, "groups.property_definitions", %{"group_type" => "company"})

    assert defs == [
             %{key: "founded", type: "int", groups: 1},
             %{key: "source", type: "string", groups: 1},
             %{key: "tier", type: "string", groups: 1}
           ]

    assert {:ok, []} =
             run(c, "groups.property_definitions", %{
               "group_type" => "company",
               "env_id" => c.other.id
             })

    assert {:error, %Error{code: :not_found}} =
             run(c, "groups.property_definitions", %{"group_type" => "nope"})
  end

  test "PostHog $groupidentify $group_set is the group's set" do
    body = %{
      "event" => "$groupidentify",
      "distinct_id" => "d1",
      "properties" => %{
        "$group_type" => "company",
        "$group_key" => "acme",
        "$group_set" => %{"plan" => "pro"}
      }
    }

    assert {:ok, _, [e]} = Compat.posthog(body)
    assert e["set"] == %{"plan" => "pro"}

    assert {:ok, _, [e]} =
             Compat.posthog(%{body | "event" => "view"})

    assert e["set"] == nil
  end

  describe "with events" do
    setup c do
      e = c.env.uuid

      F.events(c.fx, [
        # acme: users 1 and 2 (2 merged into 1), last seen 03-05; beta: user 3, last seen 03-06; gamma: user 4
        # with a bot event later (ignored); delta (team core) by user 1
        {"a1", 1, "view", "2026-03-01 10:00:00", env: e, group0: "acme", group1: "core"},
        {"a2", 2, "view", "2026-03-05 10:00:00", env: e, group0: "acme"},
        {"b1", 3, "view", "2026-03-06 10:00:00", env: e, group0: "beta"},
        {"g1", 4, "view", "2026-03-02 10:00:00", env: e, group0: "gamma"},
        {"g2", 4, "view", "2026-03-09 10:00:00", env: e, group0: "gamma", bot: 1},
        # another env: same key, never counted
        {"x1", 9, "view", "2026-03-08 10:00:00", env: c.other.uuid, group0: "acme"}
      ])

      F.group_props(
        c.fx,
        [
          {0, "acme", "plan", ~s("pro"), "string", 1},
          {0, "beta", "plan", ~s("free"), "string", 1},
          {0, "gamma", "plan", ~s("pro"), "string", 1}
        ],
        env: e
      )

      F.group_props(c.fx, [{0, "acme", "plan", ~s("enterprise"), "string", 1}], env: c.other.uuid)

      F.exec!(c.fx, """
      INSERT INTO #{c.fx.db}.user_id_overrides (env_id, from_user_id, to_user_id, from_distinct_id, reason, version, is_deleted, created_at)
      SELECT toUUID('#{e}'), toUUID('#{F.uuid(2)}'), toUUID('#{F.uuid(1)}'), 'x', 'identify', 1, 0, now64(3)
      """)

      F.exec!(c.fx, "SYSTEM RELOAD DICTIONARY #{c.fx.db}.user_overrides_dict")

      :ok
    end

    test "groups.list: last seen first, activity, properties, env isolation", c do
      assert {:ok, %{groups: gs, next: nil}} = run(c, "groups.list", %{"group_type" => "company"})

      assert for(g <- gs, do: {g.group_key, g.event_count, g.users, g.properties}) == [
               {"beta", 1, 1, %{"plan" => "free"}},
               {"acme", 2, 2, %{"plan" => "pro"}},
               {"gamma", 1, 1, %{"plan" => "pro"}}
             ]

      acme = Enum.at(gs, 1)

      assert {acme.first_seen, acme.last_seen} ==
               {~U[2026-03-01 10:00:00.000Z], ~U[2026-03-05 10:00:00.000Z]}

      assert {:ok, %{groups: [%{group_key: "acme", properties: %{"plan" => "enterprise"}}]}} =
               run(c, "groups.list", %{"group_type" => "company", "env_id" => c.other.id})

      assert {:ok, %{groups: [%{group_key: "core"}]}} =
               run(c, "groups.list", %{"group_type" => "team"})
    end

    test "groups.list: property filters, search, paging", c do
      pro = [%{"prop" => "plan", "op" => "eq", "value" => "pro"}]

      assert {:ok, %{groups: gs}} =
               run(c, "groups.list", %{"group_type" => "company", "properties" => pro})

      assert Enum.map(gs, & &1.group_key) == ["acme", "gamma"]

      not_free = [%{"prop" => "plan", "op" => "neq", "value" => "free"}]

      assert {:ok, %{groups: gs}} =
               run(c, "groups.list", %{"group_type" => "company", "properties" => not_free})

      assert Enum.map(gs, & &1.group_key) == ["acme", "gamma"]

      assert {:ok, %{groups: [%{group_key: "gamma"}]}} =
               run(c, "groups.list", %{"group_type" => "company", "search" => "AMM"})

      assert {:ok, %{groups: [a, b], next: next}} =
               run(c, "groups.list", %{"group_type" => "company", "limit" => 2})

      assert {a.group_key, b.group_key} == {"beta", "acme"} and is_binary(next)

      assert {:ok, %{groups: [%{group_key: "gamma"}], next: nil}} =
               run(c, "groups.list", %{"group_type" => "company", "limit" => 2, "after" => next})

      assert {:error, %Error{code: :invalid_input}} =
               run(c, "groups.list", %{"group_type" => "company", "after" => "!!"})

      assert {:error, %Error{code: :not_found}} = run(c, "groups.list", %{"group_type" => "nope"})
    end

    test "groups.users: canonical users, paging; groups.of_user with merged ids", c do
      assert {:ok, %{users: [u], next: nil}} =
               run(c, "groups.users", %{"group_type" => "company", "group_key" => "acme"})

      # users 1 and 2 are one canonical user; its last event in acme is user 2's
      assert {u.user_id, u.event_count, u.last_seen} == {usr(1), 2, ~U[2026-03-05 10:00:00.000Z]}

      assert {:ok, %{users: [%{user_id: u4}], next: nil}} =
               run(c, "groups.users", %{"group_type" => "company", "group_key" => "gamma"})

      assert u4 == usr(4)

      assert {:ok, %{users: [_], next: next}} =
               run(c, "groups.users", %{
                 "group_type" => "team",
                 "group_key" => "core",
                 "limit" => 1
               })

      assert {:ok, %{users: [], next: nil}} =
               run(c, "groups.users", %{
                 "group_type" => "team",
                 "group_key" => "core",
                 "after" => next
               })

      # the merged-away id 2 gives the same groups as 1
      for id <- [usr(1), usr(2)] do
        assert {:ok, %{groups: gs}} = run(c, "groups.of_user", %{"user_id" => id})

        assert for(g <- gs, do: {g.group_type, g.group_key, g.event_count}) == [
                 {"company", "acme", 2},
                 {"team", "core", 1}
               ]
      end

      assert {:ok, %{groups: []}} =
               run(c, "groups.of_user", %{"user_id" => usr(9)})

      assert {:error, %Error{code: :invalid_input}} =
               run(c, "groups.of_user", %{"user_id" => "nope"})
    end

    test "read Ops need users:read", c do
      for {op, input} <- [
            {"groups.list", %{"group_type" => "company"}},
            {"groups.users", %{"group_type" => "company", "group_key" => "acme"}},
            {"groups.of_user", %{"user_id" => usr(1)}},
            {"groups.property_definitions", %{"group_type" => "company"}}
          ] do
        assert {:ok, o} = Ops.fetch(op)
        assert {o.permission, o.scope, o.risk} == {"users:read", :environment, :read}
        assert {:error, %Error{code: :forbidden}} = run(c, op, c.nobody, input)
      end
    end
  end

  test "groups.update_type sets display names, audited; viewers cannot", c do
    input = %{
      "project_id" => c.project.id,
      "group_type" => "company",
      "display_name" => "Organization",
      "display_name_plural" => "Organizations"
    }

    assert {:error, %Error{code: :forbidden}} = Ops.run("groups.update_type", c.viewer, input)

    assert {:ok, %{name: "company", index: 0, display_name: "Organization"}} =
             Ops.run("groups.update_type", c.admin, input)

    assert {:ok, %{display_name: "Organization", display_name_plural: "Orgs"}} =
             Ops.run("groups.update_type", c.admin, %{
               "project_id" => c.project.id,
               "group_type" => "company",
               "display_name_plural" => "Orgs"
             })

    assert {:ok,
            %{
              group_types: [
                %{name: "company", display_name: "Organization", display_name_plural: "Orgs"},
                _
              ]
            }} =
             Ops.run("groups.list_types", c.viewer, %{"env_id" => c.env.id})

    # ids are UUIDv7 (random within a millisecond): compare the two rows unordered
    changes = Repo.all(from e in Entry, where: e.op == "groups.update_type", select: e.changes)

    assert Enum.sort(changes) ==
             Enum.sort([
               %{
                 "display_name" => [nil, "Organization"],
                 "display_name_plural" => [nil, "Organizations"]
               },
               %{"display_name_plural" => ["Organizations", "Orgs"]}
             ])

    # an empty string clears a label
    assert {:ok, %{display_name: nil, display_name_plural: "Orgs"}} =
             Ops.run("groups.update_type", c.admin, %{
               "project_id" => c.project.id,
               "group_type" => "company",
               "display_name" => ""
             })

    # an unknown type is created (public-key events cannot register one), up to 5
    assert {:ok, %{name: "plan", index: 2, display_name: "Organization"}} =
             Ops.run("groups.update_type", c.admin, %{input | "group_type" => "plan"})

    for t <- ~w(t4 t5), do: {:ok, _} = Groups.register(c.project.id, t)

    assert {:error, %Error{code: :invalid_input, details: %{reason: "group_type_limit"}}} =
             Ops.run("groups.update_type", c.admin, %{input | "group_type" => "t6"})
  end

  # the default read pool of ClickHouse (a DuckDB node reads through its owner)
  test "group read Ops default to the Ket.CH.Read pool when no :conn is given", c do
    if c.backend == :clickhouse, do: default_pool(c)
  end

  defp default_pool(c) do
    unless Process.whereis(Ket.CH.Read),
      do: start_supervised!({Ch, F.conn() ++ [name: Ket.CH.Read]})

    identify(c, [ev("$groupidentify", 1_793_000_000_000, set: ~s({"seats":1}))])
    input = %{"env_id" => c.env.id, "group_type" => "company"}

    assert {:ok, [%{key: "seats"}]} =
             Ops.run("groups.property_definitions", c.viewer, input, canon_fn: c.fx.canon)

    assert {:ok, %{groups: _}} =
             Ops.run("groups.list", c.viewer, input, canon_fn: c.fx.canon)
  end
end
