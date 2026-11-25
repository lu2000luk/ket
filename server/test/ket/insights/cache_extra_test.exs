defmodule Ket.Insights.CacheExtraTest do
  # Result cache features beyond singleflight (02 §10.5, §10.8): abandoned statements are cancelled, stats and
  # telemetry, clearing an env on every node, the background refresh of slow insights, the 202 + polling path
  # (`Ket.Insights.Async`), and per-bucket incremental refresh of trends against real ClickHouse.
  use Ket.AnalyticsCase, repo: true

  alias Ket.{Actor, Error, Insights, Ops, Tenancy}
  alias Ket.Insights.{Async, Cache, Incremental}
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

  describe "background refresh reads" do
    test "the background re-run does not renew its entry's last read; a real read does", %{
      env: env
    } do
      test = self()

      exec = fn c, _ ->
        send(test, {:c, c})
        {:ok, %Result{rows: [], meta: %{}}}
      end

      run = fn mode -> Insights.run(@ast, env_id: env, now: @now, cache: mode, executor: exec) end
      {:ok, _} = run.(true)
      assert_received {:c, c}
      hk = Cache.hot_key(env, c)

      Cache.hot(env, hk, %{run: fn -> :ok end, ms: 20_000, live: false})
      old = System.monotonic_time(:millisecond) - 1000
      :ets.update_element(:ket_insights_hot, {env, hk}, {4, old})
      last_read = fn -> :ets.lookup_element(:ket_insights_hot, {env, hk}, 4) end

      {:ok, _} = run.(:background)
      assert last_read.() == old

      {:ok, _} = run.(true)
      assert last_read.() > old
    end
  end

  describe "clock bucket" do
    test "a day-TTL relative range turns over at local midnight, not UTC midnight", %{env: env} do
      ast = %{
        "kind" => "trends",
        "date_range" => %{"from" => "-60d", "to" => "-30d", "timezone" => "Pacific/Auckland"},
        "interval" => "day",
        "series" => [%{"event" => "view", "math" => "total"}]
      }

      # Auckland has whole-hour offsets; skips the ClickHouse probe this stubbed run has no server for
      :persistent_term.put({Insights, :whole_hour, "Pacific/Auckland"}, true)

      cached? = fn now ->
        {:ok, r} = Insights.run(ast, env_id: env, now: now, cache: true, executor: &ok/2)
        r.meta.cached
      end

      # Auckland is UTC+12 in June: local midnight is 12:00 UTC, inside one UTC day
      refute cached?.(~U[2026-06-10 11:00:00Z])
      assert cached?.(~U[2026-06-10 11:30:00Z])
      refute cached?.(~U[2026-06-10 12:30:00Z])
    end
  end

  describe "background refresh keys" do
    test "an epoch or config bump replaces the hot entry instead of adding one", %{env: env} do
      test = self()
      c = %{sql: "SELECT 1", params: %{"now" => 1, "p" => 2}}
      before = Cache.key(env, c, %{config_version: 1})
      hk = Cache.hot_key(env, c)
      Cache.hot(env, hk, %{run: fn -> send(test, :old) end, ms: 20_000, live: true})

      send(Cache, {:bump, env})
      :sys.get_state(Cache)
      refute Cache.key(env, c, %{config_version: 1}) == before
      assert Cache.hot_key(env, %{c | params: %{c.params | "now" => 9}}) == hk

      # a read after the bump touches the same entry and swaps in its newer run
      Cache.hot(env, hk, %{run: fn -> send(test, :new) end, ms: 20_000, live: true})
      assert Cache.stats(env).hot == 1

      :ets.update_element(
        :ket_insights_hot,
        {env, hk},
        {5, System.monotonic_time(:millisecond) - 61_000}
      )

      Cache.refresh_hot()
      assert_receive :new
      refute_received :old
    end
  end

  describe "incremental kept buckets" do
    test "an incremental run does not push back the daily full run", %{env: env} do
      test = self()
      t0 = ~U[2026-04-10 00:00:00Z]
      s0 = DateTime.to_unix(t0)
      key = "inc-#{env}"

      full = fn ->
        send(test, :full)
        rows = for d <- [3, 1, 0], do: [0, "", s0 - d * 86_400, 1]
        {:ok, %Result{rows: rows, meta: %{}}}
      end

      tail = fn b ->
        send(test, :tail)
        {:ok, {%Result{rows: [[0, "", b, 1]], meta: %{}}, s0 - 3 * 86_400}}
      end

      at = fn h -> DateTime.add(t0, h * 3600) end
      assert {:ok, _} = Incremental.run(key, full, tail, "day", at.(0), env)
      assert_received :full
      assert {:ok, _} = Incremental.run(key, full, tail, "day", at.(23), env)
      assert_received :tail
      # 25 h after the full run (2 h after the incremental one): a full re-read
      assert {:ok, _} = Incremental.run(key, full, tail, "day", at.(25), env)
      assert_received :full
      refute_received :tail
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

    test "finished handles do not count toward the running cap", %{env: env} do
      test = self()

      fun = fn _ ->
        send(test, {:task, self()})
        receive do: (:go -> {:ok, %{n: 1}})
      end

      for _ <- 1..201 do
        {:running, id} = Async.start(env, :sql, fun, 0)
        assert_receive {:task, pid}
        Phoenix.PubSub.subscribe(Ket.PubSub, "query:" <> id)
        send(pid, :go)
        assert_receive {:query_done, ^id, :done}, 2000
      end

      assert {:ok, %{n: 2}} = Async.start(env, :sql, fn _ -> {:ok, %{n: 2}} end, 1000)
    end

    test "a task killed by an exit signal is marked failed, not running forever", %{env: env} do
      test = self()

      {:running, id} =
        Async.start(
          env,
          :sql,
          fn _ ->
            send(test, {:task, self()})
            Process.sleep(:infinity)
          end,
          0
        )

      assert_receive {:task, pid}
      ref = Process.monitor(pid)
      Process.exit(pid, :boom)
      assert_receive {:DOWN, ^ref, _, _, _}

      Async.sweep_dead()
      assert {:ok, %{status: "failed", error: %{code: :internal}}} = Async.get(id, env, :sql)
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

  describe "incremental trends refresh: ranges it must not apply to (ClickHouse)" do
    setup do
      fx = F.setup_db()
      on_exit(fn -> F.drop(fx) end)
      %{fx: fx}
    end

    defp day(t0, n), do: "#{Date.add(DateTime.to_date(t0), -n)} 10:00:00"

    # runs `ast` at t0 and 31 s later (a miss past the TTL bucket), with `late` events written in between
    defp twice(fx, ast, late) do
      env = F.env()
      t0 = DateTime.utc_now() |> DateTime.truncate(:second)
      F.events(fx, [{"i1", 1, "view", day(t0, 10), []}, {"i2", 1, "view", day(t0, 1), []}])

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

      {:ok, _} = run.(t0)
      if late != [], do: F.events(fx, for({id, n} <- late, do: {id, 2, "view", day(t0, n), []}))
      {:ok, second} = run.(DateTime.add(t0, 31))
      second
    end

    test "cumulative unique users count a returning actor once", %{fx: fx} do
      second =
        twice(
          fx,
          %{
            "kind" => "trends",
            "date_range" => %{"from" => "-30d"},
            "interval" => "day",
            "series" => [%{"event" => "view", "math" => "unique_users"}],
            "trends" => %{"display" => "cumulative"}
          },
          []
        )

      assert second.series |> hd() |> Map.get(:data) |> List.last() |> Map.get(:value) == 1
    end

    test "a range starting inside its first bucket (-30d by week) is re-read in full", %{fx: fx} do
      # a start on a Monday would be a whole week
      n = if Date.day_of_week(Date.add(Date.utc_today(), -30)) == 1, do: 31, else: 30

      second =
        twice(
          fx,
          %{
            "kind" => "trends",
            "date_range" => %{"from" => "-#{n}d"},
            "interval" => "week",
            "series" => [%{"event" => "view", "math" => "total"}]
          },
          [{"i3", 25}]
        )

      # the late event is in an old (kept) week: only a full read sees it
      assert total(second) == 3
    end
  end
end
