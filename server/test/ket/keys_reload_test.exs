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

  defp eventually(fun, deadline_ms),
    do: poll(fun, System.monotonic_time(:millisecond) + deadline_ms)

  defp poll(fun, stop) do
    cond do
      fun.() -> true
      System.monotonic_time(:millisecond) > stop -> false
      true -> Process.sleep(1) && poll(fun, stop)
    end
  end

  defp set_key(key, set),
    do: Repo.update_all(from(k in Keys.Key, where: k.id == ^key.id), set: set)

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
    :ets.delete(:ket_keys_by_hash, key.token_hash)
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

  test "a revocation inside a transaction applies at commit, and a reload before the commit cannot undo it",
       %{org: org} do
    {:ok, token, key} = pat(org)

    {:ok, _} =
      Repo.transact(fn ->
        :ok = Keys.revoke(key.id)
        assert {:ok, _} = Keys.authenticate(token)

        # a reload from another connection sees the committed state, the key still live (on Postgres the sandbox
        # shares this transaction's connection, so there is no other one)
        if Repo.dialect() == :sqlite,
          do: assert(:ok = Task.async(&Keys.Cache.reload_now/0) |> Task.await())

        {:ok, nil}
      end)

    assert Keys.authenticate(token) == :error
    _ = :sys.get_state(Keys.Cache)
    assert Keys.authenticate(token) == :error
    assert :ok = Keys.Cache.reload_now()
    assert Keys.authenticate(token) == :error
  end

  test "a key issued in a rolled-back transaction is never accepted", %{org: org} do
    assert {:error, :nope} =
             Repo.transact(fn ->
               {:ok, token, _} = pat(org)
               send(self(), {:token, token})
               {:error, :nope}
             end)

    assert_received {:token, token}
    _ = :sys.get_state(Keys.Cache)
    assert Keys.authenticate(token) == :error
  end

  test "a late {:put} or a stale reload does not bring back a revoked key", %{org: org} do
    {:ok, token, key} = pat(org)
    [row] = Keys.load(key.id)
    :ok = Keys.revoke(key.id)
    Keys.Cache.put(row)
    assert Keys.authenticate(token) == :error
  end

  test "revocations apply at once while the DB is locked by another writer", %{org: org} do
    {:ok, token, key} = pat(org)
    # a last_used value for the flush to write
    {:ok, _} = Keys.authenticate(token)
    me = self()

    locker =
      spawn(fn ->
        Repo.transact_write(fn ->
          set_key(key, name: "locked")
          send(me, :locked)
          receive do: (:release -> {:ok, nil})
        end)

        send(me, :released)
      end)

    assert_receive :locked

    # the flush now waits for the lock; it used to block the cache process, and the revoke behind it
    send(Keys.Cache, :flush)
    t0 = System.monotonic_time(:millisecond)
    Phoenix.PubSub.broadcast(Ket.PubSub, Keys.Cache.topic(), {:revoke, key.token_hash})
    assert eventually(fn -> Keys.authenticate(token) == :error end, 100)
    IO.puts("revoke applied in #{System.monotonic_time(:millisecond) - t0} ms with the DB locked")
    send(locker, :release)
    assert_receive :released, 5_000
  end

  test "the last_used flush never moves last_used_at backwards", %{org: org} do
    {:ok, token, key} = pat(org)
    {:ok, other_token, other} = pat(org)
    later = DateTime.add(DateTime.utc_now(), 3600)
    set_key(key, last_used_at: later)
    # values left by earlier tests
    _ = Keys.Cache.flush()
    {:ok, _} = Keys.authenticate(token)
    {:ok, _} = Keys.authenticate(other_token)

    assert Keys.Cache.flush() == 2
    assert DateTime.compare(Repo.get!(Keys.Key, key.id).last_used_at, later) == :eq
    assert %DateTime{} = Repo.get!(Keys.Key, other.id).last_used_at
    assert Keys.Cache.flush() == 0
  end

  test "the tables outlive the cache server, and a missing table fails closed", %{org: org} do
    {:ok, token, _} = pat(org)
    pid = Process.whereis(Keys.Cache)
    ref = Process.monitor(pid)
    Process.exit(pid, :kill)
    assert_receive {:DOWN, ^ref, _, _, _}
    assert {:ok, _} = Keys.authenticate(token)

    assert eventually(fn -> Process.whereis(Keys.Cache) not in [nil, pid] end, 1_000)
    assert Keys.Cache.check() == {:error, :not_loaded}

    {_, sup, _, _} = List.keyfind(Supervisor.which_children(Ket.Supervisor), Keys.Cache, 0)
    :ok = Supervisor.terminate_child(sup, :tables)
    assert Keys.authenticate(token) == :error
    assert Keys.Cache.flush() == 0
    {:ok, _} = Supervisor.restart_child(sup, :tables)

    assert :ok = Keys.Cache.reload_now()
    assert {:ok, _} = Keys.authenticate(token)
    assert Keys.Cache.check() == :ok
  end

  test "readiness fails once the last successful load is too old" do
    assert :ok = Keys.Cache.reload_now()
    assert Keys.Cache.check() == :ok
    Process.sleep(20)
    assert Keys.Cache.check(10) == {:error, :stale}

    boot = Application.get_env(:ket, :boot, [])
    Application.put_env(:ket, :boot, Keyword.put(boot, :app_db_url, "file:/x.db"))
    on_exit(fn -> Application.put_env(:ket, :boot, boot) end)
    assert Keyword.has_key?(Ket.Health.checks(), :keys)
  end

  test "the snapshot leaves out expired keys", %{org: org} do
    {:ok, token, key} = pat(org)
    set_key(key, expires_at: DateTime.add(DateTime.utc_now(), -1))
    refute Enum.any?(Keys.load(), &(elem(&1, 2) == key.id))
    assert :ok = Keys.Cache.reload_now()
    assert Keys.authenticate(token) == :error
  end

  test "a check reload loads only when the fingerprint moved", %{org: org} do
    {:ok, token, key} = pat(org)
    {:ok, revoked_token, revoked} = pat(org)
    assert :ok = Keys.Cache.reload_now()
    _ = :sys.get_state(Keys.Cache)
    # a missed {:put}: no DB change, so the cheap check does not reload
    :ets.delete(:ket_keys_by_hash, key.token_hash)
    assert :ok = Keys.Cache.reload_now(:check)
    assert Keys.authenticate(token) == :error

    # a revocation that missed its broadcast moves max(revoked_at)
    set_key(revoked, revoked_at: DateTime.utc_now())
    assert :ok = Keys.Cache.reload_now(:check)
    assert Keys.authenticate(revoked_token) == :error
    assert {:ok, _} = Keys.authenticate(token)
  end
end
