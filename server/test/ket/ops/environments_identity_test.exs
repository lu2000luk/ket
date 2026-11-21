defmodule Ket.Ops.EnvironmentsIdentityTest do
  use Ket.RepoCase, async: true

  alias Ket.{Actor, Keys, Ops, Tenancy}
  alias Ket.Audit.Entry
  alias Ket.Fixtures.UserToken
  alias Ket.Tenancy.{Member, ProjectGrant}

  setup do
    {:ok, org} = Tenancy.create_org(%{slug: "acme", name: "Acme"})
    {:ok, p} = Tenancy.create_project(%{org_id: org.id, slug: "app", name: "App"})

    {:ok, env} =
      Tenancy.create_environment(%{project_id: p.id, slug: "prod", name: "P", kind: :production})

    %{org: org, p: p, env: env}
  end

  defp member(c, role) do
    mem = Repo.insert!(%Member{email: "#{role}#{System.unique_integer([:positive])}@b.c"})
    Repo.insert!(%ProjectGrant{project_id: c.p.id, member_id: mem.id, role: role})
    %Actor{kind: :member, id: mem.id, org_id: c.org.id, request_id: "req-1"}
  end

  test "rotate returns the new secret once; get and the audit row never show one", c do
    admin = member(c, "project_admin")
    [old] = c.env.identity_secrets

    assert {:ok, r} = Ops.run("environments.identity_rotate", admin, %{"env_id" => c.env.id})
    assert r.active_kids == [r.kid, old["kid"]]
    assert is_binary(r.secret) and byte_size(r.secret) >= 43

    # the new secret verifies tokens right away on this node
    env = Tenancy.get_environment(c.env.id)
    token = UserToken.mint(env, "u", secret: %{"kid" => r.kid, "secret" => r.secret})
    assert Keys.verify_user_token(env.id, token) == {:ok, "u"}

    assert {:ok, got} = Ops.run("environments.identity_get", admin, %{"env_id" => c.env.id})
    assert Enum.map(got.secrets, & &1.kid) == [r.kid, old["kid"]]
    assert got.require_verified_identity
    refute inspect(got) =~ r.secret

    assert [a] = Repo.all(Entry)
    assert a.op == "environments.identity_rotate"
    assert a.changes == %{"kids" => [[old["kid"]], [r.kid, old["kid"]]]}
    refute inspect(a) =~ r.secret
    refute inspect(a) =~ old["secret"]
  end

  test "rotate needs secrets:reveal; get needs secrets:read", c do
    dev = member(c, "developer")

    for op <- ["environments.identity_rotate", "environments.identity_get"],
        do:
          assert(
            {:error, %Ket.Error{code: :forbidden}} = Ops.run(op, dev, %{"env_id" => c.env.id})
          )

    assert {:ok, %{exposure: [:rest]}} = Ops.fetch("environments.identity_rotate")
  end

  test "identity_update relaxes and restores require_verified_identity", c do
    admin = member(c, "project_admin")
    params = %{"env_id" => c.env.id, "require_verified_identity" => false}

    assert {:ok, %{require_verified_identity: false}} =
             Ops.run("environments.identity_update", admin, params)

    refute Keys.require_verified_identity?(c.env.id)

    assert {:ok, %{require_verified_identity: true}} =
             Ops.run(
               "environments.identity_update",
               admin,
               %{params | "require_verified_identity" => true}
             )

    assert Keys.require_verified_identity?(c.env.id)

    assert [[true, false], [false, true]] ==
             from(e in Entry, order_by: e.id)
             |> Repo.all()
             |> Enum.map(& &1.changes["require_verified_identity"])
  end
end
