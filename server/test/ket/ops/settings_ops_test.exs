defmodule Ket.Ops.SettingsOpsTest do
  # 08 §2.5 settings/admin rows (#104): orgs, projects, environments, members, instance admin Ops
  use Ket.RepoCase, async: false

  alias Ket.{Actor, Ops, Tenancy}
  alias Ket.Audit.Entry
  alias Ket.Ops.Admin.AnalyticsInfo
  alias Ket.Tenancy.{Member, Membership, ProjectGrant}

  setup do
    {:ok, org} = Tenancy.create_org(%{slug: "acme", name: "Acme"})
    {:ok, p} = Tenancy.create_project(%{org_id: org.id, slug: "app", name: "App"})

    {:ok, prod} =
      Tenancy.create_environment(%{
        project_id: p.id,
        slug: "production",
        name: "Production",
        kind: :production
      })

    {:ok, dev} =
      Tenancy.create_environment(%{
        project_id: p.id,
        slug: "dev",
        name: "Dev",
        kind: :development
      })

    %{org: org, p: p, prod: prod, dev: dev}
  end

  defp org_member(c, role, email \\ nil) do
    m = Repo.insert!(%Member{email: email || "#{role}#{System.unique_integer([:positive])}@b.c"})
    Repo.insert!(%Membership{org_id: c.org.id, member_id: m.id, role: role})
    %Actor{kind: :member, id: m.id, org_id: c.org.id, request_id: "req-1"}
  end

  defp project_member(c, role) do
    %{id: id} = actor = org_member(c, "member")
    Repo.insert!(%ProjectGrant{project_id: c.p.id, member_id: id, role: role})
    actor
  end

  test "orgs.get and orgs.update: admins rename, members cannot; audited with the change", c do
    admin = org_member(c, "admin")
    dev = project_member(c, "developer")

    assert {:ok, %{slug: "acme", name: "Acme"}} =
             Ops.run("orgs.get", admin, %{"org_id" => c.org.id})

    assert {:error, %{code: :forbidden}} =
             Ops.run("orgs.update", dev, %{"org_id" => c.org.id, "name" => "X"})

    assert {:ok, %{name: "Acme Corp", slug: "acme"}} =
             Ops.run("orgs.update", admin, %{"org_id" => c.org.id, "name" => "Acme Corp"})

    assert [%Entry{op: "orgs.update", changes: %{"name" => ["Acme", "Acme Corp"]}}] =
             Repo.all(Entry)

    # reserved slugs are refused like at creation
    assert {:error, _} = Ops.run("orgs.update", admin, %{"org_id" => c.org.id, "slug" => "admin"})
  end

  test "projects: list, get, update with a valid timezone only", c do
    admin = project_member(c, "project_admin")
    owner = org_member(c, "owner")

    assert {:ok, %{projects: [%{slug: "app"}], next: nil}} =
             Ops.run("projects.list", owner, %{"org_id" => c.org.id})

    assert {:ok, %{timezone: "UTC"}} = Ops.run("projects.get", admin, %{"project_id" => c.p.id})

    assert {:error, %{code: :invalid_input}} =
             Ops.run("projects.update", admin, %{
               "project_id" => c.p.id,
               "timezone" => "Mars/Base"
             })

    assert {:ok, %{timezone: "Europe/Rome", name: "App"}} =
             Ops.run("projects.update", admin, %{
               "project_id" => c.p.id,
               "timezone" => "Europe/Rome"
             })

    assert [%Entry{op: "projects.update", changes: %{"timezone" => ["UTC", "Europe/Rome"]}}] =
             Repo.all(Entry)
  end

  test "projects.create: org admins make a project with dev and prod, or the environments named",
       c do
    admin = org_member(c, "admin")
    dev = project_member(c, "developer")

    assert {:error, %{code: :forbidden}} =
             Ops.run("projects.create", dev, %{
               "org_id" => c.org.id,
               "slug" => "web",
               "name" => "Web"
             })

    assert {:ok, %{project: %{slug: "web", timezone: "UTC"} = p, environments: envs}} =
             Ops.run("projects.create", admin, %{
               "org_id" => c.org.id,
               "slug" => "web",
               "name" => "Web"
             })

    assert Enum.map(envs, &{&1.slug, &1.kind}) == [{"dev", :development}, {"prod", :production}]
    assert Enum.all?(envs, &(&1.project_id == p.id))
    assert [%Entry{op: "projects.create"}] = Repo.all(Entry)

    assert {:ok,
            %{
              project: %{timezone: "Europe/Rome"},
              environments: [%{slug: "live", kind: :production}]
            }} =
             Ops.run("projects.create", admin, %{
               "org_id" => c.org.id,
               "slug" => "api",
               "name" => "API",
               "timezone" => "Europe/Rome",
               "environments" => [%{"slug" => "live", "name" => "Live", "kind" => "production"}]
             })

    # a taken slug, a bad zone or a repeated environment slug leaves nothing behind
    for {code, bad} <- [
          conflict: %{"slug" => "app"},
          invalid_input: %{"slug" => "new", "timezone" => "Mars/Base"}
        ] do
      assert {:error, %{code: ^code}} =
               Ops.run(
                 "projects.create",
                 admin,
                 Map.merge(%{"org_id" => c.org.id, "name" => "X"}, bad)
               )
    end

    assert {:error, %{code: :conflict}} =
             Ops.run("projects.create", admin, %{
               "org_id" => c.org.id,
               "slug" => "two",
               "name" => "Two",
               "environments" => [
                 %{"slug" => "a", "name" => "A", "kind" => "staging"},
                 %{"slug" => "a", "name" => "A again", "kind" => "staging"}
               ]
             })

    assert Enum.sort(Enum.map(Tenancy.list_projects(c.org.id), & &1.slug)) == [
             "api",
             "app",
             "web"
           ]
  end

  test "environments: list pages, get shows protection, update changes kind and retention", c do
    admin = project_member(c, "project_admin")
    viewer = project_member(c, "viewer")

    assert {:ok, %{environments: [%{slug: "dev"}], next: next}} =
             Ops.run("environments.list", viewer, %{"project_id" => c.p.id, "limit" => 1})

    assert {:ok, %{environments: [%{slug: "production"}], next: nil}} =
             Ops.run("environments.list", viewer, %{"project_id" => c.p.id, "after" => next})

    {:ok, _} =
      Ops.run("environments.protection_update", admin, %{
        "env_id" => c.prod.id,
        "require_approval" => ["scripts:deploy"]
      })

    assert {:ok, %{require_approval: ["scripts:deploy"], kind: :production} = got} =
             Ops.run("environments.get", viewer, %{"env_id" => c.prod.id})

    refute Map.has_key?(got, :identity_secrets)

    assert {:error, %{code: :forbidden}} =
             Ops.run("environments.update", viewer, %{"env_id" => c.dev.id, "name" => "X"})

    assert {:ok, %{kind: :staging, retention_days: 30, name: "Dev"}} =
             Ops.run("environments.update", admin, %{
               "env_id" => c.dev.id,
               "kind" => "staging",
               "retention_days" => 30
             })

    assert {:error, %{code: :invalid_input}} =
             Ops.run("environments.update", admin, %{"env_id" => c.dev.id, "retention_days" => 0})
  end

  test "members.list: org admins only, with project grants", c do
    admin = org_member(c, "admin", "a@b.c")
    dev = project_member(c, "developer")

    assert {:error, %{code: :forbidden}} = Ops.run("members.list", dev, %{"org_id" => c.org.id})

    assert {:ok, %{members: members, next: nil}} =
             Ops.run("members.list", admin, %{"org_id" => c.org.id})

    assert [%{email: "a@b.c", role: "admin", grants: []}, %{role: "member", grants: [g]}] =
             members

    assert g == %{project_id: c.p.id, role: "developer"}
  end

  test "members.update: admins change roles and project grants; only owners touch the owner role",
       c do
    owner = org_member(c, "owner", "o@b.c")
    admin = org_member(c, "admin", "a@b.c")
    %{id: dev_id} = dev = project_member(c, "developer")

    assert {:error, %{code: :forbidden}} =
             Ops.run("members.update", dev, %{
               "org_id" => c.org.id,
               "member_id" => admin.id,
               "role" => "viewer"
             })

    assert {:ok, %{role: "viewer", grants: [%{role: "analyst"}]}} =
             Ops.run("members.update", admin, %{
               "org_id" => c.org.id,
               "member_id" => dev_id,
               "role" => "viewer",
               "grants" => [%{"project_id" => c.p.id, "role" => "analyst"}]
             })

    assert %Entry{op: "members.update", changes: %{"role" => ["member", "viewer"]}} =
             Repo.get_by(Entry, op: "members.update")

    # an admin cannot make or unmake owners; an owner can
    assert {:error, %{code: :forbidden}} =
             Ops.run("members.update", admin, %{
               "org_id" => c.org.id,
               "member_id" => dev_id,
               "role" => "owner"
             })

    assert {:error, %{code: :forbidden}} =
             Ops.run("members.update", admin, %{
               "org_id" => c.org.id,
               "member_id" => owner.id,
               "role" => "member"
             })

    # the last owner stays an owner
    assert {:error, %{code: :conflict}} =
             Ops.run("members.update", owner, %{
               "org_id" => c.org.id,
               "member_id" => owner.id,
               "role" => "admin"
             })

    # a grant on another org's project is refused
    {:ok, other} = Tenancy.create_org(%{slug: "other", name: "Other"})
    {:ok, op} = Tenancy.create_project(%{org_id: other.id, slug: "x", name: "X"})

    assert {:error, %{code: :invalid_input}} =
             Ops.run("members.update", admin, %{
               "org_id" => c.org.id,
               "member_id" => dev_id,
               "grants" => [%{"project_id" => op.id, "role" => "viewer"}]
             })

    assert {:error, %{code: :not_found}} =
             Ops.run("members.update", admin, %{
               "org_id" => c.org.id,
               "member_id" => "mem_01h455vb4pex5vsknk084sn02q"
             })
  end

  test "members.remove: drops the membership and project roles, keeps the last owner", c do
    owner = org_member(c, "owner")
    admin = org_member(c, "admin")
    %{id: dev_id} = project_member(c, "developer")

    assert {:ok, %{member_id: ^dev_id, removed: true}} =
             Ops.run("members.remove", admin, %{"org_id" => c.org.id, "member_id" => dev_id})

    refute Repo.get_by(Membership, org_id: c.org.id, member_id: dev_id)
    refute Repo.get_by(ProjectGrant, project_id: c.p.id, member_id: dev_id)
    assert Repo.get(Member, dev_id)

    assert {:error, %{code: :forbidden}} =
             Ops.run("members.remove", admin, %{"org_id" => c.org.id, "member_id" => owner.id})

    assert {:error, %{code: :conflict}} =
             Ops.run("members.remove", owner, %{"org_id" => c.org.id, "member_id" => owner.id})
  end

  test "admin.health and admin.config: instance admins only; config is redacted and audited", c do
    admin = org_member(c, "owner")
    dev = project_member(c, "project_admin")

    assert {:error, %{code: :forbidden}} =
             Ops.run("admin.health", dev, %{"org_id" => c.org.id}, checks: [])

    assert {:ok, h} =
             Ops.run("admin.health", admin, %{"org_id" => c.org.id},
               checks: [ok: fn -> :ok end, bad: fn -> {:error, :unwritable} end]
             )

    assert h.ready == false
    assert h.checks == %{"ok" => "ok", "bad" => "down"}
    assert h.details == %{bad: :unwritable}
    assert is_integer(h.node.memory_bytes) and is_list(h.queues)

    prev = Application.get_env(:ket, :boot)
    on_exit(fn -> Application.put_env(:ket, :boot, prev) end)

    Application.put_env(:ket, :boot,
      admin_port: 9091,
      app_db_url: "postgres://ket:hunter2@db/ket",
      secret_key_base: "hunter2-base",
      roles: [:api]
    )

    assert {:ok, %{config: config, env_vars: vars}} =
             Ops.run("admin.config", admin, %{"org_id" => c.org.id})

    assert config["admin_port"] == 9091
    refute inspect(config) =~ "hunter2"
    assert "KET_ADMIN_PORT" in vars
    assert Jason.encode!(config)
    assert [%Entry{op: "read:admin.config"}] = Repo.all(Entry)
  end

  test "instance.analytics_info: instance admins see the backend, its capabilities and the freeze state",
       c do
    admin = org_member(c, "owner")
    dev = project_member(c, "project_admin")

    assert {:error, %{code: :forbidden}} =
             Ops.run("instance.analytics_info", dev, %{"org_id" => c.org.id})

    assert {:ok, info} =
             Ops.run("instance.analytics_info", admin, %{"org_id" => c.org.id},
               ping: {:error, :down}
             )

    assert info.backend == to_string(Ket.Analytics.name())
    assert info.backend in info.backends
    assert info.dialects == ["ketql", info.backend]
    # an unreachable read pool: no version, still an answer
    assert info.reachable == false and info.version == nil
    assert %{rollups: _, native_ttl: _, editor_isolation: _} = info.capabilities
    refute Map.has_key?(info.capabilities, :name)
    assert info.freeze == %{available: false, frozen: false, since: nil, by: nil}
    assert Jason.encode!(info)
  end

  test "instance.analytics_info asks Doris for its own version, not the MySQL-compat one" do
    assert AnalyticsInfo.version_sql("doris") == "SELECT @@version_comment"
    assert AnalyticsInfo.version_sql("clickhouse") == "SELECT version()"
    assert AnalyticsInfo.version_sql("duckdb") == "SELECT version()"
  end
end
