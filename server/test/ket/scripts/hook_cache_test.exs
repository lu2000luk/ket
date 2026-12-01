defmodule Ket.Scripts.HookCacheTest do
  # The hook output cache (03 §6.4, R-27, roadmap #209): `deps` validation at manifest extraction, the dep
  # fingerprint, and dispatch through the real Runtime.invoke and bridge context against a stand-in workerd on a unix
  # socket (a handler's behaviour comes from its version key `scv_<mode>:<tag>`). The flag snapshot, the dispatcher
  # and the cache are node-global: not async.
  use Ket.RepoCase, async: false

  alias Ket.{Actor, Tenancy}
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
      reply(conn, mode, ctx)
    end

    defp reply(conn, "ok", ctx),
      do:
        json(conn, %{
          result: "model-" <> to_string(ctx["n"]),
          effects: [%{t: "ai.set_params", v: %{temperature: 0.2}}]
        })

    defp reply(conn, "nil", _ctx), do: json(conn, %{result: nil})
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
      for mode <- ["throw", "refused"] do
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
