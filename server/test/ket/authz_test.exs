defmodule Ket.AuthzTest do
  use Ket.RepoCase, async: true

  alias Ket.{Actor, Authz, Tenancy}
  alias Ket.Tenancy.{Member, Membership, ProjectGrant}

  @matrix [
    # role, permission, granted?
    {"owner", "members:manage", true},
    {"owner", "audit:read", true},
    {"admin", "compliance:admin", true},
    {"admin", "secrets:reveal", true},
    {"member", "flags:read", false},
    {"viewer", "flags:read", true},
    {"viewer", "flags:write", false},
    {"viewer", "pii:read", false},
    {"viewer", "audit:read", false},
    {"project_admin", "projects:admin", true},
    {"project_admin", "pii:read", true},
    {"project_admin", "messaging:send", true},
    {"project_admin", "members:manage", false},
    {"project_admin", "audit:read", false},
    {"project_admin", "compliance:admin", false},
    {"project_admin", "compliance:read", true},
    {"developer", "flags:write", true},
    {"developer", "scripts:deploy", true},
    {"developer", "flags:delete", false},
    {"developer", "flags:read", true},
    {"developer", "projects:admin", false},
    # 01 §4.5 read access; R-11 registries are read by every member
    {"developer", "projects:read", true},
    {"analyst", "projects:read", true},
    {"viewer", "projects:read", true},
    {"project_admin", "projects:read", true},
    {"viewer", "projects:write", false},
    {"developer", "projects:write", false},
    {"developer", "keys:write", false},
    {"developer", "secrets:read", false},
    {"developer", "secrets:write", false},
    {"developer", "compliance:read", false},
    {"project_admin", "secrets:read", true},
    {"project_admin", "keys:write", true},
    {"viewer", "secrets:read", false},
    {"viewer", "keys:read", false},
    {"analyst", "secrets:read", false},
    {"analyst", "keys:read", false},
    {"developer", "messaging:write", true},
    {"developer", "messaging:send", false},
    {"developer", "pii:read", false},
    {"developer", "members:read", false},
    {"analyst", "experiments:write", true},
    {"analyst", "insights:read", true},
    {"analyst", "flags:write", false},
    {"analyst", "pii:read", false},
    {"nobody", "flags:read", false},
    # 07 §4.11: any member may connect MCP (docs/meta tools); "member" alone still reads nothing
    {"member", "mcp:connect", true},
    {"viewer", "mcp:connect", true},
    {"nobody", "mcp:connect", false}
  ]

  test "role matrix" do
    for {role, perm, expected} <- @matrix do
      assert Authz.role_grants?(role, perm) == expected, "#{role} #{perm} should be #{expected}"
    end
  end

  test "scope hierarchy" do
    for {granted, needed, expected} <- [
          {"flags:write", "flags:write", true},
          {"flags:write", "flags:read", true},
          {"flags:read", "flags:write", false},
          {"flags:admin", "flags:delete", true},
          {"flags:*", "flags:write", true},
          {"flags:deploy", "flags:write", true},
          {"scripts:deploy", "scripts:read", true},
          {"users:deploy", "users:write", false},
          {"flags:write", "scripts:read", false},
          {"messaging:admin", "messaging:send", true},
          {"messaging:admin", "scripts:grant", false},
          {"scripts:admin", "scripts:deploy", true},
          {"flags:*", "flags:deploy", true},
          {"members:*", "members:manage", true},
          {"members:write", "members:manage", false},
          {"*", "flags:read", false},
          {"*", "flags:admin", false},
          {"pii:read", "pii:read", true}
        ] do
      assert Authz.covers?(granted, needed) == expected, "#{granted} ⊇ #{needed}"
    end
  end

  test "valid? knows registered permissions only" do
    assert Authz.valid?("projects:admin")
    assert Authz.valid?("pii:read")
    refute Authz.valid?("projects:fly")
    refute Authz.valid?("nope:read")
    refute Authz.valid?("projects")
  end

  describe "can?/3" do
    setup do
      {:ok, org} = Tenancy.create_org(%{slug: "acme", name: "Acme"})
      {:ok, other} = Tenancy.create_org(%{slug: "other", name: "Other"})
      {:ok, p} = Tenancy.create_project(%{org_id: org.id, slug: "app", name: "App"})
      {:ok, p2} = Tenancy.create_project(%{org_id: org.id, slug: "app2", name: "App2"})

      {:ok, env} =
        Tenancy.create_environment(%{
          project_id: p.id,
          slug: "prod",
          name: "P",
          kind: :production
        })

      {:ok, env2} =
        Tenancy.create_environment(%{
          project_id: p.id,
          slug: "dev",
          name: "D",
          kind: :development
        })

      mem = Repo.insert!(%Member{email: "a@b.c"})
      %{org: org, other: other, p: p, p2: p2, env: env, env2: env2, mem: mem}
    end

    defp member(c, extra \\ []),
      do: struct!(%Actor{kind: :member, id: c.mem.id, org_id: c.org.id}, extra)

    defp project(c, p \\ nil), do: %{org_id: c.org.id, project_id: (p || c.p).id, env_id: nil}
    defp env(c, e \\ nil), do: %{org_id: c.org.id, project_id: c.p.id, env_id: (e || c.env).id}

    defp org_role!(c, role),
      do: Repo.insert!(%Membership{org_id: c.org.id, member_id: c.mem.id, role: role})

    defp grant!(c, role, p \\ nil),
      do: Repo.insert!(%ProjectGrant{project_id: (p || c.p).id, member_id: c.mem.id, role: role})

    test "member: org role ∪ project grant, per project", c do
      refute Authz.can?(member(c), "projects:admin", project(c))

      org_role!(c, "member")
      grant!(c, "project_admin")
      assert Authz.can?(member(c), "projects:admin", project(c))
      assert Authz.can?(member(c), "flags:write", env(c))
      refute Authz.can?(member(c), "projects:admin", project(c, c.p2))
      refute Authz.can?(member(c), "members:manage", %{org_id: c.org.id})
    end

    test "org viewer reads every project, writes none", c do
      org_role!(c, "viewer")
      assert Authz.can?(member(c), "flags:read", project(c, c.p2))
      refute Authz.can?(member(c), "flags:write", env(c))
    end

    test "other org, unknown permission and scopes", c do
      org_role!(c, "owner")
      assert Authz.can?(member(c), "flags:write", env(c))

      refute Authz.can?(member(c), "flags:write", %{
               org_id: c.other.id,
               project_id: nil,
               env_id: nil
             })

      refute Authz.can?(member(c), "flags:fly", env(c))
      assert Authz.can?(member(c, scopes: ["flags:admin"]), "flags:write", env(c))
      refute Authz.can?(member(c, scopes: ["flags:read"]), "flags:write", env(c))
    end

    test "env restriction", c do
      org_role!(c, "owner")
      restricted = member(c, env_ids: [c.env.id])
      assert Authz.can?(restricted, "flags:write", env(c))
      refute Authz.can?(restricted, "flags:write", env(c, c.env2))
      # project of one of its envs: yes; another project or org level: no
      assert Authz.can?(restricted, "projects:admin", project(c))
      refute Authz.can?(restricted, "projects:admin", project(c, c.p2))
      refute Authz.can?(restricted, "members:manage", %{org_id: c.org.id})
    end

    test "mcp and agent act as their member, within scopes", c do
      grant!(c, "developer")
      mcp = %Actor{kind: :mcp, id: "key_x", org_id: c.org.id, on_behalf_of: c.mem.id}
      assert Authz.can?(mcp, "flags:write", env(c))
      refute Authz.can?(mcp, "projects:admin", project(c))
      refute Authz.can?(%{mcp | scopes: ["flags:read"]}, "flags:write", env(c))
      refute Authz.can?(%{mcp | on_behalf_of: nil}, "flags:read", env(c))
      assert Authz.can?(%{mcp | kind: :agent}, "flags:write", env(c))
    end

    test "secret key: everything of its env and project, nothing org level; pk nothing", c do
      sk = %Actor{
        kind: :api_key,
        key_kind: :sk,
        id: "key_x",
        org_id: c.org.id,
        env_ids: [c.env.id]
      }

      assert Authz.can?(sk, "projects:admin", project(c))
      assert Authz.can?(sk, "flags:write", env(c))
      refute Authz.can?(sk, "flags:write", env(c, c.env2))
      refute Authz.can?(sk, "projects:admin", project(c, c.p2))
      refute Authz.can?(sk, "audit:read", project(c))
      refute Authz.can?(%{sk | scopes: ["flags:read"]}, "flags:write", env(c))
      refute Authz.can?(%{sk | key_kind: :pk}, "flags:read", env(c))
    end

    test "roles only count at their own level", c do
      refute Membership.changeset(%Membership{}, %{role: "developer"}).valid?
      refute ProjectGrant.changeset(%ProjectGrant{}, %{role: "admin"}).valid?
      assert ProjectGrant.changeset(%ProjectGrant{}, %{role: "developer"}).valid?

      # and the migration's CHECK rejects a foreign-level role (last statement: Postgres aborts the sandbox txn)
      assert :rejected ==
               try(
                 do:
                   (
                     org_role!(c, "project_admin")
                     :stored
                   ),
                 rescue: (_ -> :rejected)
               )
    end

    test "disabled member and deleted org/project/env authorize nothing", c do
      org_role!(c, "owner")
      assert Authz.can?(member(c), "flags:write", env(c))

      Repo.update_all(Member, set: [disabled_at: DateTime.utc_now()])
      refute Authz.can?(member(c), "flags:write", env(c))
      Repo.update_all(Member, set: [disabled_at: nil])

      {:ok, _} = Tenancy.delete_environment(c.env)
      refute Authz.can?(member(c), "flags:write", env(c))
      assert Authz.can?(member(c), "flags:write", env(c, c.env2))
      refute Authz.can?(member(c, env_ids: [c.env.id]), "flags:write", project(c))

      {:ok, _} = Tenancy.delete_project(c.p)
      refute Authz.can?(member(c), "flags:write", project(c))

      {:ok, _} = Tenancy.delete_org(c.org)
      refute Authz.can?(member(c), "flags:read", %{org_id: c.org.id})
    end

    test "inconsistent resources fail closed", c do
      org_role!(c, "owner")
      {:ok, p3} = Tenancy.create_project(%{org_id: c.other.id, slug: "p3", name: "P3"})
      refute Authz.can?(member(c), "flags:read", %{org_id: c.org.id, project_id: p3.id})

      refute Authz.can?(member(c), "flags:read", %{
               org_id: c.org.id,
               project_id: c.p2.id,
               env_id: c.env.id
             })

      refute Authz.can?(member(c), "flags:read", %{org_id: c.org.id, env_id: "env_nope"})
      assert Authz.can?(member(c), "flags:read", %{org_id: c.org.id, env_id: c.env.id})

      sk = %Actor{
        kind: :api_key,
        key_kind: :sk,
        id: "key_x",
        org_id: c.org.id,
        env_ids: [c.env.id]
      }

      refute Authz.can?(sk, "flags:write", %{
               org_id: c.org.id,
               project_id: c.p2.id,
               env_id: c.env.id
             })
    end

    test "nil org ids never match", c do
      refute Authz.can?(%Actor{kind: :member, id: c.mem.id, org_id: nil}, "flags:read", %{
               org_id: nil
             })
    end

    test "bare * scope grants nothing; admin scope covers deploy, never beyond the role", c do
      grant!(c, "developer")
      refute Authz.can?(member(c, scopes: ["*"]), "flags:read", env(c))
      assert Authz.can?(member(c, scopes: ["scripts:admin"]), "scripts:deploy", env(c))
      refute Authz.can?(member(c, scopes: ["projects:*"]), "projects:admin", project(c))
      refute Authz.can?(member(c, scopes: ["flags:*"]), "flags:delete", env(c))
    end

    test "system can do anything registered; unsupported kinds nothing", c do
      assert Authz.can?(%Actor{kind: :system, id: "system"}, "members:manage", %{org_id: c.org.id})

      refute Authz.can?(%Actor{kind: :system, id: "system"}, "x:y", %{org_id: c.org.id})

      refute Authz.can?(
               %Actor{kind: :service_account, id: "key_x", org_id: c.org.id},
               "flags:read",
               env(c)
             )
    end
  end
end
