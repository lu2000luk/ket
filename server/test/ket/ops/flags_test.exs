defmodule Ket.Ops.FlagsTest do
  use Ket.RepoCase, async: true

  alias Ket.{Actor, Error, Ops, Tenancy}
  alias Ket.Audit.Entry
  alias Ket.Tenancy.{Member, ProjectGrant}

  setup do
    {:ok, org} = Tenancy.create_org(%{slug: "acme", name: "Acme"})
    {:ok, p} = Tenancy.create_project(%{org_id: org.id, slug: "app", name: "App"})

    {:ok, prod} =
      Tenancy.create_environment(%{project_id: p.id, slug: "prod", name: "P", kind: :production})

    {:ok, stg} =
      Tenancy.create_environment(%{project_id: p.id, slug: "stg", name: "S", kind: :staging})

    %{org: org, p: p, prod: prod.id, stg: stg.id}
  end

  defp member(c, role) do
    mem = Repo.insert!(%Member{email: "#{role}#{System.unique_integer([:positive])}@b.c"})
    Repo.insert!(%ProjectGrant{project_id: c.p.id, member_id: mem.id, role: role})
    %Actor{kind: :member, id: mem.id, org_id: c.org.id, request_id: "req-1"}
  end

  defp create(c, actor, params \\ %{}) do
    Ops.run(
      "flags.create",
      actor,
      Map.merge(
        %{"project_id" => c.p.id, "key" => "f", "name" => "F", "value_type" => "boolean"},
        params
      )
    )
  end

  # every flags Op with valid params for the flag "f"
  defp calls(c) do
    proj = %{"project_id" => c.p.id, "key" => "f"}
    env = %{"env_id" => c.stg, "key" => "f"}

    [
      {"flags.get", env},
      {"flags.list", %{"env_id" => c.stg}},
      {"flags.update_definition", Map.put(proj, "name", "G")},
      {"flags.update", Map.put(env, "targets", %{"on" => ["u1"]})},
      {"flags.toggle", Map.put(env, "enabled", true)},
      {"flags.archive", proj},
      {"flags.restore", proj}
    ]
  end

  test "create, update, toggle, get, list; writes are audited with diffs", c do
    admin = member(c, "project_admin")
    assert {:ok, %{id: "flg_" <> _ = id, key: "f", value_type: :boolean}} = create(c, admin)

    assert {:ok,
            %{version: 2, rules: [%{"id" => "r1", "kir" => ["==", ["v", "user.appId"], "u"]}]}} =
             Ops.run("flags.update", admin, %{
               "env_id" => c.prod,
               "key" => "f",
               "rules" => [%{"expr" => ~s(user.appId == "u"), "serve" => "on"}]
             })

    assert {:ok, %{enabled: true, version: 3}} =
             Ops.run("flags.toggle", admin, %{"env_id" => c.prod, "key" => "f", "enabled" => true})

    assert {:ok, %{enabled: false, version: 1}} =
             Ops.run("flags.get", admin, %{"env_id" => c.stg, "key" => "f"})

    assert {:ok, %{key: "g", lifecycle: :permanent}} =
             Ops.run("flags.update_definition", admin, %{
               "project_id" => c.p.id,
               "key" => "f",
               "new_key" => "g",
               "lifecycle" => "permanent"
             })

    assert {:ok, %{flags: [%{key: "g", version: 4}]}} =
             Ops.run("flags.list", admin, %{"env_id" => c.prod})

    assert {:ok, %{archived_at: %DateTime{}}} =
             Ops.run("flags.archive", admin, %{"project_id" => c.p.id, "key" => "g"})

    assert {:ok, %{flags: []}} = Ops.run("flags.list", admin, %{"env_id" => c.prod})

    assert {:ok, %{flags: [_]}} =
             Ops.run("flags.list", admin, %{"env_id" => c.prod, "archived" => true})

    audits = Repo.all(from e in Entry, order_by: e.id)

    assert Enum.map(audits, & &1.op) ==
             ~w(flags.create flags.update flags.toggle flags.update_definition flags.archive)

    assert Enum.all?(audits, &(&1.resource_id == id and &1.resource_type == "flags"))
    toggle = Enum.at(audits, 2)
    assert toggle.env_id == c.prod
    assert toggle.changes == %{"enabled" => [false, true], "version" => [2, 3]}

    assert Enum.at(audits, 3).changes == %{
             "key" => ["f", "g"],
             "lifecycle" => ["temporary", "permanent"]
           }
  end

  test "an invalid rule fails with its position; nothing is written", c do
    admin = member(c, "project_admin")
    {:ok, _} = create(c, admin)
    before = Repo.aggregate(Entry, :count)

    assert {:error,
            %Error{code: :invalid_input, details: %{errors: [%{path: "rules[0].expr", line: 1}]}}} =
             Ops.run("flags.update", admin, %{
               "env_id" => c.prod,
               "key" => "f",
               "rules" => [%{"expr" => "user.nope == 1", "serve" => "on"}]
             })

    assert Repo.aggregate(Entry, :count) == before

    assert {:error, %Error{code: :invalid_input}} =
             create(c, admin, %{"key" => "x", "value_type" => "branch"})
  end

  test "expected_version refuses a stale state write; clear unsets optional definition fields",
       c do
    admin = member(c, "project_admin")
    {:ok, _} = create(c, admin, %{"description" => "d", "expires_on" => "2030-01-01"})
    env = %{"env_id" => c.prod, "key" => "f"}

    assert {:ok, %{version: 2}} =
             Ops.run(
               "flags.update",
               admin,
               Map.merge(env, %{"expected_version" => 1, "bucket_by" => "anonymous"})
             )

    assert {:error, %Error{code: :conflict}} =
             Ops.run(
               "flags.update",
               admin,
               Map.merge(env, %{"expected_version" => 1, "bucket_by" => "user"})
             )

    assert {:ok, %{bucket_by: "anonymous", version: 2}} = Ops.run("flags.get", admin, env)

    owner = admin.id

    assert {:ok, %{owner_member_id: ^owner}} =
             Ops.run("flags.update_definition", admin, %{
               "project_id" => c.p.id,
               "key" => "f",
               "owner_member_id" => owner
             })

    assert {:ok, %{owner_member_id: nil, expires_on: nil, description: nil, name: "F"}} =
             Ops.run("flags.update_definition", admin, %{
               "project_id" => c.p.id,
               "key" => "f",
               "clear" => ["owner_member_id", "expires_on", "description"]
             })

    assert {:error, %Error{code: :invalid_input}} =
             Ops.run("flags.update_definition", admin, %{
               "project_id" => c.p.id,
               "key" => "f",
               "clear" => ["name"]
             })
  end

  test "authz matrix: everyone reads, only project_admin and developer write", c do
    {:ok, _} = create(c, member(c, "project_admin"))

    for {role, writes?} <- [
          {"project_admin", true},
          {"developer", true},
          {"analyst", false},
          {"viewer", false}
        ],
        {op, params} <- calls(c) do
      actor = member(c, role)
      read? = op in ["flags.get", "flags.list"]
      result = Ops.run(op, actor, params)

      if read? or writes? do
        assert {:ok, _} = result, "#{role} #{op}: #{inspect(result)}"
      else
        assert {:error, %Error{code: :forbidden}} = result, "#{role} #{op}"
      end
    end

    viewer = member(c, "viewer")
    assert {:error, %Error{code: :forbidden}} = create(c, viewer, %{"key" => "v"})
  end

  test "sk keys, scripts and env-restricted actors", c do
    {:ok, _} = create(c, member(c, "project_admin"))
    sk = %Actor{kind: :api_key, key_kind: :sk, id: "key_x", org_id: c.org.id, env_ids: [c.stg]}

    assert {:ok, _} =
             Ops.run("flags.toggle", sk, %{"env_id" => c.stg, "key" => "f", "enabled" => true})

    # an actor restricted to staging cannot touch production
    assert {:error, %Error{code: :forbidden}} =
             Ops.run("flags.toggle", sk, %{"env_id" => c.prod, "key" => "f", "enabled" => true})

    reader = %Actor{
      kind: :script,
      id: "scv_x",
      org_id: c.org.id,
      scopes: ["flags:read"],
      env_ids: [c.stg]
    }

    assert {:ok, %{key: "f"}} = Ops.run("flags.get", reader, %{"env_id" => c.stg, "key" => "f"})

    assert {:error, %Error{code: :forbidden}} =
             Ops.run("flags.toggle", reader, %{"env_id" => c.stg, "key" => "f", "enabled" => true})
  end

  test "agents need a human confirmation in production, not in staging", c do
    dev = member(c, "developer")
    {:ok, _} = create(c, dev)
    agent = %Actor{kind: :agent, id: "agt_x", org_id: c.org.id, on_behalf_of: dev.id}
    params = &%{"env_id" => &1, "key" => "f", "enabled" => true}

    assert {:error, %Error{code: :confirmation_required}} =
             Ops.run("flags.toggle", agent, params.(c.prod))

    assert {:ok, _} = Ops.run("flags.toggle", agent, params.(c.stg))
    assert {:ok, _} = Ops.run("flags.get", agent, %{"env_id" => c.prod, "key" => "f"})
  end

  test "flags of another project are not found", c do
    admin = member(c, "project_admin")
    {:ok, _} = create(c, admin)
    {:ok, p2} = Tenancy.create_project(%{org_id: c.org.id, slug: "two", name: "Two"})

    {:ok, env2} =
      Tenancy.create_environment(%{project_id: p2.id, slug: "prod", name: "P", kind: :production})

    Repo.insert!(%ProjectGrant{project_id: p2.id, member_id: admin.id, role: "project_admin"})

    assert {:error, %Error{code: :not_found}} =
             Ops.run("flags.get", admin, %{"env_id" => env2.id, "key" => "f"})

    assert {:ok, %{flags: []}} = Ops.run("flags.list", admin, %{"env_id" => env2.id})
  end
end
