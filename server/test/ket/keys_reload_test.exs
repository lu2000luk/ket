defmodule Ket.KeysReloadTest do
  # sync: a reload replaces the whole per-node table, which async Postgres tests share
  use Ket.RepoCase, async: false

  alias Ecto.Adapters.SQL.Sandbox
  alias Ket.{Keys, Tenancy}

  setup do
    if Repo.dialect() == :postgres, do: Sandbox.allow(Repo.impl(), self(), Keys.Cache)
    {:ok, org} = Tenancy.create_org(%{slug: "acme", name: "Acme"})
    %{org: org}
  end

  defp pat(org) do
    mem = Repo.insert!(%Ket.Tenancy.Member{email: "a#{System.unique_integer([:positive])}@b.c"})
    Repo.insert!(%Ket.Tenancy.Membership{org_id: org.id, member_id: mem.id, role: "owner"})

    Keys.issue(%{
      kind: :pat,
      org_id: org.id,
      member_id: mem.id,
      name: "p",
      expires_at: DateTime.add(DateTime.utc_now(), 3600)
    })
  end

  test "a revocation that missed its broadcast is applied by a reload", %{org: org} do
    {:ok, token, key} = pat(org)
    assert {:ok, _} = Keys.authenticate(token)

    Repo.update_all(from(k in Keys.Key, where: k.id == ^key.id),
      set: [revoked_at: DateTime.utc_now()]
    )

    assert {:ok, _} = Keys.authenticate(token)

    assert :ok = Keys.Cache.reload_now()
    assert Keys.authenticate(token) == :error
  end

  test "a key that missed its broadcast is accepted after a reload", %{org: org} do
    {:ok, token, key} = pat(org)

    # let the cache apply issue/1's own {:put} broadcast first, or it re-adds the row after the delete
    _ = :sys.get_state(Keys.Cache)
    Keys.Cache.delete(key.token_hash)
    assert Keys.authenticate(token) == :error

    assert :ok = Keys.Cache.reload_now()
    assert {:ok, _} = Keys.authenticate(token)
  end

  test "keys of a deleted org are not restored by a reload", %{org: org} do
    {:ok, token, _} = pat(org)

    Repo.update_all(from(o in Tenancy.Org, where: o.id == ^org.id),
      set: [deleted_at: DateTime.utc_now()]
    )

    assert :ok = Keys.Cache.reload_now()
    assert Keys.authenticate(token) == :error
  end

  test "lookups during reloads never miss a valid key", %{org: org} do
    {:ok, token, _} = pat(org)
    me = self()

    reader =
      spawn_link(fn ->
        loop = fn loop, misses ->
          receive do
            :stop -> send(me, {:misses, misses})
          after
            0 ->
              loop.(
                loop,
                if(match?({:ok, _}, Keys.authenticate(token)), do: misses, else: misses + 1)
              )
          end
        end

        loop.(loop, 0)
      end)

    for _ <- 1..30, do: :ok = Keys.Cache.reload_now()
    send(reader, :stop)
    assert_receive {:misses, 0}
  end
end
