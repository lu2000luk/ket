defmodule Ket.Insights.CacheExtraTest do
  # Result cache features beyond singleflight (02 §10.5, §10.8): abandoned statements are cancelled, stats and
  # telemetry, clearing an env on every node, the background refresh of slow insights, the 202 + polling path
  # (`Ket.Insights.Async`), and per-bucket incremental refresh of trends against real ClickHouse.
  use Ket.RepoCase, async: false

  alias Ket.{Actor, Error, Insights, Ops, Tenancy}
  alias Ket.Insights.{Async, Cache}
  alias Ket.Query.{Ctx, Result}
  alias Ket.QueryFixture, as: F
  alias Ket.Tenancy.ProjectGrant

  @now ~U[2026-04-10 12:00:00Z]
  @ast %{
    "kind" => "trends",
    "date_range" => %{"from" => "2026-03-01", "to" => "2026-03-05", "timezone" => "UTC"},
    "interval" => "day",
    "series" => [%{"event" => "view", "math" => "total"}]
  }

  setup do
    %{env: Ecto.UUID.generate()}
  end

  defp ok(_, _), do: {:ok, %Result{rows: [], meta: %{}}}

  describe "abandoned statements" do
    test "when every waiter is gone the statement is cancelled and stops", %{env: env} do
      test = self()

      fun = fn ->
        send(test, {:running, self()})
        Process.sleep(:infinity)
      end

      opts = %{ttl: 60_000, now: @now, env_id: env, on_abandon: fn -> send(test, :abandoned) end}
      caller = spawn(fn -> Cache.fetch("abandon-#{env}", fun, opts) end)
      assert_receive {:running, worker}
      ref = Process.monitor(worker)
      Process.exit(caller, :kill)

      assert_receive :abandoned, 2000
      assert_receive {:DOWN, ^ref, _, _, _}, 2000
    end

    test "a statement with a waiter left keeps running", %{env: env} do
      test = self()

      fun = fn ->
        send(test, {:running, self()})

        receive do
          :go -> {:ok, %Result{rows: [], meta: %{}}}
        end
      end

      opts = %{ttl: 60_000, now: @now, env_id: env, on_abandon: fn -> send(test, :abandoned) end}
      key = "keep-#{env}"
      first = spawn(fn -> Cache.fetch(key, fun, opts) end)
      assert_receive {:running, worker}
      second = Task.async(fn -> Cache.fetch(key, fun, opts) end)
      # the second caller is registered before it waits on the courier
      wait(fn -> length(Registry.lookup(Ket.Insights.Waiters, key)) == 2 end)
      Process.exit(first, :kill)
      refute_receive :abandoned, 500
      send(worker, :go)
      assert {:ok, _} = Task.await(second)
    end
  end

  defp wait(fun), do: if(fun.(), do: :ok, else: wait(fun))

  describe "stats, telemetry and clearing" do
    test "per-env counters and telemetry; clear drops only that env", %{env: env} do
      other = Ecto.UUID.generate()
      id = "stats-#{env}"
      :telemetry.attach(id, [:ket, :insights, :cache], &__MODULE__.forward/4, self())
      on_exit(fn -> :telemetry.detach(id) end)

      run = fn e -> Insights.run(@ast, env_id: e, now: @now, cache: true, executor: &ok/2) end
      {:ok, _} = run.(env)
      {:ok, _} = run.(env)
      {:ok, _} = run.(other)

      assert_receive {:cache, :miss, ^env}
      assert_receive {:cache, :hit, ^env}

      assert %{entries: 1, hits: 1, misses: 1, bytes: b} = Cache.stats(env)
      assert b > 0
      assert [%{node: n, entries: 1}] = Cache.cluster_stats(env)
      assert n == node()

      :ok = Cache.clear(env)
      :sys.get_state(Cache)
      assert Cache.stats(env).entries == 0
      assert Cache.stats(other).entries == 1
      assert {:ok, %{meta: %{cached: false}}} = run.(env)
    end
  end

  def forward(_event, _m, %{result: r, env_id: e}, pid), do: send(pid, {:cache, r, e})

  describe "background refresh" do
    test "a slow insight is remembered and re-run with refresh; untouched ones expire", %{
      env: env
    } do
      test = self()

      Cache.hot(env, :k, %{run: fn -> send(test, :refreshed) end, ms: 20_000, live: true})
      Cache.hot(env, :fast, %{run: fn -> send(test, :fast) end, ms: 10, live: true})
      assert Cache.stats(env).hot == 1

      # due once the live period passed
      :ets.update_element(
        :ket_insights_hot,
        {env, :k},
        {5, System.monotonic_time(:millisecond) - 61_000}
      )

      Cache.refresh_hot()
      assert_receive :refreshed
      refute_received :fast

      # just refreshed: not again
      Cache.refresh_hot()
      refute_receive :refreshed, 100

      :ets.update_element(
        :ket_insights_hot,
        {env, :k},
        {4, System.monotonic_time(:millisecond) - 86_400_001}
      )

      Cache.refresh_hot()
      assert Cache.stats(env).hot == 0
    end
  end

  describe "long queries (202 + polling)" do
    test "running, then done; another env or kind sees nothing; results stay readable", %{
      env: env
    } do
      test = self()

      fun = fn handle ->
        send(test, {:handle, handle, self()})
        receive do: (:go -> {:ok, %{n: 1}})
      end

      assert {:running, "qry_" <> _ = id} = Async.start(env, :insights, fun, 50)
      assert_receive {:handle, ^id, task}

      assert {:ok, %{status: "running", progress: %{elapsed_ms: _}}} =
               Async.get(id, env, :insights)

      assert {:error, %Error{code: :not_found}} = Async.get(id, Ecto.UUID.generate(), :insights)
      assert {:error, %Error{code: :not_found}} = Async.get(id, env, :sql)
      assert {:error, %Error{code: :not_found}} = Async.get("qry_nope", env, :insights)

      Phoenix.PubSub.subscribe(Ket.PubSub, "query:" <> id)
      send(task, :go)
      assert_receive {:query_done, ^id, :done}
      assert {:ok, %{status: "done", result: %{n: 1}}} = Async.get(id, env, :insights)
    end

    test "fast queries answer directly; errors are kept as failed", %{env: env} do
      assert {:ok, %{n: 2}} = Async.start(env, :sql, fn _ -> {:ok, %{n: 2}} end, 1000)

      fun = fn _ ->
        Process.sleep(100)
        {:error, Error.new(:query_timeout, "slow")}
      end

      {:running, id} = Async.start(env, :sql, fun, 0)
      Phoenix.PubSub.subscribe(Ket.PubSub, "query:" <> id)
      assert_receive {:query_done, ^id, :failed}, 2000

      assert {:ok, %{status: "failed", error: %{code: :query_timeout}}} = Async.get(id, env, :sql)
    end

    test "cancel stops the task and kills by the handle prefix", %{env: env} do
      test = self()

      {:running, id} =
        Async.start(env, :insights, fn _ -> Process.sleep(:infinity) end, 0,
          kill: fn prefix -> send(test, {:killed, prefix}) end,
          progress: fn _ -> %{read_rows: 7} end
        )

      assert {:ok, %{progress: %{read_rows: 7}}} = Async.get(id, env, :insights)
      assert {:ok, %{status: "cancelled"}} = Async.cancel(id, env, :insights)
      assert_receive {:killed, ^id}

      assert {:ok, %{status: "cancelled", error: %{code: :query_cancelled}}} =
               Async.get(id, env, :insights)

      assert {:error, %Error{code: :not_found}} =
               Async.cancel(id, Ecto.UUID.generate(), :insights)
    end

    test "through the Ops, with the plan's permissions and routes" do
      for {name, perm, http} <- [
            {"insights.query_result", "insights:read",
             {:get, "/api/v1/environments/:env_id/queries/:query_id"}},
            {"insights.query_cancel", "insights:read",
             {:delete, "/api/v1/environments/:env_id/queries/:query_id"}},
            {"sql.query_result", "sql:read",
             {:get, "/api/v1/environments/:env_id/sql/queries/:query_id"}},
            {"sql.query_cancel", "sql:read",
             {:delete, "/api/v1/environments/:env_id/sql/queries/:query_id"}},
            {"insights.cache_stats", "insights:read",
             {:get, "/api/v1/environments/:env_id/query_cache"}},
            {"insights.cache_clear", "insights:write",
             {:delete, "/api/v1/environments/:env_id/query_cache"}}
          ] do
        assert {:ok, op} = Ops.fetch(name)
        assert {op.permission, op.scope, op.http} == {perm, :environment, http}
      end
    end
  end

  describe "Ops" do
    setup do
      {:ok, org} = Tenancy.create_org(%{slug: "acme", name: "Acme"})
      {:ok, p} = Tenancy.create_project(%{org_id: org.id, slug: "app", name: "App"})

      {:ok, env} =
        Tenancy.create_environment(%{
          project_id: p.id,
          slug: "prod",
          name: "Prod",
          kind: :production
        })

      m = Repo.insert!(%Ket.Tenancy.Member{email: "m@b.c"})
      Repo.insert!(%ProjectGrant{project_id: p.id, member_id: m.id, role: "viewer"})
      %{op_env: env, viewer: %Actor{kind: :member, id: m.id, org_id: org.id, request_id: "r"}}
    end

    test "an async insights.query polls to its result; cache stats; clear needs write", c do
      {:ok, %{env_id: u}} = Ctx.new(env_id: c.op_env.id)
      test = self()

      exec = fn _, _ ->
        send(test, {:exec, self()})
        receive do: (:go -> {:ok, %Result{rows: [], meta: %{}}})
      end

      input = Map.merge(@ast, %{"env_id" => c.op_env.id, "async" => true, "wait_ms" => 0})

      assert {:ok, %{status: "running", query_id: id}} =
               Ops.run("insights.query", c.viewer, input, executor: exec)

      assert_receive {:exec, pid}

      assert {:ok, %{status: "running"}} =
               Ops.run("insights.query_result", c.viewer, %{env_id: c.op_env.id, query_id: id})

      Phoenix.PubSub.subscribe(Ket.PubSub, "query:" <> id)
      send(pid, :go)
      assert_receive {:query_done, ^id, :done}

      assert {:ok, %{status: "done", result: %{kind: "trends"}}} =
               Ops.run("insights.query_result", c.viewer, %{env_id: c.op_env.id, query_id: id})

      assert {:ok, %{nodes: [%{entries: 1}]}} =
               Ops.run("insights.cache_stats", c.viewer, %{env_id: c.op_env.id})

      assert {:error, %Error{code: :forbidden}} =
               Ops.run("insights.cache_clear", c.viewer, %{env_id: c.op_env.id})

      assert Cache.stats(u).entries == 1
    end
  end

  describe "incremental trends refresh (ClickHouse)" do
    setup do
      fx = F.setup_db()
      on_exit(fn -> F.drop(fx) end)
      %{fx: fx}
    end

    test "only buckets from now - 2 intervals are re-read; older ones come from the kept result",
         %{fx: fx} do
      env = F.env()
      t0 = DateTime.utc_now() |> DateTime.truncate(:second)
      day = fn n -> "#{Date.add(DateTime.to_date(t0), -n)} 10:00:00" end

      F.events(fx, [
        {"i1", 1, "view", day.(5), []},
        {"i2", 2, "view", day.(1), []}
      ])

      ast = %{
        "kind" => "trends",
        "date_range" => %{"from" => "-7d"},
        "interval" => "day",
        "series" => [%{"event" => "view", "math" => "total"}]
      }

      run = fn now ->
        Insights.run(ast,
          env_id: env,
          database: fx.db,
          canon_fn: fx.canon,
          conn: fx.r,
          now: now,
          cache: true,
          prefer: :raw
        )
      end

      {:ok, first} = run.(t0)
      assert total(first) == 2
      refute first.meta[:incremental]

      # late events: one in an old bucket (not re-read), one yesterday (re-read)
      F.events(fx, [{"i3", 3, "view", day.(5), []}, {"i4", 4, "view", day.(1), []}])

      # past the 30 s TTL bucket: a miss, answered incrementally
      {:ok, second} = run.(DateTime.add(t0, 31))
      assert total(second) == 3
      assert length(hd(second.series).data) == length(hd(first.series).data)

      # a refresh with no kept buckets reads everything
      Cache.clear(env)
      :sys.get_state(Cache)
      {:ok, full} = run.(DateTime.add(t0, 62))
      assert total(full) == 4
    end
  end

  defp total(r), do: r.series |> hd() |> Map.get(:total)
end
