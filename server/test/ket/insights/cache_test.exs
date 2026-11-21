defmodule Ket.Insights.CacheTest do
  # The result cache and singleflight (02 §10.8) without ClickHouse: compile-only keys, and `Insights.run` with a
  # stub executor that counts statements and blocks until the test releases it.
  use ExUnit.Case, async: false

  alias Ket.{Error, Insights, Query}
  alias Ket.Insights.Cache
  alias Ket.Query.Result

  @now ~U[2026-04-10 12:00:00Z]
  @courier :ket_insights_results_courier

  @ast %{
    "kind" => "trends",
    "date_range" => %{"from" => "2026-03-01", "to" => "2026-03-05", "timezone" => "UTC"},
    "interval" => "day",
    "series" => [%{"event" => "view", "math" => "total"}]
  }

  setup do
    %{env: Ecto.UUID.generate()}
  end

  defp key(ast, env, ctx \\ [], opts \\ []) do
    {:ok, [c | _]} = Query.compile(ast, Keyword.merge([env_id: env, now: @now], ctx))
    Cache.key(env, c, opts)
  end

  defp prep(range) do
    ast = Map.put(@ast, "date_range", Map.put(range, "timezone", "UTC"))
    {:ok, _, prep, _} = Query.prepare(ast, env_id: Ecto.UUID.generate(), now: @now)
    prep
  end

  # every statement reports to the test, then waits for `:go` (or `{:go, fun}`) from it
  defp stub(test) do
    fn _compiled, _opts ->
      send(test, {:started, self()})

      receive do
        :go -> {:ok, %Result{rows: [], meta: %{query_ms: 1}}}
        {:go, fun} -> fun.()
      end
    end
  end

  defp run(env, opts), do: Insights.run(@ast, [env_id: env, now: @now, cache: true] ++ opts)

  # spins on the courier's state until one key has `n` callers waiting
  defp wait_waiters(n) do
    {_, tasks} = :sys.get_state(@courier)

    if Enum.any?(tasks, fn {_, {_, waiting}} -> length(waiting) == n end),
      do: :ok,
      else: wait_waiters(n)
  end

  # n callers of one query: the first one's statement runs, the rest wait on it
  defp concurrent(env, n) do
    test = self()
    tasks = for _ <- 1..n, do: Task.async(fn -> run(env, executor: stub(test)) end)
    assert_receive {:started, leader}
    wait_waiters(n)
    {tasks, leader}
  end

  describe "key" do
    test "equal ASTs share a key: JSON key order and spelled-out defaults do not matter", %{
      env: env
    } do
      a =
        Jason.decode!(
          ~s({"kind":"trends","interval":"day","series":[{"event":"view","math":"total"}],
          "date_range":{"from":"2026-03-01","to":"2026-03-05","timezone":"UTC"}})
        )

      b =
        Jason.decode!(
          ~s({"date_range":{"timezone":"UTC","to":"2026-03-05","from":"2026-03-01"},
          "series":[{"math":"total","event":"view"}],"exclude_bots":true,"kind":"trends","interval":"day"})
        )

      assert key(a, env) == key(b, env)
      # an absolute range does not depend on the clock
      assert key(a, env) == key(a, env, now: DateTime.add(@now, 3600))
    end

    test "env, timezone, range, sampling, config_version and the clock bucket split keys", %{
      env: env
    } do
      base = key(@ast, env)
      tz = put_in(@ast, ["date_range", "timezone"], "Europe/Rome")
      range = put_in(@ast, ["date_range", "to"], "2026-03-06")

      for other <- [
            key(@ast, Ecto.UUID.generate()),
            key(tz, env),
            key(range, env),
            key(Map.put(@ast, "sampling", 0.1), env),
            key(@ast, env, [], config_version: 1),
            key(@ast, env, [], now_bucket: 1)
          ],
          do: refute(other == base)
    end

    test "a merge moves the env's overrides_epoch once, after the dictionary lag", %{env: env} do
      before = key(@ast, env)
      Phoenix.PubSub.broadcast(Ket.PubSub, Cache.topic(), {:overrides_changed, env})
      Phoenix.PubSub.broadcast(Ket.PubSub, Cache.topic(), {:overrides_changed, env})
      assert %{^env => :again} = :sys.get_state(Cache)
      assert key(@ast, env) == before

      # the scheduled bump, now; `:again` schedules one more for the change that came in meanwhile
      send(Cache, {:bump, env})
      assert %{^env => :pending} = :sys.get_state(Cache)
      assert Cache.epoch(env) == 1
      refute key(@ast, env) == before
    end
  end

  describe "ttl" do
    test "by where the range ends, seen at the query clock" do
      assert Cache.ttl(prep(%{"from" => "-1d"}), @now) == 30_000
      assert Cache.ttl(prep(%{"from" => "-3d", "to" => "2026-04-10T10:00:00Z"}), @now) == 300_000

      assert Cache.ttl(prep(%{"from" => "-9d", "to" => "2026-04-08T11:00:00Z"}), @now) ==
               86_400_000

      # a local date ends up to 12 h after UTC midnight (UTC-12)
      assert Cache.ttl(prep(%{"from" => "2026-04-01", "to" => "2026-04-09"}), @now) == 30_000
      assert Cache.ttl(prep(%{"from" => "2026-04-01", "to" => "2026-04-08"}), @now) == 300_000
      assert Cache.ttl(prep(%{"from" => "2026-03-01", "to" => "2026-03-05"}), @now) == 86_400_000
    end

    test "a relative range keys on the clock, an absolute one does not" do
      assert Cache.relative?(prep(%{"from" => "-1d"}))
      assert Cache.relative?(prep(%{"from" => "2026-04-01", "to" => "-1d"}))
      refute Cache.relative?(prep(%{"from" => "2026-04-01", "to" => "2026-04-08"}))
    end
  end

  describe "singleflight" do
    test "identical concurrent queries run one statement; waiters hold no slot", %{env: env} do
      {tasks, leader} = concurrent(env, 5)
      assert Registry.count_match(Ket.Insights.Slots, {:env, env}, :_) == 1

      send(leader, :go)
      rs = for t <- tasks, {:ok, r} = Task.await(t), do: r
      refute_received {:started, _}

      assert length(rs) == 5
      assert Enum.all?(rs, &(&1.meta.computed_at == @now))
      assert rs |> Enum.map(& &1.meta.cached) |> Enum.frequencies() == %{false => 1, true => 4}

      # a later load is a hit: the stub would block, and nothing starts
      assert {:ok, %{meta: %{cached: true}}} = run(env, executor: stub(self()))
      refute_received {:started, _}
    end

    test "an error reaches every waiter and is not stored", %{env: env} do
      {tasks, leader} = concurrent(env, 3)
      send(leader, {:go, fn -> {:error, Error.new(:query_timeout, "slow")} end})

      for t <- tasks, do: assert({:error, %Error{code: :query_timeout}} = Task.await(t))

      test = self()
      t = Task.async(fn -> run(env, executor: stub(test)) end)
      assert_receive {:started, again}
      send(again, :go)
      assert {:ok, %{meta: %{cached: false}}} = Task.await(t)
    end

    test "a crashed statement fails its waiters instead of hanging them", %{env: env} do
      {tasks, leader} = concurrent(env, 3)
      send(leader, {:go, fn -> exit(:boom) end})
      for t <- tasks, do: assert({:error, %Error{code: :internal}} = Task.await(t))

      {tasks, leader} = concurrent(env, 2)
      send(leader, {:go, fn -> raise "boom" end})
      for t <- tasks, do: assert({:error, %Error{code: :internal}} = Task.await(t))
    end

    test "envs never share entries", %{env: env} do
      ok = fn _, _ -> {:ok, %Result{rows: [], meta: %{}}} end

      assert {:ok, %{meta: %{cached: false}}} = run(env, executor: ok)
      assert {:ok, %{meta: %{cached: false}}} = run(Ecto.UUID.generate(), executor: ok)
      assert {:ok, %{meta: %{cached: true}}} = run(env, executor: ok)
    end

    test "refresh skips the read and stores the new result", %{env: env} do
      ok = fn _, _ -> {:ok, %Result{rows: [], meta: %{}}} end
      {:ok, _} = run(env, executor: ok)
      later = DateTime.add(@now, 1)

      {:ok, r} = Insights.run(@ast, env_id: env, now: later, cache: :refresh, executor: ok)
      assert r.meta.cached == false
      assert {:ok, %{meta: %{cached: true, computed_at: ^later}}} = run(env, executor: ok)
    end

    test "without `cache` every call runs its statement", %{env: env} do
      ok = fn _, _ -> {:ok, %Result{rows: [], meta: %{}}} end
      opts = [env_id: env, now: @now, executor: ok]
      assert {:ok, %{meta: %{cached: false}}} = Insights.run(@ast, opts)
      assert {:ok, %{meta: %{cached: false}}} = Insights.run(@ast, opts)
    end
  end

  test "the memory bound drops the least recently written entries until under the limit" do
    row = String.duplicate("x", 10_000)

    for i <- 1..10 do
      {:ok, _} =
        Cache.fetch(
          "prune-#{i}-#{System.unique_integer()}",
          fn -> {:ok, %Result{rows: [[row]], meta: %{}}} end,
          ttl: 60_000,
          now: @now
        )
    end

    :ok = Cache.prune(30_000)

    sizes =
      :ets.select(:ket_insights_results, [{{:entry, :_, {:"$1", :_, :_}, :_, :_}, [], [:"$1"]}])

    assert sizes != [] and Enum.sum(sizes) <= 30_000
  end
end
