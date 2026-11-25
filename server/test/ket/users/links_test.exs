defmodule Ket.Users.LinksTest do
  # OD-31 linked environments: the link Op's rules, and read-only, isolated reads of the linked env's users.
  use Ket.AnalyticsCase, repo: true

  alias Ket.{Actor, Error, Ops, Tenancy, UserKV}
  alias Ket.QueryFixture, as: F
  alias Ket.Tenancy.{Member, ProjectGrant}
  alias Ket.Users.Conn
  alias Ket.Users.Links

  @system %Actor{kind: :system, id: "system"}

  setup do
    fx = F.setup_db()
    # canonical ids come from Ket.Users.Identity, which reads the configured pool's own database
    {:ok, ch} = Ch.start_link(F.conn() ++ [database: fx.db])
    Application.put_env(:ket, Ket.Users, ch: ch)

    on_exit(fn ->
      Application.delete_env(:ket, Ket.Users)
      F.drop(fx)
    end)

    on_exit(&Ket.Shard.flush/0)

    {:ok, org} = Tenancy.create_org(%{slug: "acme", name: "Acme"})
    {:ok, p} = Tenancy.create_project(%{org_id: org.id, slug: "app", name: "App"})
    {:ok, p2} = Tenancy.create_project(%{org_id: org.id, slug: "other", name: "Other"})

    env = fn project, slug, kind ->
      {:ok, e} =
        Tenancy.create_environment(%{project_id: project.id, slug: slug, name: slug, kind: kind})

      e
    end

    admin = Repo.insert!(%Member{email: "a@b.c"})
    dev = Repo.insert!(%Member{email: "d@b.c"})
    Repo.insert!(%ProjectGrant{project_id: p.id, member_id: admin.id, role: "project_admin"})
    Repo.insert!(%ProjectGrant{project_id: p.id, member_id: dev.id, role: "developer"})
    actor = &%Actor{kind: :member, id: &1.id, org_id: org.id, request_id: "r"}

    %{
      fx: fx,
      prod: env.(p, "prod", :production),
      staging: env.(p, "staging", :staging),
      dev_env: env.(p, "dev", :development),
      foreign: env.(p2, "prod", :production),
      org: org,
      admin: actor.(admin),
      dev: actor.(dev),
      ch: [conn: fx.r, database: fx.db]
    }
  end

  defp link(actor, env, link),
    do:
      Ops.run("environments.set_identity_link", actor, %{
        "env_id" => env.id,
        "link_env_id" => link && link.id
      })

  defp linked_get(c, env, kind, distinct_id),
    do:
      Ops.run(
        "users.linked_get",
        @system,
        %{"env_id" => env.id, "kind" => kind, "distinct_id" => distinct_id},
        c.ch
      )

  test "project admins link envs of one project, never in a chain, and unlink", c do
    assert {:error, %Error{code: :forbidden}} = link(c.dev, c.staging, c.prod)
    assert {:error, %Error{code: :forbidden}} = link(c.admin, c.staging, c.foreign)
    assert {:error, %Error{code: :invalid_input}} = link(@system, c.staging, c.foreign)
    assert {:error, %Error{code: :invalid_input}} = link(c.admin, c.staging, c.staging)

    assert {:ok, %{identity_link_env_id: prod_id}} = link(c.admin, c.staging, c.prod)
    assert prod_id == c.prod.id

    # staging is linked: nobody links to it; prod is a target: it links to nobody
    assert {:error, %Error{code: :invalid_input}} = link(c.admin, c.dev_env, c.staging)
    assert {:error, %Error{code: :invalid_input}} = link(c.admin, c.prod, c.dev_env)
    assert {:ok, _} = link(c.admin, c.dev_env, c.prod)

    assert [%{changes: %{"identity_link_env_id" => [nil, ^prod_id]}} | _] =
             Repo.all(
               from a in Ket.Audit.Entry,
                 where: a.op == "environments.set_identity_link",
                 order_by: a.inserted_at
             )

    assert {:ok, %{identity_link_env_id: nil}} = link(c.admin, c.staging, nil)
  end

  test "a linked env reads the same person's canonical profile from the linked env, and only that",
       c do
    {:ok, _} = link(c.admin, c.staging, c.prod)

    # in prod, anonymous "anon-7" was merged into app user "42"
    {:ok, prod} = Conn.uuid(c.prod.id, "env")
    anon = Ket.ID.derive_user(c.prod.id, :anonymous, "anon-7")
    app = Ket.ID.derive_user(c.prod.id, :app_user, "42")
    {:ok, a} = Conn.uuid(anon, "usr")
    {:ok, u} = Conn.uuid(app, "usr")

    Ch.query!(c.fx.w, """
    INSERT INTO #{c.fx.db}.user_id_overrides (env_id, from_user_id, to_user_id, from_distinct_id, reason, version, created_at)
    VALUES ('#{prod}', '#{a}', '#{u}', 'anon-7', 'identify', 1, now64(3))
    """)

    # the same distinct id in the dev env (not linked from staging) must never show up
    {:ok, dev} = Conn.uuid(c.dev_env.id, "env")
    {:ok, d} = Conn.uuid(Ket.ID.derive_user(c.dev_env.id, :app_user, "42"), "usr")

    Ch.query!(c.fx.w, """
    INSERT INTO #{c.fx.db}.user_properties (env_id, user_id, key, value, value_type, version, is_deleted, ts, source_uuid)
    VALUES ('#{prod}', '#{a}', 'utm', 'ads', 'string', 1, 0, now64(3), generateUUIDv4()),
           ('#{prod}', '#{u}', 'plan', 'pro', 'string', 2, 0, now64(3), generateUUIDv4()),
           ('#{dev}', '#{d}', 'plan', 'dev-only', 'string', 9, 0, now64(3), generateUUIDv4())
    """)

    {:ok, _} = UserKV.set(@system, c.prod.id, app, "tier", "gold")
    {:ok, _} = UserKV.put_reserved(c.prod.id, app, "$flags.x", "on")

    for {kind, id} <- [{"anonymous", "anon-7"}, {"app_user", "42"}] do
      assert {:ok, profile} = linked_get(c, c.staging, kind, id)
      assert profile.env_id == c.prod.id and profile.user_id == app

      assert profile.properties == %{
               "utm" => %{value: "ads", type: "string"},
               "plan" => %{value: "pro", type: "string"}
             }

      assert [%{key: "tier", value: "gold"}] = profile.kv
    end

    assert {:ok, %{value: "gold"}} = Links.kv_get(c.staging.id, :app_user, "42", "tier", c.ch)

    assert {:error, %Error{details: %{reason: "reserved_key"}}} =
             Links.kv_get(c.staging.id, :app_user, "42", "$flags.x", c.ch)

    # reading wrote nothing in staging or prod
    staging_user = Ket.ID.derive_user(c.staging.id, :app_user, "42")
    assert {:ok, []} = UserKV.list(c.staging.id, staging_user)
    assert {:ok, [_, _]} = UserKV.list(c.prod.id, app)
  end

  test "reading through the link needs users:read on the linked env too; linking always asks an agent",
       c do
    {:ok, _} = link(c.admin, c.staging, c.prod)
    sk = %Actor{kind: :api_key, key_kind: :sk, id: "key", org_id: c.org.id, request_id: "r"}
    params = %{"env_id" => c.staging.id, "kind" => "app_user", "distinct_id" => "42"}

    assert {:error, %Error{code: :forbidden}} =
             Ops.run("users.linked_get", %{sk | env_ids: [c.staging.id]}, params, c.ch)

    assert {:ok, %{env_id: prod}} = Ops.run("users.linked_get", sk, params, c.ch)
    assert prod == c.prod.id

    assert {:ok, %{confirm: :always}} = Ops.fetch("environments.set_identity_link")
  end

  test "PII-tagged properties are masked for readers without pii:read (OD-26)", c do
    {:ok, _} = link(c.admin, c.staging, c.prod)
    {:ok, prod} = Conn.uuid(c.prod.id, "env")
    {:ok, u} = Conn.uuid(Ket.ID.derive_user(c.prod.id, :app_user, "42"), "usr")

    Ch.query!(c.fx.w, """
    INSERT INTO #{c.fx.db}.user_properties (env_id, user_id, key, value, value_type, version, is_deleted, ts, source_uuid)
    VALUES ('#{prod}', '#{u}', 'email', 'a@x.io', 'string', 1, 0, now64(3), generateUUIDv4()),
           ('#{prod}', '#{u}', 'plan', 'pro', 'string', 1, 0, now64(3), generateUUIDv4())
    """)

    {:ok, _, _} = Ket.Events.update_property(c.prod.project_id, "email", %{pii: "hash"})
    params = %{"env_id" => c.staging.id, "kind" => "app_user", "distinct_id" => "42"}

    # developer: users:read, no pii:read
    assert {:ok, %{properties: props}} = Ops.run("users.linked_get", c.dev, params, c.ch)

    assert props == %{
             "email" => %{value: "[pii]", type: "string"},
             "plan" => %{value: "pro", type: "string"}
           }

    assert {:ok, %{properties: %{"email" => %{value: "a@x.io"}}}} =
             Ops.run("users.linked_get", c.admin, params, c.ch)
  end

  test "an env without a link reads nothing", c do
    assert {:error, %Error{code: :not_found}} = linked_get(c, c.prod, "app_user", "42")
    assert {:error, %Error{code: :invalid_input}} = linked_get(c, c.staging, "robot", "42")
  end
end
