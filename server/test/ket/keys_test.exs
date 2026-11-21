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
    {:ok, token, _} = Keys.issue(%{kind: :pat, org_id: ctx.org.id, name: "cli"})
    assert {:ok, %{kind: :member, env_ids: :all}} = Keys.authenticate(token)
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
    {:ok, t3, _} = Keys.issue(%{kind: :pat, org_id: org2.id, name: "p"})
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

    ids = for {_, %{id: id}, _, _, _, _, _} <- Keys.load(), do: id
    assert live.id in ids
    refute revoked.id in ids
    refute gone.id in ids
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
