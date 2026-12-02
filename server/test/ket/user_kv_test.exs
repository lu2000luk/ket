defmodule Ket.UserKVTest do
  # Single node: the application's own `state` role with `Ket.UserKV.Store` over the app DB.
  use Ket.RepoCase, async: false

  alias Ket.{Actor, Error, Ops, Shard, Tenancy, UserKV}
  alias Ket.Analytics.CH.Migrator
  alias Ket.Tenancy.{Member, ProjectGrant}
  alias Ket.UserKV.Store
  alias Ket.UserKV.Store.Row
  alias Ket.UserKV.Sweeper

  @script %Actor{kind: :script, id: "scr_x"}
  @system %Actor{kind: :system, id: "system"}

  setup do
    on_exit(&Shard.flush/0)
    %{env: Ket.ID.generate("env"), user: Ket.ID.generate("usr")}
  end

  defp rows(env, user),
    do: Repo.all(from r in Row, where: r.env_id == ^env and r.user_id == ^user)

  describe "reserved namespace" do
    test "script, api key, member and agent writes are rejected; system may write", c do
      for kind <- [:script, :api_key, :member, :agent, :mcp, :service_account] do
        actor = %Actor{kind: kind, id: "x"}

        for result <- [
              UserKV.set(actor, c.env, c.user, "$flags.vip", "on"),
              UserKV.incr(actor, c.env, c.user, "$n"),
              UserKV.delete(actor, c.env, c.user, "$flags.vip"),
              UserKV.update(actor, c.env, c.user, "$x", fn _ -> 1 end)
            ] do
          assert {:error, %Error{code: :invalid_input, details: %{reason: "reserved_key"}}} =
                   result
        end
      end

      assert {:ok, %{version: v}} = UserKV.put_reserved(c.env, c.user, "$flags.vip", "on")
      assert {:ok, %{value: "on", version: ^v}} = UserKV.get(c.env, c.user, "$flags.vip")
      assert {:ok, [%{key: "$flags.vip"}]} = UserKV.list(c.env, c.user)
      assert {:ok, _} = UserKV.set(@system, c.env, c.user, "$flags.vip", "off")
    end

    test "put_reserved only takes reserved keys", c do
      assert_raise FunctionClauseError, fn -> UserKV.put_reserved(c.env, c.user, "plain", 1) end
    end
  end

  describe "values and keys" do
    test "validation", c do
      big = String.duplicate("a", 16_384)

      assert {:error, %Error{details: %{reason: "invalid_value"}}} =
               UserKV.set(@script, c.env, c.user, "k", big)

      assert {:error, %Error{details: %{reason: "invalid_value"}}} =
               UserKV.set(@script, c.env, c.user, "k", :atom)

      assert {:error, %Error{details: %{reason: "invalid_value"}}} =
               UserKV.set(@script, c.env, c.user, "k", %{a: 1})

      assert {:error, %Error{details: %{reason: "invalid_key"}}} =
               UserKV.set(@script, c.env, c.user, "", 1)

      long = String.duplicate("k", 201)

      assert {:error, %Error{details: %{reason: "invalid_key"}}} =
               UserKV.set(@script, c.env, c.user, long, 1)

      assert {:error, %Error{details: %{reason: "invalid_ttl"}}} =
               UserKV.set(@script, c.env, c.user, "k", 1, ttl_ms: 0)

      assert {:error, %Error{code: :invalid_id}} = UserKV.set(@script, c.env, "nope", "k", 1)
      assert {:ok, _} = UserKV.set(@script, c.env, c.user, "k", %{"a" => [1, nil, true, "x"]})
      assert {:ok, %{value: %{"a" => [1, nil, true, "x"]}}} = UserKV.get(c.env, c.user, "k")
    end

    test "limits: 1000 keys, 1 MiB per user", c do
      for i <- 1..1000, do: {:ok, _} = UserKV.set(@script, c.env, c.user, "k#{i}", i)

      assert {:error, %Error{details: %{reason: "key_limit"}}} =
               UserKV.set(@script, c.env, c.user, "k1001", 1)

      # an existing key can still change
      assert {:ok, _} = UserKV.set(@script, c.env, c.user, "k1", 2)

      user2 = Ket.ID.generate("usr")
      blob = String.duplicate("b", 16_000)

      results = for i <- 1..70, do: UserKV.set(@script, c.env, user2, "b#{i}", blob)
      assert Enum.count(results, &match?({:ok, _}, &1)) == 65
      assert {:error, %Error{details: %{reason: "size_limit"}}} = List.last(results)
    end
  end

  describe "cas, incr, update" do
    test "versions are monotonic, cas conflicts carry the current version", c do
      assert {:ok, %{version: v1}} = UserKV.cas(@script, c.env, c.user, "f", nil, "a")

      assert {:error, %Error{code: :conflict, details: %{version: ^v1}}} =
               UserKV.cas(@script, c.env, c.user, "f", nil, "b")

      assert {:ok, %{version: v2}} = UserKV.cas(@script, c.env, c.user, "f", v1, "b")
      assert v2 > v1
      assert {:error, %Error{code: :conflict}} = UserKV.cas(@script, c.env, c.user, "f", v1, "c")
      assert {:ok, %{version: v3}} = UserKV.delete(@script, c.env, c.user, "f")
      assert v3 > v2
      assert {:ok, nil} = UserKV.get(c.env, c.user, "f")

      assert {:error, %Error{code: :conflict, details: %{version: nil}}} =
               UserKV.cas(@script, c.env, c.user, "f", v2, "d")

      # re-creating never reuses a version
      assert {:ok, %{version: v4}} = UserKV.cas(@script, c.env, c.user, "f", nil, "e")
      assert v4 > v3
    end

    test "concurrent incr is exact; incr on a non-number is rejected", c do
      1..40
      |> Task.async_stream(fn _ -> UserKV.incr(@script, c.env, c.user, "n", 2) end,
        max_concurrency: 40
      )
      |> Stream.run()

      assert {:ok, %{value: 80}} = UserKV.get(c.env, c.user, "n")
      UserKV.set(@script, c.env, c.user, "s", "text")

      assert {:error, %Error{details: %{reason: "not_a_number"}}} =
               UserKV.incr(@script, c.env, c.user, "s")

      assert {:error, %Error{details: %{reason: "invalid_value"}}} =
               UserKV.incr(@script, c.env, c.user, "n", "x")
    end

    test "incr keeps the 16 KiB value cap and rejects a float overflow", c do
      huge = Integer.pow(10, 16_384)

      assert {:error, %Error{details: %{reason: "invalid_value"}}} =
               UserKV.incr(@script, c.env, c.user, "big", huge)

      {:ok, _} = UserKV.set(@script, c.env, c.user, "f", 1.0e308)

      assert {:error, %Error{details: %{reason: "invalid_value"}}} =
               UserKV.incr(@script, c.env, c.user, "f", 1.0e308)

      assert {:ok, %{value: 1.0e308}} = UserKV.get(c.env, c.user, "f")
      assert {:ok, nil} = UserKV.get(c.env, c.user, "big")
    end

    test "update runs a CAS loop: concurrent updaters all land, a hot key gives up with conflict",
         c do
      1..20
      |> Task.async_stream(
        fn _ -> UserKV.update(@script, c.env, c.user, "u", &((&1 || 0) + 1), []) end,
        max_concurrency: 20
      )
      |> Enum.each(fn {:ok, r} ->
        assert match?({:ok, _}, r) or match?({:error, %Error{code: :conflict}}, r)
      end)

      # every acknowledged update landed exactly once (the 5-try cap may give up under 20-way contention)
      assert {:ok, %{value: n}} = UserKV.get(c.env, c.user, "u")
      assert n in 1..20

      # an updater that loses every race: another writer slips in between its read and its write
      parent = self()

      lose = fn old ->
        UserKV.set(@system, c.env, c.user, "race", (old || 0) + 1)
        send(parent, :tried)
        "loser"
      end

      assert {:error, %Error{code: :conflict}} =
               UserKV.update(@script, c.env, c.user, "race", lose)

      for _ <- 1..5, do: assert_received(:tried)
      refute_received :tried
    end

    test "update with an updater that sees the stored value", c do
      assert {:ok, %{value: 10}} = UserKV.update(@script, c.env, c.user, "d", fn nil -> 10 end)
      assert {:ok, %{value: 15}} = UserKV.update(@script, c.env, c.user, "d", &(&1 + 5))
    end
  end

  describe "idem keys" do
    test "a retry never applies incr, set or delete twice", c do
      assert {:ok, %{value: 1} = r} = UserKV.incr(@script, c.env, c.user, "n", 1, idem: "i1")
      assert UserKV.incr(@script, c.env, c.user, "n", 1, idem: "i1") == {:ok, r}
      assert {:ok, %{value: 2}} = UserKV.incr(@script, c.env, c.user, "n", 1, idem: "i2")
      assert {:ok, %{value: 2}} = UserKV.get(c.env, c.user, "n")

      assert {:ok, s} = UserKV.set(@script, c.env, c.user, "s", "first", idem: "s1")
      assert {:ok, _} = UserKV.set(@system, c.env, c.user, "s", "other")
      assert UserKV.set(@script, c.env, c.user, "s", "first", idem: "s1") == {:ok, s}
      assert {:ok, %{value: "other"}} = UserKV.get(c.env, c.user, "s")
    end

    test "update replays apply the updater's write once", c do
      opts = [idem: "inv-1:1"]

      assert {:ok, %{value: 1} = r} =
               UserKV.update(@script, c.env, c.user, "d", &((&1 || 0) + 1), opts)

      assert UserKV.update(@script, c.env, c.user, "d", &((&1 || 0) + 1), opts) == {:ok, r}
      assert {:ok, %{value: 1}} = UserKV.get(c.env, c.user, "d")
    end

    test "survive a restart of the state role (flushed and reloaded from the app DB)", c do
      assert {:ok, %{value: 5}} = UserKV.incr(@script, c.env, c.user, "n", 5, idem: "r1")
      assert {:ok, %{value: 7}} = UserKV.incr(@script, c.env, c.user, "n", 2, idem: "r2")

      :ok = Supervisor.terminate_child(Ket.Supervisor, {:role, :state})

      assert [%{key: "n", version: 2}] =
               Enum.map(rows(c.env, c.user), &Map.take(&1, [:key, :version]))

      {:ok, _} = Supervisor.restart_child(Ket.Supervisor, {:role, :state})

      assert {:ok, %{value: 7}} = UserKV.incr(@script, c.env, c.user, "n", 2, idem: "r2")
      assert {:ok, %{value: 5}} = UserKV.incr(@script, c.env, c.user, "n", 5, idem: "r1")
      assert {:ok, %{value: 7}} = UserKV.get(c.env, c.user, "n")
      assert {:ok, %{value: 8}} = UserKV.incr(@script, c.env, c.user, "n", 1, idem: "r3")
    end

    test "survive the owner dropping the key and another owner loading it", c do
      assert {:ok, %{value: 1}} =
               UserKV.incr(@script, c.env, c.user, "n", 1, idem: "h1", durable: true)

      # what a handoff does: the holder flushes and drops, the next owner loads from the store
      key = UserKV.shard_key(c.env, c.user)
      :ok = Shard.flush()
      {:ok, {state, version}} = Store.load([], key)
      assert version > 0 and map_size(state.kv) == 1

      assert {:ok, %{value: 1}} = UserKV.incr(@script, c.env, c.user, "n", 1, idem: "h1")
    end
  end

  describe "persistence and expiry" do
    test "rows follow the flush: set, change, delete", c do
      {:ok, _} = UserKV.set(@script, c.env, c.user, "a", %{"x" => 1}, durable: true)
      {:ok, _} = UserKV.set(@script, c.env, c.user, "b", 2, durable: true, ttl_ms: 60_000)
      [a, b] = Enum.sort_by(rows(c.env, c.user), & &1.key)
      assert {a.value, a.updated_by, a.expires_at} == {~s({"x":1}), "scr_x", nil}
      assert %DateTime{} = b.expires_at

      {:ok, _} = UserKV.set(@system, c.env, c.user, "a", 3, durable: true)
      {:ok, _} = UserKV.delete(@script, c.env, c.user, "b", durable: true)
      assert [%{key: "a", value: "3", updated_by: "system"}] = rows(c.env, c.user)
    end

    test "expired keys read as absent, sweep removes them through the owner", c do
      # "gone" is written last: a write drops expired entries, so a later write could remove it before the sweep
      {:ok, _} = UserKV.set(@script, c.env, c.user, "stay", 1, ttl_ms: 600_000, durable: true)
      {:ok, _} = UserKV.set(@script, c.env, c.user, "forever", 1, durable: true)
      {:ok, _} = UserKV.set(@script, c.env, c.user, "gone", 1, ttl_ms: 1_000, durable: true)
      later = System.system_time(:millisecond) + 10_000

      assert [_, _, _] = rows(c.env, c.user)
      assert Sweeper.sweep(later) >= 1
      assert :ok = Shard.flush()

      assert ["forever", "stay"] = c.env |> rows(c.user) |> Enum.map(& &1.key) |> Enum.sort()
      assert {:ok, [%{key: "forever"}, %{key: "stay"}]} = UserKV.list(c.env, c.user)
    end

    test "an expired key can be re-created with cas nil", c do
      {:ok, _} = UserKV.set(@script, c.env, c.user, "t", 1, ttl_ms: 1)
      Process.sleep(5)
      assert {:ok, nil} = UserKV.get(c.env, c.user, "t")
      assert {:ok, %{value: 2}} = UserKV.cas(@script, c.env, c.user, "t", nil, 2)
    end

    test "incr keeps the expiry unless a ttl is given", c do
      {:ok, _} = UserKV.set(@script, c.env, c.user, "n", 1, ttl_ms: 600_000)
      {:ok, _} = UserKV.incr(@script, c.env, c.user, "n", 1)
      assert {:ok, %{value: 2, expires_at: %DateTime{}}} = UserKV.get(c.env, c.user, "n")
    end

    test "get_many and list prefix", c do
      for k <- ~w(a.1 a.2 b.1), do: UserKV.set(@script, c.env, c.user, k, k)

      assert {:ok, %{"a.1" => %{value: "a.1"}, "b.1" => _} = m} =
               UserKV.get_many(c.env, c.user, ~w(a.1 b.1 nope))

      assert map_size(m) == 2
      assert {:ok, [%{key: "a.1"}, %{key: "a.2"}]} = UserKV.list(c.env, c.user, "a.")
    end
  end

  describe "change log in ClickHouse" do
    @host System.get_env("KET_DEPS_HOST", "127.0.0.1")
    @sql Path.expand("../../priv/ch/migrations/0003_user_store.sql", __DIR__)

    setup do
      db = "a28_ukv_#{Base.encode16(:crypto.strong_rand_bytes(5), case: :lower)}"
      conn_opts = [hostname: @host, port: 18_123, username: "ket", password: "ket"]
      {:ok, admin} = Ch.start_link(conn_opts)

      [ddl] =
        Regex.run(
          ~r/CREATE TABLE IF NOT EXISTS \{database\}\.user_kv_changes.*?;/s,
          File.read!(@sql)
        )

      dir = Path.join(System.tmp_dir!(), db)
      File.mkdir_p!(dir)
      File.write!(Path.join(dir, "0001_kv.sql"), ddl)
      [1] = Migrator.run(admin, database: db, path: dir)
      {:ok, conn} = Ch.start_link([database: db] ++ conn_opts)
      Application.put_env(:ket, Ket.UserKV, ch: conn)

      on_exit(fn ->
        Application.delete_env(:ket, Ket.UserKV)
        {:ok, drop} = Ch.start_link(conn_opts)
        Ch.query!(drop, "DROP DATABASE IF EXISTS #{db}")
        File.rm_rf(dir)
      end)

      %{conn: conn}
    end

    test "flushes write change rows; reserved keys are not exported", c do
      {:ok, %{version: v1}} = UserKV.set(@script, c.env, c.user, "k", %{"a" => 1}, durable: true)
      {:ok, _} = UserKV.put_reserved(c.env, c.user, "$flags.x", "on", durable: true)
      {:ok, %{version: v2}} = UserKV.set(@script, c.env, c.user, "k", 2, durable: true)
      {:ok, %{version: v3}} = UserKV.delete(@script, c.env, c.user, "k", durable: true)
      Shard.flush()

      %{rows: rows} =
        Ch.query!(
          c.conn,
          "SELECT key, value, version, actor FROM user_kv_changes ORDER BY version"
        )

      assert [
               ["k", ~s({"a":1}), ^v1, "scr_x"],
               ["k", "2", ^v2, "scr_x"],
               ["k", "null", ^v3, ""]
             ] = rows

      assert v1 < v2 and v2 < v3
    end
  end

  describe "ops" do
    setup c do
      {:ok, org} = Tenancy.create_org(%{slug: "acme", name: "Acme"})
      {:ok, p} = Tenancy.create_project(%{org_id: org.id, slug: "app", name: "App"})

      {:ok, env} =
        Tenancy.create_environment(%{
          project_id: p.id,
          name: "Prod",
          slug: "prod",
          kind: "production"
        })

      admin = Repo.insert!(%Member{email: "a@b.c"})
      viewer = Repo.insert!(%Member{email: "v@b.c"})
      Repo.insert!(%ProjectGrant{project_id: p.id, member_id: admin.id, role: "project_admin"})
      Repo.insert!(%ProjectGrant{project_id: p.id, member_id: viewer.id, role: "viewer"})
      mk = fn m -> %Actor{kind: :member, id: m.id, org_id: org.id, request_id: "r"} end
      Map.merge(c, %{op_env: env.id, admin: mk.(admin), viewer: mk.(viewer)})
    end

    test "set, get, list, delete with authz and audit", c do
      base = %{"env_id" => c.op_env, "user_id" => c.user}

      # no owner warm-up: the shard write runs before the Op's transaction (`prepare/3`), so a cold owner loading the
      # user from the DB does not wait on the (Postgres sandbox) connection the transaction would hold
      run = fn name, actor, extra -> Ops.run(name, actor, Map.merge(base, extra)) end

      assert {:ok, %{version: v}} =
               run.("users.kv_set", c.admin, %{"key" => "k", "value" => %{"a" => 1}})

      assert {:ok, %{value: %{"a" => 1}, version: ^v}} =
               run.("users.kv_get", c.viewer, %{"key" => "k"})

      # the write Ops return after the owner's flush: the row is on disk without a Shard.flush
      assert [%{key: "k"}] = rows(c.op_env, c.user)

      assert {:ok, %{entries: [%{key: "k"}]}} = run.("users.kv_list", c.viewer, %{})
      # the declared output matches the returned shape
      {:ok, op} = Ops.fetch("users.kv_list")

      assert %{entries: %{type: :array, items: Ket.Ops.Users.KvEntry}} =
               op.output.schema().properties

      assert {:ok, %{value: nil, version: nil}} = run.("users.kv_get", c.viewer, %{"key" => "zz"})

      assert {:error, %Error{code: :forbidden}} =
               run.("users.kv_set", c.viewer, %{"key" => "k", "value" => 1})

      assert {:error, %Error{code: :conflict}} =
               run.("users.kv_set", c.admin, %{"key" => "k", "value" => 1, "if_match" => v + 100})

      assert {:error, %Error{code: :conflict}} =
               run.("users.kv_set", c.admin, %{"key" => "k", "value" => 1, "if_match" => 0})

      assert {:ok, %{value: 2}} =
               run.("users.kv_set", c.admin, %{"key" => "k", "value" => 2, "if_match" => v})

      assert {:error, %Error{code: :invalid_input, details: %{reason: "reserved_key"}}} =
               run.("users.kv_set", c.admin, %{"key" => "$flags.x", "value" => 1})

      assert {:error, %Error{details: %{reason: "reserved_key"}}} =
               run.("users.kv_delete", c.admin, %{"key" => "$flags.x"})

      assert {:ok, %{value: 7}} =
               run.("users.kv_set", c.admin, %{"key" => "i", "value" => 7, "idem" => "a"})

      assert {:ok, %{value: 7}} =
               run.("users.kv_set", c.admin, %{"key" => "i", "value" => 8, "idem" => "a"})

      assert {:ok, %{value: 7}} = run.("users.kv_get", c.admin, %{"key" => "i"})

      assert {:error, %Error{code: :forbidden}} =
               run.("users.kv_delete", c.viewer, %{"key" => "k"})

      assert {:ok, _} = run.("users.kv_delete", c.admin, %{"key" => "k"})
      assert {:ok, %{value: nil}} = run.("users.kv_get", c.admin, %{"key" => "k"})

      # reads and rejected calls are not audited
      ops = Ket.Audit.Entry |> Repo.all() |> Enum.map(& &1.op) |> Enum.frequencies()
      assert ops == %{"users.kv_delete" => 1, "users.kv_set" => 4}
    end

    test "users.kv_incr: the app-API form of user.kv.incr (#106 parity)", c do
      run = fn actor, extra ->
        Ops.run(
          "users.kv_incr",
          actor,
          Map.merge(%{"env_id" => c.op_env, "user_id" => c.user}, extra)
        )
      end

      assert {:ok, %{key: "n", value: 1, version: v1}} = run.(c.admin, %{"key" => "n"})

      assert {:ok, %{value: 6, version: v2}} =
               run.(c.admin, %{"key" => "n", "by" => 5, "idem" => "x"})

      assert v2 > v1
      # the same idempotency key adds nothing twice
      assert {:ok, %{value: 6}} = run.(c.admin, %{"key" => "n", "by" => 5, "idem" => "x"})
      assert {:ok, %{value: 4}} = run.(c.admin, %{"key" => "n", "by" => -2})
      assert {:error, %Error{code: :forbidden}} = run.(c.viewer, %{"key" => "n"})
      assert {:error, %Error{}} = run.(c.admin, %{"key" => "$flags.x"})

      assert {:ok, %{value: 4}} =
               Ops.run("users.kv_get", c.viewer, %{
                 "env_id" => c.op_env,
                 "user_id" => c.user,
                 "key" => "n"
               })
    end

    test "script actors cannot reach reserved keys through the Ops either", c do
      # scripts have no Ops permission yet (Authz grants them nothing): forbidden before the key check
      assert {:error, %Error{code: :forbidden}} =
               Ops.run("users.kv_set", %{@script | org_id: "org"}, %{
                 "env_id" => c.op_env,
                 "user_id" => c.user,
                 "key" => "$x",
                 "value" => 1
               })
    end
  end
end
