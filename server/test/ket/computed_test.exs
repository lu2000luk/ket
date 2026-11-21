defmodule Ket.ComputedTest do
  # shares the node's computed cache and PubSub: not async
  use Ket.RepoCase, async: false

  alias Ket.{Actor, Computed, Error, Keys, Ops, Tenancy}
  alias Ket.Audit.Entry
  alias Ket.Computed.{Cache, Value}

  @script %Actor{kind: :script, id: "scv_test"}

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

    %{org: org, prj: prj, env: env.id, user: Ket.ID.generate("usr")}
  end

  describe "values" do
    test "versions are monotonic across writes and deletes", %{env: env} do
      assert {:ok, %{version: 1, value: %{"a" => 1}}} =
               Computed.put(@script, env, "g", %{"a" => 1})

      assert {:ok, %{version: 2}} = Computed.put(@script, env, "g", [1, 2])
      assert {:ok, %{value: [1, 2], version: 2, user_id: nil}} = Computed.get(env, "g")

      assert {:ok, true} = Computed.delete(@script, env, "g")
      assert {:ok, nil} = Computed.get(env, "g")
      assert {:ok, false} = Computed.delete(@script, env, "g")
      assert {:ok, false} = Computed.delete(@script, env, "never")

      # the tombstone keeps the counter: an old ETag never matches a later value
      assert {:ok, %{version: 4, value: "back"}} = Computed.put(@script, env, "g", "back")
      assert {:ok, %{version: 4}} = Computed.get(env, "g")
    end

    test "concurrent writes get distinct versions", %{env: env} do
      {:ok, _} = Computed.put(@script, env, "c", 0)

      versions =
        1..20
        |> Task.async_stream(fn i -> Computed.put(@script, env, "c", i) end, max_concurrency: 20)
        |> Enum.map(fn {:ok, {:ok, e}} -> e.version end)

      assert Enum.sort(versions) == Enum.to_list(2..21)
      assert {:ok, %{version: 21}} = Computed.get(env, "c")
    end

    test "user scope: one value per user, defined on first write as secret", c do
      other = Ket.ID.generate("usr")

      assert {:ok, %{user_id: u, version: 1}} =
               Computed.put(@script, c.env, "u", 5, user_id: c.user)

      assert u == c.user
      assert {:ok, %{value: 5}} = Computed.get(c.env, "u", c.user)
      assert {:ok, nil} = Computed.get(c.env, "u", other)
      # the global read of a user key is nothing
      assert {:ok, nil} = Computed.get(c.env, "u")

      assert {:error, %Error{code: :invalid_input, details: %{reason: "scope_mismatch"}}} =
               Computed.put(@script, c.env, "u", 1)

      assert [%{key: "u", scope: :user, visibility: :secret}] =
               Computed.list_definitions(c.prj.id)

      assert {:ok, %{version: 1}} = Computed.put(@script, c.env, "p", 1, public: true)
      assert %{visibility: :public, scope: :global} = Computed.definition(c.env, "p")
    end

    test "validation: key, value size, ttl, user id", %{env: env} do
      for key <- ["", "a/b", "$x", String.duplicate("k", 201), 5] do
        assert {:error, %Error{code: :invalid_input}} = Computed.put(@script, env, key, 1)
      end

      big = String.duplicate("x", 64 * 1024)

      assert {:error, %Error{details: %{reason: "invalid_value"}}} =
               Computed.put(@script, env, "b", big)

      assert {:ok, _} = Computed.put(@script, env, "b", String.duplicate("x", 64 * 1024 - 2))

      for ttl <- [0, 10 * 365 * 86_400_000 + 1, 10 ** 18] do
        assert {:error, %Error{details: %{reason: "invalid_ttl"}}} =
                 Computed.put(@script, env, "b", 1, ttl_ms: ttl)
      end

      assert {:ok, _} = Computed.put(@script, env, "b", 1, ttl_ms: 10 * 365 * 86_400_000)

      assert {:error, %Error{code: :invalid_id}} =
               Computed.put(@script, env, "b", 1, user_id: "nope")
    end

    test "ttl: explicit, the definition default, and expired values read as missing", c do
      {:ok, _} = Computed.define(c.prj.id, %{key: "t", scope: "user", ttl_seconds: 30})
      now = DateTime.utc_now()

      {:ok, e} = Computed.put(@script, c.env, "t", 1, user_id: c.user)
      assert_in_delta DateTime.diff(e.expires_at, now), 30, 2

      {:ok, e} = Computed.put(@script, c.env, "t", 1, user_id: c.user, ttl_ms: 5_000)
      assert_in_delta DateTime.diff(e.expires_at, now), 5, 2

      Repo.update_all(Value, set: [expires_at: DateTime.add(now, -1)])
      assert {:ok, nil} = Computed.get(c.env, "t", c.user)
      # an expired value is not deleted again; the next write continues the version
      assert {:ok, false} = Computed.delete(@script, c.env, "t", user_id: c.user)
      assert {:ok, %{version: 3}} = Computed.put(@script, c.env, "t", 2, user_id: c.user)
    end

    test "define: upsert, scope is fixed, updates reach the cached reads", c do
      {:ok, d} = Computed.define(c.prj.id, %{key: "d", visibility: "public"})
      assert %{scope: :global, visibility: :public} = Computed.definition(c.env, "d")

      assert {:error, %Error{code: :conflict}} =
               Computed.define(c.prj.id, %{key: "d", scope: "user"})

      assert {:ok, %{id: id, visibility: :secret}} =
               Computed.define(c.prj.id, %{key: "d", visibility: "secret"})

      assert id == d.id
      assert %{visibility: :secret} = Computed.definition(c.env, "d")

      assert {:error, %Error{code: :invalid_input}} = Computed.define(c.prj.id, %{key: "bad key"})
    end
  end

  describe "cache" do
    test "an undefined key is not cached", c do
      assert nil == Computed.definition(c.env, "missing_key")
      assert [] == :ets.lookup(:ket_cmp_global, {:def, c.prj.id, "missing_key"})
    end

    test "an older version never replaces a newer one; a tombstone from another node reads as missing",
         c do
      {:ok, _} = Computed.put(@script, c.env, "o", "v1")
      {:ok, e2} = Computed.put(@script, c.env, "o", "v2")
      key = {:val, c.env, "o"}

      # a late broadcast of version 1 (another node's slow write) is ignored
      send(Cache, {:cmp_put, key, 1, %{e2 | version: 1, value: "v1"}})
      _ = :sys.get_state(Cache)
      assert {:ok, %{value: "v2", version: 2}} = Computed.get(c.env, "o")

      # a newer tombstone broadcast by another node replaces it and reads as missing
      now = DateTime.utc_now()
      send(Cache, {:cmp_put, key, 3, %{e2 | version: 3, value: nil, expires_at: now}})
      _ = :sys.get_state(Cache)
      assert {:ok, nil} = Computed.get(c.env, "o")
    end
  end

  describe "change notifications" do
    setup %{env: env} do
      Phoenix.PubSub.subscribe(Ket.PubSub, Computed.topic(env))
      :ok
    end

    test "sent after the outermost commit, never for a rollback", c do
      assert {:ok, _} =
               Repo.transact(fn ->
                 {:ok, _} = Computed.put(@script, c.env, "n", 1, user_id: c.user)
                 refute_received {:computed_changed, _}
                 {:ok, :done}
               end)

      assert_received {:computed_changed, msg}

      assert msg == %{
               env_id: c.env,
               key: "n",
               scope: :user,
               user_id: c.user,
               version: 1,
               etag: ~s("1"),
               deleted?: false
             }

      assert {:error, :nope} =
               Repo.transact(fn ->
                 {:ok, _} = Computed.put(@script, c.env, "g", 1)
                 {:error, :nope}
               end)

      refute_received {:computed_changed, _}

      {:ok, true} = Computed.delete(@script, c.env, "n", user_id: c.user)
      assert_received {:computed_changed, %{key: "n", version: 2, deleted?: true, etag: ~s("2")}}

      # nothing to delete: no notification
      {:ok, false} = Computed.delete(@script, c.env, "n", user_id: c.user)
      refute_received {:computed_changed, _}
    end
  end

  describe "ops" do
    setup c do
      {:ok, sk, _} = Keys.issue(%{kind: :sk, org_id: c.org.id, env_id: c.env, name: "sk"})
      {:ok, actor} = Keys.authenticate(sk)
      %{actor: actor}
    end

    test "define, set, get, list, delete; writes are audited", %{actor: a} = c do
      assert {:ok, %{id: "cmp_" <> _, scope: :user}} =
               Ops.run("computed.define", a, %{project_id: c.prj.id, key: "k", scope: "user"})

      assert {:ok, %{version: 1, value: %{"x" => 1}}} =
               Ops.run("computed.set", a, %{
                 env_id: c.env,
                 key: "k",
                 user_id: c.user,
                 value: %{"x" => 1}
               })

      assert {:ok, %{value: %{"x" => 1}, version: 1}} =
               Ops.run("computed.get", a, %{env_id: c.env, key: "k", user_id: c.user})

      assert {:ok, %{value: nil, version: nil}} =
               Ops.run("computed.get", a, %{env_id: c.env, key: "missing"})

      assert {:ok, %{definitions: [%{key: "k", visibility: :secret}]}} =
               Ops.run("computed.list", a, %{env_id: c.env})

      assert {:ok, %{deleted: true}} =
               Ops.run("computed.delete", a, %{env_id: c.env, key: "k", user_id: c.user})

      assert ~w(computed.define computed.delete computed.set) ==
               Repo.all(from e in Entry, select: e.op, order_by: e.op)
    end

    test "a script needs the computed capability", c do
      script = %Actor{
        kind: :script,
        id: "scv_x",
        org_id: c.org.id,
        scopes: ["computed:read"],
        env_ids: [c.env]
      }

      assert {:ok, _} = Ops.run("computed.get", script, %{env_id: c.env, key: "k"})

      assert {:error, %Error{code: :forbidden}} =
               Ops.run("computed.set", script, %{env_id: c.env, key: "k", value: 1})
    end
  end
end
