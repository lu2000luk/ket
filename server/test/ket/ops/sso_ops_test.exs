defmodule Ket.Ops.SSOOpsTest do
  # 08 §9.3/§2.8 (#126): the SSO connection, verified domain and org security Ops: admins only, the client secret
  # never answered, audited.
  use Ket.RepoCase, async: false

  alias Ket.{Actor, FakeIdP, Ops, Tenancy}
  alias Ket.Audit.Entry
  alias Ket.Tenancy.{Member, Membership}

  setup do
    start_supervised!(FakeIdP)
    Application.put_env(:ket, Ket.Accounts.SSO, http: FakeIdP)
    on_exit(fn -> Application.delete_env(:ket, Ket.Accounts.SSO) end)
    {:ok, org} = Tenancy.create_org(%{slug: "acme", name: "Acme"})
    %{org: org}
  end

  defp actor(c, role) do
    m = Repo.insert!(%Member{email: "#{role}#{System.unique_integer([:positive])}@b.c"})
    Repo.insert!(%Membership{org_id: c.org.id, member_id: m.id, role: role})
    %Actor{kind: :member, id: m.id, org_id: c.org.id, request_id: "req-1"}
  end

  test "connections: create, read without the secret, update, test, delete; members cannot write",
       c do
    admin = actor(c, "admin")
    member = actor(c, "member")

    input = %{
      "org_id" => c.org.id,
      "name" => "Fake",
      "issuer" => FakeIdP.issuer(),
      "client_id" => "ket-client",
      "client_secret" => "s3cret",
      "role_map" => %{"admins" => "admin"}
    }

    assert {:error, %{code: :forbidden}} = Ops.run("sso_connections.create", member, input)
    assert {:ok, %{id: "sso_" <> _ = id} = conn} = Ops.run("sso_connections.create", admin, input)
    assert conn.has_client_secret and conn.redirect_uri =~ "/oauth/oidc/callback"
    refute inspect(conn) =~ "s3cret"

    assert {:error, %{code: :invalid_input}} =
             Ops.run("sso_connections.create", admin, %{input | "issuer" => "not a url"})

    assert {:ok, %{connections: [%{id: ^id}]}} =
             Ops.run("sso_connections.list", admin, %{"org_id" => c.org.id})

    assert {:ok, %{enforced: true}} =
             Ops.run("sso_connections.update", admin, %{
               "org_id" => c.org.id,
               "id" => id,
               "enforced" => true
             })

    assert {:ok, %{ok: true}} =
             Ops.run("sso_connections.test", admin, %{"org_id" => c.org.id, "id" => id})

    assert {:ok, _} =
             Ops.run("sso_connections.delete", admin, %{"org_id" => c.org.id, "id" => id})

    ops = Repo.all(from(e in Entry, select: e.op, order_by: e.inserted_at))

    assert "sso_connections.create" in ops and "sso_connections.update" in ops and
             "sso_connections.delete" in ops

    refute Repo.all(Entry) |> inspect() =~ "s3cret"
  end

  test "domains and org security", c do
    admin = actor(c, "admin")
    member = actor(c, "viewer")

    assert {:ok, %{id: "dom_" <> _ = id, txt_record: "ket-verification=" <> _, verified: false}} =
             Ops.run("verified_domains.create", admin, %{
               "org_id" => c.org.id,
               "domain" => "acme.com"
             })

    assert {:ok, %{domains: [%{domain: "acme.com"}]}} =
             Ops.run("verified_domains.list", admin, %{"org_id" => c.org.id})

    Application.put_env(:ket, Ket.Accounts.SSO, http: FakeIdP, dns: fn _ -> [] end)

    assert {:ok, %{verified: false}} =
             Ops.run("verified_domains.verify", admin, %{"org_id" => c.org.id, "id" => id})

    assert {:ok, _} =
             Ops.run("verified_domains.delete", admin, %{"org_id" => c.org.id, "id" => id})

    assert {:ok, %{require_2fa: false, members: 2, members_without_2fa: 2}} =
             Ops.run("org_security.get", admin, %{"org_id" => c.org.id})

    assert {:error, %{code: :forbidden}} =
             Ops.run("org_security.update", member, %{"org_id" => c.org.id, "require_2fa" => true})

    assert {:ok, %{require_2fa: true}} =
             Ops.run("org_security.update", admin, %{"org_id" => c.org.id, "require_2fa" => true})

    assert Tenancy.get_org(c.org.id).settings["security"]["require_2fa"] == true
  end
end
