defmodule Ket.Scripts.HookCacheTest do
  # The hook output cache (03 §6.4, R-27, roadmap #209): `deps` validation at manifest extraction, the dep
  # fingerprint, and dispatch through the real Runtime.invoke and bridge context against a stand-in workerd on a unix
  # socket (a handler's behaviour comes from its version key `scv_<mode>:<tag>`). The flag snapshot, the dispatcher
  # and the cache are node-global: not async.
  use Ket.RepoCase, async: false

  alias Ket.{Actor, Tenancy, UserKV}
  alias Ket.Flags.{Snapshot, Store}
  alias Ket.Ops.ScriptCache.Clear
  alias Ket.Scripts.{Bridge, Dispatch, Manifest, Runtime}
  alias Ket.Scripts.Dispatch.Cache

  @hook "ai.onRequest.initialPickModel"
  @sys %Actor{kind: :system}

  defmodule Standin do
    @moduledoc false
    @behaviour Plug
    import Plug.Conn

    alias Ket.Scripts.Bridge.Dispatch, as: BridgeDispatch

    def init(o), do: o

    def call(%{method: "GET"} = conn, _), do: send_resp(conn, 200, ~s({"boot":"boot"}))

    def call(conn, _) do
      {:ok, body, conn} = read_body(conn)
      ctx = Jason.decode!(body)["ctx"]
      [key] = get_req_header(conn, "ket-version-key")
      inv = List.first(get_req_header(conn, "ket-invocation"))

      cached =
        case :ets.lookup(:ket_bridge_ctx, inv) do
          [entry] -> elem(entry, 1)[:cached]
          [] -> nil
        end

      send(Application.fetch_env!(:ket, :hook_cache_test_pid), {:invoked, key, ctx, cached})
      [mode | _] = key |> String.trim_leading("scv_") |> String.split(":")
      side(mode, inv, Jason.decode!(body)["env"])
      reply(conn, mode, ctx)
    end

    # a failed bridge call the script catches, with no span of it (an Elixir hook, or past the shim's 256 spans)
    defp side("caught", inv, _env) do
      {:ok, call} = BridgeDispatch.authorize(inv)
      {:error, _, _, _} = BridgeDispatch.run(call, "no.such_op", %{})
    end

    # a dep changes while the hook runs
    defp side("flip", _inv, env) do
      {:ok, _} =
        Store.update(env, "router", %{default_serve: %{"variant" => "b"}}, %Ket.Actor{
          kind: :system
        })

      Snapshot.recheck()
    end

    defp side(_mode, _inv, _env), do: :ok

    defp reply(conn, "ok", ctx),
      do:
        json(conn, %{
          result: "model-" <> to_string(ctx["n"]),
          effects: [%{t: "ai.set_params", v: %{temperature: 0.2}}]
        })

    defp reply(conn, "nil", _ctx), do: json(conn, %{result: nil})

    defp reply(conn, "unavailable", _ctx),
      do: json(conn, %{result: "fallback", spans: [%{op: "config.get", status: "unavailable"}]})

    defp reply(conn, "truncated", _ctx),
      do: json(conn, %{result: "m", spans: [], bridge: %{calls: 300}})

    defp reply(conn, mode, _ctx) when mode in ["caught", "flip"], do: json(conn, %{result: "m"})
    defp reply(conn, "throw", _ctx), do: json(conn, %{error: %{name: "Error", message: "boom"}})

    # a bridge call of the invocation was refused (03 §6.4): its result is not cached
    defp reply(conn, "refused", _ctx),
      do:
        json(conn, %{
          result: "m",
          spans: [%{op: "events.trigger", status: "read_only_cached_hook"}]
        })

    defp json(conn, map),
      do: send_resp(conn, 200, Jason.encode!(Map.merge(%{effects: [], logs: []}, map)))
  end

  defmodule Echo do
    @moduledoc false
    def call(_call, args), do: {:ok, args}
  end

  # --- manifest extraction --------------------------------------------------------------------------------------

  defp m(hooks),
    do: %{"apiVersion" => "2026-11", "hooks" => hooks, "capabilities" => %{}, "schedules" => []}

  defp hk(id, opts), do: %{"id" => id, "options" => opts}

  defp manifest_error(id, opts) do
    assert {:error, [%{"message" => msg}]} = Manifest.check(m([hk(id, opts)]))
    msg
  end

  test "deps and cacheTtlMs are validated per hook family" do
    ok = %{
      "deps" => ["user.flags.new-router", "request.model", "user.props.plan", "conversation"],
      "cacheTtlMs" => 60_000
    }

    assert {:ok, _, [row], []} = Manifest.check(m([hk(@hook, ok)]))
    assert row.options["deps"] == ok["deps"]
    # an empty list turns the cache on with no deps (only the version and env key it)
    assert {:ok, _, _, []} = Manifest.check(m([hk("flags.evaluate:x", %{"deps" => []})]))

    assert manifest_error("http.route:GET /x", %{"deps" => ["user"]}) =~ "no cacheable result"
    assert manifest_error("crash.report", %{"deps" => ["user"]}) =~ "no cacheable result"
    assert manifest_error(@hook <> ".background", %{"deps" => ["user"]}) =~ "deps"
    assert manifest_error(@hook, %{"deps" => "user"}) =~ "list"

    assert manifest_error(@hook, %{"deps" => Enum.map(1..17, &"user.props.p#{&1}")}) =~
             "at most 16"

    # conversation only where the ctx has one
    assert manifest_error("flags.evaluate:x", %{"deps" => ["conversation"]}) =~
             "not a ctx path of flags.evaluate"

    for bad <- ["user.bogus", "user.props.", "request", "input..x", "env.id", "nope", 7] do
      assert manifest_error(@hook, %{"deps" => [bad]}) =~ "deps", inspect(bad)
    end

    assert manifest_error(@hook, %{"cacheTtlMs" => 60_000}) =~ "needs deps"
    assert manifest_error(@hook, %{"deps" => [], "cacheTtlMs" => 999}) =~ "cacheTtlMs"

    assert manifest_error(@hook, %{"deps" => [], "cacheTtlMs" => 604_800_001}) =~
             "cacheTtlMs"
  end

  test "the fingerprint is the declared paths' values, whatever the key style of the ctx" do
    env = Ket.ID.generate("env")
    deps = ["user.props.plan", "request.model", "input.n"]

    a = %{
      "user" => %{"props" => %{"plan" => "pro", "x" => 1}},
      "request" => %{"model" => "m"},
      "n" => 1
    }

    atoms = %{user: %{props: %{plan: "pro", x: 2}}, request: %{model: "m"}, n: 1}

    assert {:ok, fp} = Cache.fingerprint(deps, a, env)
    # `x` is not a dep: it does not split entries
    assert Cache.fingerprint(deps, atoms, env) == {:ok, fp}
    refute Cache.fingerprint(deps, put_in(a, ["user", "props", "plan"], "free"), env) == {:ok, fp}
    # nested objects are canonical (sorted keys)
    assert Cache.fingerprint(["input.o"], %{"o" => %{"a" => 1, "b" => 2}}, env) ==
             Cache.fingerprint(["input.o"], %{"o" => %{"b" => 2, "a" => 1}}, env)

    assert Cache.ttl_ms(%{}) == 86_400_000
    assert Cache.ttl_ms(%{cache_ttl_ms: 5_000}) == 5_000
  end

  test "a resolveAlias key always includes the alias, declared or not" do
    s = %{env_id: Ket.ID.generate("env"), hook: "ai.onRequest.resolveAlias"}
    h = %{deps: ["env"]}
    t = %{version_key: "scv_ok:1"}
    key = fn hook, alias -> Cache.key(h, t, %{"alias" => alias}, %{s | hook: hook}) end

    refute key.(s.hook, "a") == key.(s.hook, "b")
    assert key.(@hook, "a") == key.(@hook, "b")
  end

  # --- the read-only bridge -------------------------------------------------------------------------------------

  describe "the bridge of a hook with deps" do
    setup do
      dir = Path.join(System.tmp_dir!(), "ket-hc-br-#{System.unique_integer([:positive])}")
      File.mkdir_p!(dir)
      File.chmod!(dir, 0o700)
      start_supervised!({Bridge, sock: Path.join(dir, "bridge.sock")})

      Application.put_env(:ket, :bridge_ops, %{
        "test.read" => {"kv:read", {Echo, :call}},
        "test.write" => {"kv:write", {Echo, :call}}
      })

      on_exit(fn ->
        Application.delete_env(:ket, :bridge_ops)
        File.rm_rf(dir)
      end)

      call = %{
        inv: Ket.ID.generate("inv"),
        env_id: Ket.ID.generate("env"),
        variant: :sync,
        request_path: true,
        hook: @hook,
        capabilities: ["kv:read", "kv:write", "events:write", "jobs:write"],
        cached: true
      }

      %{call: call}
    end

    test "writes, events.trigger, jobs and non-GET fetches fail with read_only_cached_hook", %{
      call: call
    } do
      for {op, args} <- [
            {"test.write", %{}},
            {"events.trigger", %{"name" => "seen"}},
            {"jobs.enqueue", %{"name" => "j"}},
            {"net.fetch", %{"url" => "https://api.example.com", "method" => "POST"}},
            {"ext.call", %{}}
          ] do
        assert {:error, :read_only_cached_hook, msg, _} = Bridge.Dispatch.run(call, op, args),
               op

        assert msg =~ "may only read"
      end

      assert {:ok, %{"a" => 1}} = Bridge.Dispatch.run(call, "test.read", %{"a" => 1})
      # without deps the same write runs
      assert {:ok, %{}} = Bridge.Dispatch.run(%{call | cached: false}, "test.write", %{})
    end
  end

  # --- dispatch -------------------------------------------------------------------------------------------------

  describe "dispatch" do
    setup do
      start_supervised!(Runtime.Watchdog)
      dir = Path.join(System.tmp_dir!(), "ket-hc-#{System.unique_integer([:positive])}")
      File.mkdir_p!(dir)
      File.chmod!(dir, 0o700)
      start_supervised!({Bridge, sock: Path.join(dir, "bridge.sock")})
      wd = Path.join(dir, "wd.sock")
      start_supervised!({Bandit, plug: Standin, ip: {:local, wd}, port: 0, startup_log: false})
      start_supervised!({Finch, name: Runtime.Finch})
      :persistent_term.put({Runtime, :max_inflight}, 64)
      :ets.insert(:ket_wd_procs, {{:default, 0}, self(), wd, "boot", :ready, 0})
      start_supervised!({Dispatch, workerd_procs: 1, scripts_max_inflight: 1})
      Application.put_env(:ket, :hook_cache_test_pid, self())

      on_exit(fn ->
        File.rm_rf(dir)
        Application.delete_env(:ket, :hook_cache_test_pid)
      end)

      {:ok, org} = Tenancy.create_org(%{slug: "acme", name: "Acme"})
      {:ok, prj} = Tenancy.create_project(%{org_id: org.id, slug: "app", name: "App"})

      {:ok, env} =
        Tenancy.create_environment(%{
          project_id: prj.id,
          slug: "prod",
          name: "P",
          kind: :production
        })

      {:ok, _} =
        Store.create(
          prj.id,
          %{
            key: "router",
            name: "router",
            value_type: "string",
            variants: [%{key: "a", value: "A"}, %{key: "b", value: "B"}]
          },
          @sys
        )

      {:ok, _} = Store.toggle(env.id, "router", true, @sys)
      c = %{env: env.id, prj: prj.id, script_id: Ket.ID.generate("scr")}
      serve(c, "a")

      # warms the runtime's connection, so no test's first call is a cold outlier whose p50 rejects the next
      install!(c, %{@hook => [h(c, "scv_nil:warm")]})
      {:ok, _} = Dispatch.run(env.id, @hook, fn -> %{} end, trigger_id: "warm")
      flush()
      c
    end

    test "a deps: [user.flags.<key>] router runs once per distinct flag value, effects re-applied on hits",
         c do
      install!(c, %{@hook => [h(c, "scv_ok:1", %{deps: ["user.flags.router"]})]})

      for _ <- 1..3 do
        assert {:ok, %{results: ["model-1"], effects: [%{"t" => "ai.set_params"}]}} = run(c)
      end

      assert_received {:invoked, "scv_ok:1", _, true}
      refute_received {:invoked, _, _, _}

      serve(c, "b")
      assert {:ok, %{results: ["model-1"]}} = run(c)
      assert_received {:invoked, "scv_ok:1", _, true}

      # back to a value already seen: a hit
      serve(c, "a")
      assert {:ok, %{results: ["model-1"]}} = run(c)
      refute_received {:invoked, _, _, _}

      # a dep the handler does not declare (input.n here) never splits entries
      assert {:ok, %{results: ["model-1"]}} = run(c, %{"n" => 2})
      refute_received {:invoked, _, _, _}

      assert %{hit: 4, miss: 2} = Dispatch.stats(c.env)[@hook].cache
    end

    test "a redeploy, a TTL past its end or a clear misses", c do
      deps = %{deps: ["input.n"]}
      install!(c, %{@hook => [h(c, "scv_ok:1", deps)]})
      {:ok, _} = run(c)
      assert_received {:invoked, "scv_ok:1", _, _}

      # a new version key (a redeploy) is a new key
      install!(c, %{@hook => [h(c, "scv_ok:2", deps)]})
      {:ok, _} = run(c)
      assert_received {:invoked, "scv_ok:2", _, _}
      {:ok, _} = run(c)
      refute_received {:invoked, _, _, _}

      # an entry past its own expiry is a miss (Cachex's own TTL is only a backstop)
      [h] = Dispatch.handlers(c.env, @hook)

      {:ok, key} =
        Cache.key(h, h.stable, %{"n" => 1}, %{env_id: c.env, hook: @hook})

      {:ok, {size, env, script, _exp, value}} = Cachex.get(:ket_hook_cache, key)
      Cachex.put(:ket_hook_cache, key, {size, env, script, 0, value})
      {:ok, _} = run(c)
      assert_received {:invoked, "scv_ok:2", _, _}

      # script_cache.clear drops the env's (or one script's) entries
      assert {:ok, %{cleared: 0}, _} =
               Clear.run(nil, %{script_id: Ket.ID.generate("scr")}, target: %{env_id: c.env})

      # the entries of both version keys
      assert {:ok, %{cleared: 2}, _} =
               Clear.run(nil, %{script_id: c.script_id}, target: %{env_id: c.env})

      {:ok, _} = run(c)
      assert_received {:invoked, "scv_ok:2", _, _}

      assert {:error, %{code: :invalid_input}} =
               Clear.run(nil, %{script_id: "nope"}, target: %{env_id: c.env})
    end

    test "errors and refused bridge calls are never cached; undefined is", c do
      for mode <- ["throw", "refused", "unavailable", "truncated", "caught"] do
        install!(c, %{@hook => [h(c, "scv_#{mode}:1", %{deps: []})]})
        {:ok, _} = run(c)
        {:ok, _} = run(c)
        assert_received {:invoked, _, _, _}
        assert_received {:invoked, _, _, _}
      end

      install!(c, %{@hook => [h(c, "scv_nil:1", %{deps: []})]})
      assert {:ok, %{results: []}} = run(c)
      assert {:ok, %{results: []}} = run(c)
      assert_received {:invoked, "scv_nil:1", _, _}
      refute_received {:invoked, _, _, _}
    end

    test "a result whose deps changed while the hook ran is not stored under the old values", c do
      install!(c, %{@hook => [h(c, "scv_flip:1", %{deps: ["user.flags.router"]})]})

      for _ <- 1..2 do
        serve(c, "a")
        {:ok, _} = run(c)
        assert_received {:invoked, "scv_flip:1", _, _}
      end
    end

    test "a canary target uses its own version's deps", c do
      stable_cached = h(c, "scv_ok:stable", %{deps: []})

      canary = %{
        deployment_id: "dpl_can",
        version_key: "scv_ok:can",
        scv_id: "scv_router",
        capabilities: []
      }

      # the canary dropped deps: never cached, and its bridge is not read-only
      install!(c, %{
        @hook => [
          Map.merge(stable_cached, %{
            canary: Map.put(canary, :cache, %{deps: nil}),
            canary_bp: 10_000
          })
        ]
      })

      for _ <- 1..2 do
        {:ok, _} = run(c)
        assert_received {:invoked, "scv_ok:can", _, false}
      end

      # the canary added deps the stable has not
      install!(c, %{
        @hook => [
          Map.merge(h(c, "scv_ok:stable2"), %{
            canary: Map.merge(canary, %{version_key: "scv_ok:can2", cache: %{deps: ["input.n"]}}),
            canary_bp: 10_000
          })
        ]
      })

      {:ok, _} = run(c)
      {:ok, _} = run(c)
      assert_received {:invoked, "scv_ok:can2", _, true}
      refute_received {:invoked, _, _, _}
    end

    test "user.kv, user.cohorts and hooked flags fingerprint what the hook reads", c do
      u = Ket.ID.derive_user(c.env, :app_user, "kv_1")
      ctx = %{"user" => %{"id" => u}}
      {:ok, fp} = Cache.fingerprint(["user.kv.tier"], ctx, c.env)
      {:ok, all} = Cache.fingerprint(["user.kv"], ctx, c.env)
      {:ok, _} = UserKV.set(%Actor{kind: :system, id: "system"}, c.env, u, "tier", "gold")
      refute Cache.fingerprint(["user.kv.tier"], ctx, c.env) == {:ok, fp}
      refute Cache.fingerprint(["user.kv"], ctx, c.env) == {:ok, all}
      # no usr_ id to read the KV of, or cohorts the ctx does not carry: bypass
      assert Cache.fingerprint(["user.kv.tier"], %{}, c.env) == :error
      assert Cache.fingerprint(["user.cohorts"], ctx, c.env) == :error

      assert {:ok, _} =
               Cache.fingerprint(["user.cohorts"], %{"user" => %{"cohorts" => []}}, c.env)

      # a flags.evaluate:<key> hook choosing the variant per user changes the fingerprint
      {:ok, _} = Store.update(c.env, "router", %{hook_enabled: true}, @sys)
      Snapshot.recheck()
      app = %{"user" => %{"appId" => "alice"}}
      to_b = fn _f, r, _ctx -> %{r | variant: "b"} end

      refute Cache.fingerprint(["user.flags.router"], app, c.env, to_b) ==
               Cache.fingerprint(["user.flags.router"], app, c.env)

      Ket.Shard.flush()
    end

    test "dry runs and cache: false bypass; handlers without deps are never cached", c do
      install!(c, %{@hook => [h(c, "scv_ok:1", %{deps: []})]})
      dry = %{"invocation" => %{"dryRun" => true}}

      for _ <- 1..2 do
        {:ok, _} = run(c, dry)
        assert_received {:invoked, "scv_ok:1", _, true}
      end

      for _ <- 1..2 do
        {:ok, _} = run(c, %{}, cache: false)
        assert_received {:invoked, "scv_ok:1", _, true}
      end

      assert %{bypass: 4} = Dispatch.stats(c.env)[@hook].cache

      install!(c, %{@hook => [h(c, "scv_ok:3")]})

      for _ <- 1..2 do
        {:ok, _} = run(c)
        assert_received {:invoked, "scv_ok:3", _, false}
      end
    end
  end

  defp serve(c, variant) do
    {:ok, _} = Store.update(c.env, "router", %{default_serve: %{"variant" => variant}}, @sys)
    Snapshot.recheck()
  end

  defp run(c, ctx \\ %{}, opts \\ []) do
    ctx = Map.merge(%{"user" => %{"id" => "usr_alice"}, "n" => 1}, ctx)

    Dispatch.run(
      c.env,
      @hook,
      fn -> ctx end,
      [trigger_id: "trg_#{System.unique_integer([:positive])}", user: "usr_alice"] ++ opts
    )
  end

  # one deployment per version key: a cold first call's p50 must not reject the next (03 §6.2 rule 6)
  defp h(c, key, extra \\ %{}) do
    Map.merge(
      %{
        script: "router",
        script_id: c.script_id,
        priority: 0,
        timeout_ms: 500,
        stable: %{
          deployment_id: "dpl_" <> key,
          version_key: key,
          scv_id: "scv_router",
          capabilities: []
        }
      },
      extra
    )
  end

  defp install!(c, hooks) do
    :ok =
      Dispatch.install(c.env, %{
        version: System.unique_integer([:positive, :monotonic]),
        project_id: c.prj,
        org_id: "org_t",
        hooks: hooks
      })
  end

  defp flush do
    receive do
      {:invoked, _, _, _} -> flush()
    after
      0 -> :ok
    end
  end
end
