defmodule Ket.KeysTest do
  use Ket.RepoCase, async: true

  alias Ecto.Adapters.SQL.Sandbox
  alias Ket.{Keys, Tenancy}

  setup do
    {:ok, org} = Tenancy.create_org(%{slug: "acme", name: "Acme"})
    {:ok, prj} = Tenancy.create_project(%{org_id: org.id, slug: "app", name: "App"})

    {:ok, env} =
      Tenancy.create_environment(%{
        project_id: prj.id,
        slug: "prod",
        name: "P",
        kind: :production
      })

    %{org: org, prj: prj, env: env}
  end

  defp sk(ctx, extra \\ %{}) do
    {:ok, token, key} =
      Keys.issue(
        Map.merge(%{kind: :sk, org_id: ctx.org.id, env_id: ctx.env.id, name: "k"}, extra)
      )

    {token, key}
  end

  defp member(org) do
    mem = Repo.insert!(%Tenancy.Member{email: "m#{System.unique_integer([:positive])}@b.c"})
    Repo.insert!(%Tenancy.Membership{org_id: org.id, member_id: mem.id, role: "owner"})
    mem
  end

  defp pat_attrs(org, extra \\ %{}) do
    Map.merge(
      %{
        kind: :pat,
        org_id: org.id,
        member_id: member(org).id,
        name: "p",
        expires_at: DateTime.add(DateTime.utc_now(), 3600)
      },
      extra
    )
  end

  defp query_events, do: [[:ket, :repo, :pg, :query], [:ket, :repo, :lite, :query]]

  test "token format, stored hash and the actor", ctx do
    {token, key} = sk(ctx)
    assert token =~ ~r/\Aket_sk_[0-9A-Za-z]{36}\z/
    assert key.display_prefix == binary_part(token, 0, 12)
    assert key.token_hash == :crypto.hash(:sha256, token)

    assert {:ok, actor} = Keys.authenticate(token)
    assert actor.kind == :api_key and actor.key_kind == :sk and actor.id == key.id
    assert actor.org_id == ctx.org.id and actor.env_ids == [ctx.env.id]
    # ["all"] in the DB is :all on the actor
    assert actor.scopes == :all
  end

  test "explicit scopes stay a list", ctx do
    {token, _} = sk(ctx, %{scopes: ["flags:read"]})
    assert {:ok, %{scopes: ["flags:read"]}} = Keys.authenticate(token)
  end

  test "typos, unknown and non-binary tokens are rejected", ctx do
    {token, _} = sk(ctx)
    last = if String.ends_with?(token, "a"), do: "b", else: "a"
    typo = binary_part(token, 0, byte_size(token) - 1) <> last
    assert Keys.authenticate(typo) == :error
    assert Keys.authenticate("ket_sk_" <> String.duplicate("0", 36)) == :error
    assert Keys.authenticate(nil) == :error
  end

  test "pat acts as its member, org-wide", ctx do
    {:ok, token, key} = Keys.issue(pat_attrs(ctx.org))
    assert {:ok, %{kind: :member, env_ids: :all} = actor} = Keys.authenticate(token)
    assert actor.id == key.member_id and actor.key_id == key.id
    {sk_token, sk} = sk(ctx)
    assert {:ok, %{key_id: key_id}} = Keys.authenticate(sk_token)
    assert key_id == sk.id
  end

  test "env, member and client must belong to the org", ctx do
    {:ok, org2} = Tenancy.create_org(%{slug: "other", name: "O"})
    {:ok, prj2} = Tenancy.create_project(%{org_id: org2.id, slug: "p2", name: "P2"})
    {:ok, cli} = Tenancy.create_client(%{project_id: prj2.id, slug: "web", platform: "web"})

    assert {:error, %{errors: [env_id: _]}} =
             Keys.issue(%{kind: :sk, org_id: org2.id, env_id: ctx.env.id, name: "x"})

    assert {:error, %{errors: [member_id: _]}} =
             Keys.issue(pat_attrs(org2, %{member_id: member(ctx.org).id}))

    assert {:error, %{errors: [client_id: _]}} =
             Keys.issue(%{
               kind: :sk,
               org_id: ctx.org.id,
               env_id: ctx.env.id,
               client_id: cli.id,
               name: "x"
             })

    assert Repo.aggregate(Keys.Key, :count) == 0
  end

  test "expiry rules per kind", ctx do
    at = fn secs -> DateTime.add(DateTime.utc_now(), secs) end
    day = 86_400

    assert {:error, %{errors: [expires_at: _]}} =
             Keys.issue(pat_attrs(ctx.org, %{expires_at: nil}))

    assert {:error, %{errors: [expires_at: _]}} =
             Keys.issue(pat_attrs(ctx.org, %{expires_at: at.(-5)}))

    assert {:error, %{errors: [expires_at: _]}} =
             Keys.issue(pat_attrs(ctx.org, %{expires_at: at.(366 * day)}))

    assert {:ok, _, _} = Keys.issue(pat_attrs(ctx.org, %{expires_at: at.(364 * day)}))

    assert {:error, %{errors: [member_id: _]}} = Keys.issue(pat_attrs(ctx.org, %{member_id: nil}))

    for {kind, ok, bad} <- [
          {:mcp, 3_000, 3_700},
          {:agt, 7_000, 7_300},
          {:mcr, 29 * day, 31 * day}
        ] do
      assert {:ok, _, _} = Keys.issue(pat_attrs(ctx.org, %{kind: kind, expires_at: at.(ok)}))

      assert {:error, %{errors: [expires_at: _]}} =
               Keys.issue(pat_attrs(ctx.org, %{kind: kind, expires_at: at.(bad)}))

      assert {:error, %{errors: [member_id: _]}} =
               Keys.issue(pat_attrs(ctx.org, %{kind: kind, member_id: nil}))
    end
  end

  test "a refresh token (mcr) is stored but never authenticates", ctx do
    {:ok, token, key} =
      Keys.issue(
        pat_attrs(ctx.org, %{kind: :mcr, expires_at: DateTime.add(DateTime.utc_now(), 86_400)})
      )

    assert token =~ ~r/\Aket_mcr_/
    assert Keys.authenticate(token) == :error
    assert Keys.load() |> Enum.all?(fn {_, %{id: id}, _, _, _, _, _, _} -> id != key.id end)
  end

  test "a deleted environment leaves no row behind", ctx do
    {:ok, _} = Tenancy.delete_environment(ctx.env)

    assert {:error, :not_live} =
             Keys.issue(%{kind: :sk, org_id: ctx.org.id, env_id: ctx.env.id, name: "x"})

    assert Repo.aggregate(Keys.Key, :count) == 0
  end

  test "secrets stay out of inspect, also on a failed changeset", ctx do
    {token, key} = sk(ctx)
    refute inspect(key) =~ key.display_prefix
    refute inspect(key) =~ "token_hash"

    assert {:error, cs} = Keys.issue(%{kind: :sk, org_id: ctx.org.id, name: "x"})
    refute Map.has_key?(cs.changes, :token_hash) or Map.has_key?(cs.changes, :display_prefix)
    refute inspect(cs) =~ binary_part(token, 0, 8)
  end

  test "revoked and expired keys do not authenticate", ctx do
    {token, key} = sk(ctx)
    assert :ok = Keys.revoke(key.id)
    assert Keys.authenticate(token) == :error
    assert {:error, :not_found} = Keys.revoke(key.id)

    {token, _} = sk(ctx, %{expires_at: DateTime.add(DateTime.utc_now(), -1)})
    assert Keys.authenticate(token) == :error
  end

  test "deleting the environment, project or org evicts its keys", ctx do
    {t1, _} = sk(ctx)
    {:ok, _} = Tenancy.delete_environment(ctx.env)
    assert Keys.authenticate(t1) == :error

    assert {:error, :not_live} =
             Keys.issue(%{kind: :sk, org_id: ctx.org.id, env_id: ctx.env.id, name: "x"})

    {:ok, env2} =
      Tenancy.create_environment(%{project_id: ctx.prj.id, slug: "e2", name: "E", kind: :custom})

    {t2, _} = sk(%{ctx | env: env2})
    {:ok, _} = Tenancy.delete_project(ctx.prj)
    assert Keys.authenticate(t2) == :error

    {:ok, org2} = Tenancy.create_org(%{slug: "other", name: "O"})
    {:ok, t3, _} = Keys.issue(pat_attrs(org2))
    assert {:ok, _} = Keys.authenticate(t3)
    {:ok, _} = Tenancy.delete_org(org2)
    assert Keys.authenticate(t3) == :error
  end

  test "the boot snapshot excludes revoked keys and keys of deleted environments", ctx do
    {_, live} = sk(ctx)
    {_, revoked} = sk(ctx)
    :ok = Keys.revoke(revoked.id)

    {:ok, env2} =
      Tenancy.create_environment(%{project_id: ctx.prj.id, slug: "e2", name: "E", kind: :custom})

    {_, gone} = sk(%{ctx | env: env2})
    # deleted behind the cache's back, as if before a restart
    Repo.update_all(from(e in Tenancy.Environment, where: e.id == ^env2.id),
      set: [deleted_at: DateTime.utc_now()]
    )

    ids = for {_, %{id: id}, _, _, _, _, _, _} <- Keys.load(), do: id
    assert live.id in ids
    refute revoked.id in ids
    refute gone.id in ids
  end

  test "surfaces (R-19): a key authenticates on a surface only when it lists it", ctx do
    {all, _} = sk(ctx)
    {rest_only, key} = sk(ctx, %{surfaces: ["rest"]})
    assert key.surfaces == ["rest"]
    assert {:ok, _} = Keys.authenticate(all, "git")
    assert {:ok, _} = Keys.authenticate(rest_only, "rest")
    assert {:ok, _} = Keys.authenticate(rest_only)
    assert Keys.authenticate(rest_only, "git") == :error

    for bad <- [[], ["ssh"], "git"] do
      assert {:error, %Ecto.Changeset{errors: [surfaces: _]}} =
               Keys.issue(%{
                 kind: :sk,
                 org_id: ctx.org.id,
                 env_id: ctx.env.id,
                 name: "k",
                 surfaces: bad
               })
    end
  end

  test "authenticate makes no DB call", ctx do
    {token, _} = sk(ctx)
    me = self()
    handler = fn _, _, _, _ -> send(me, :queried) end
    :telemetry.attach_many("keys-no-db-#{inspect(me)}", query_events(), handler, nil)

    assert {:ok, _} = Keys.authenticate(token)
    assert Keys.authenticate("ket_sk_" <> String.duplicate("0", 36)) == :error
    refute_received :queried

    # control: the handler does see a query
    Repo.all(from k in Keys.Key, limit: 1)
    assert_received :queried
    :telemetry.detach("keys-no-db-#{inspect(me)}")
  end

  test "last_used_at is flushed in batches", ctx do
    {token, key} = sk(ctx)
    {:ok, _} = Keys.authenticate(token)
    # the cache process writes, so it borrows this test's sandbox connection
    if Repo.dialect() == :postgres,
      do: Sandbox.allow(Repo.impl(), self(), Keys.Cache)

    assert Keys.Cache.flush() >= 1
    assert %{last_used_at: %DateTime{}} = Repo.get!(Keys.Key, key.id)
  end
end
