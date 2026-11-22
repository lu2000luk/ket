defmodule Ket.Connectors.RedisTest do
  # The redis connector against an Elixir RESP fake (03 §12.2): allowlists, reply shapes, auth, pools, busy,
  # idle and drain, the circuit breaker. Node-global app env, Oban and pools: not async.
  use Ket.RepoCase, async: false

  alias Ket.{Connectors, Ops}
  alias Ket.Connectors.{Pool, Redis}
  alias Ket.Test.{ConnectorsFixture, FakeRedis}

  setup do
    c = ConnectorsFixture.tenancy()
    on_exit(ConnectorsFixture.allow_hosts())
    opts = Ket.Jobs.options(false, Ket.Application.jobs())
    start_supervised!({Oban, Keyword.put(opts, :testing, :manual)})
    redis = FakeRedis.start(password: "pw", notify: self())
    on_exit(fn -> FakeRedis.stop(redis) end)

    {:ok, _} =
      Ops.run("connectors.create", c.admin, %{project_id: c.project, name: "cache", kind: "redis"})

    Map.put(c, :redis, redis)
  end

  defp configure(c, params \\ %{}) do
    Ops.run(
      "connectors.configure",
      c.admin,
      Map.merge(
        %{
          env_id: c.env,
          id: "cache",
          settings: %{"host" => "127.0.0.1", "port" => c.redis.port},
          credentials: %{"password" => "pw"},
          mode: "read_write"
        },
        params
      )
    )
  end

  defp q(c, op, args, opts \\ []),
    do:
      Connectors.query(
        %{org_id: c.org, project_id: c.project, env_id: c.env},
        "cache",
        op,
        %{"args" => args},
        opts
      )

  defp w(c, op, args), do: q(c, op, args, access: :write)

  test "helpers shape their replies", c do
    {:ok, _} = configure(c)

    assert {:ok, "OK"} = w(c, "set", ["a", "1"])
    assert {:ok, nil} = w(c, "set", ["a", "2", %{"nx" => true, "pxMs" => 1000}])
    assert {:ok, "1"} = q(c, "get", ["a"])
    assert {:ok, ["1", nil]} = q(c, "mget", [["a", "nope"]])
    assert {:ok, 2} = w(c, "hset", ["h", %{"plan" => "pro", "seats" => 5}])
    assert {:ok, %{"plan" => "pro", "seats" => "5"}} = q(c, "hgetall", ["h"])
    assert {:ok, %{}} = q(c, "hgetall", ["missing"])
    assert {:ok, 2} = w(c, "sadd", ["s", "x", "y"])
    assert {:ok, true} = q(c, "sismember", ["s", "x"])
    assert {:ok, false} = q(c, "sismember", ["s", "z"])
    assert {:ok, 1} = w(c, "zadd", ["z", 10, "m"])
    assert {:ok, 10.0} = q(c, "zscore", ["z", "m"])
    assert {:ok, nil} = q(c, "zscore", ["z", "n"])
    assert {:ok, 8} = w(c, "incrby", ["n", 8])
    assert {:ok, true} = w(c, "expire", ["n", 60])
    assert {:ok, 60} = q(c, "ttl", ["n"])
    assert {:ok, %{"cursor" => "0", "keys" => keys}} = q(c, "scan", ["0", %{"count" => 100}])
    assert Enum.sort(keys) == ~w(a h n s z)
    assert {:ok, 3} = w(c, "rpush", ["l", "1", "2", "3"])
    assert {:ok, ["1", "2"]} = q(c, "lrange", ["l", 0, 1])

    # raw command and pipeline (a Redis error inside a pipeline is an item, not a failure)
    assert {:ok, "1"} = q(c, "command", [["GET", "a"]])

    assert {:ok, ["1", "pro", %{"error" => "ERR unknown command 'ZRANGEBYSCORE'"}]} =
             q(c, "pipeline", [
               [["GET", "a"], ["HGET", "h", "plan"], ["ZRANGEBYSCORE", "z", "0", "1"]]
             ])
  end

  test "allowlists: write needs write access, dangerous commands are never sent", c do
    {:ok, _} = configure(c)

    assert {:error, %{code: :forbidden, message: "redis SET needs write access"}} =
             q(c, "set", ["a", "1"])

    for cmd <- [["FLUSHALL"], ["CONFIG", "GET", "*"], ["EVAL", "return 1", "0"], ["KEYS", "*"]] do
      assert {:error, %{code: :forbidden}} = w(c, "command", [cmd])
    end

    assert {:error, %{code: :forbidden}} =
             w(c, "pipeline", [[["GET", "a"], ["FLUSHDB"]]])

    assert {:error, %{code: :invalid_input}} = q(c, "scan", ["0", %{"count" => 5000}])
    assert {:error, %{code: :invalid_input}} = q(c, "command", [["SCAN", "0", "COUNT", "x"]])

    # Redis uses the last COUNT
    assert {:error, %{code: :invalid_input}} =
             q(c, "command", [["SCAN", "0", "COUNT", "10", "COUNT", "100000000"]])

    assert {:error, %{code: :invalid_input}} = q(c, "nope", ["a"])
    assert {:error, %{code: :invalid_input}} = q(c, "get", [%{"no" => "map"}])

    sent = c.redis |> FakeRedis.commands() |> Enum.map(&hd/1)
    refute Enum.any?(sent, &(&1 in ~w(FLUSHALL FLUSHDB CONFIG EVAL KEYS SET SCAN)))
    assert Redis.allowlist().read |> Enum.member?("HGETALL")
  end

  test "collection reads above max_rows fail before the reply is fetched", c do
    {:ok, _} = configure(c)
    assert {:ok, 5} = w(c, "rpush", ["l", "1", "2", "3", "4", "5"])
    assert {:ok, 3} = w(c, "sadd", ["s", "a", "b", "c"])
    assert {:ok, 3} = w(c, "hset", ["h", %{"a" => 1, "b" => 2, "c" => 3}])

    assert {:ok, ["1", "2", "3", "4", "5"]} = q(c, "lrange", ["l", 0, -1], max_rows: 5)
    assert {:ok, ["1", "2", "3", "4", "5"]} = q(c, "lrange", ["l", 0, 100], max_rows: 5)
    assert {:ok, ["4", "5"]} = q(c, "lrange", ["l", 3, 4], max_rows: 2)

    assert {:error, %{code: :connector_error, message: "LRANGE has 5 elements" <> _}} =
             q(c, "lrange", ["l", 0, -1], max_rows: 4)

    assert {:error, %{code: :connector_error}} = q(c, "smembers", ["s"], max_rows: 2)
    assert {:error, %{code: :connector_error}} = q(c, "hgetall", ["h"], max_rows: 2)
    assert {:ok, %{"a" => "1"}} = q(c, "hgetall", ["h"], max_rows: 3)

    assert {:error, %{code: :connector_error}} =
             q(c, "pipeline", [[["GET", "a"], ["LRANGE", "l", "0", "-1"]]], max_rows: 4)

    sent = c.redis |> FakeRedis.commands() |> Enum.map(&hd/1)
    refute "SMEMBERS" in sent
  end

  test "a pool that stopped after lookup is gone, not a failed call", c do
    {:ok, e} = configure(c)
    {:ok, cnn} = Connectors.get(%{project_id: c.project}, "cache")
    assert {:ok, _} = q(c, "get", ["a"])
    entry = Pool.lookup({cnn.id, c.env, e.version})
    ref = Process.monitor(entry.pid)
    send(entry.pid, :drain)
    assert_receive {:DOWN, ^ref, :process, _, :normal}, 5_000

    assert {:error, :gone} = Pool.run(entry, 10, fn _ -> flunk("ran on a stopped pool") end)
    assert {:ok, _} = q(c, "get", ["a"])
    assert Connectors.breaker(cnn.id, c.env) == "closed"
  end

  test "a read_only config never writes, whatever the caller asks", c do
    {:ok, _} = configure(c, %{mode: "read_only"})

    assert {:error, %{code: :forbidden, details: %{reason: "read_only"}}} =
             w(c, "set", ["a", "1"])

    assert {:ok, nil} = q(c, "get", ["a"])
  end

  test "connectors.test: PING with the stored credentials", c do
    {:ok, _} = configure(c)

    assert {:ok, %{ok: true, status: "ok", error: nil}} =
             Ops.run("connectors.test", c.admin, %{env_id: c.env, id: "cache"})

    {:ok, _} = configure(c, %{credentials: %{"password" => "wrong"}})

    assert {:ok, %{ok: false, status: "failing", error: "WRONGPASS" <> _}} =
             Ops.run("connectors.test", c.admin, %{env_id: c.env, id: "cache"})

    assert {:ok, %{environments: [%{status: "failing", last_error: "WRONGPASS" <> _}]}} =
             Ops.run("connectors.get", c.admin, %{project_id: c.project, id: "cache"})
  end

  test "max_concurrency: a call above it fails at once with connector_busy", c do
    {:ok, _} = configure(c, %{max_concurrency: 1, pool_size: 1})
    me = self()
    task = Task.async(fn -> send(me, {:result, q(c, "get", ["__block__"])}) end)
    assert_receive {:fake_redis_blocked, _}, 5_000

    assert {:error, %{code: :rate_limited, details: %{reason: "connector_busy"}}} =
             q(c, "get", ["a"])

    FakeRedis.release(c.redis)
    assert_receive {:result, {:ok, "released"}}, 5_000
    Task.await(task)
    assert {:ok, nil} = q(c, "get", ["a"])
  end

  test "pools are per config version, drain on change and stop when idle", c do
    {:ok, e1} = configure(c)
    {:ok, cnn} = Connectors.get(%{project_id: c.project}, "cache")
    assert {:ok, _} = q(c, "get", ["a"])
    old = Registry.lookup(Ket.Connectors.Registry, {cnn.id, c.env, e1.version})
    assert [{pid, _}] = old
    ref = Process.monitor(pid)

    {:ok, e2} = configure(c, %{pool_size: 2})
    assert_receive {:DOWN, ^ref, :process, ^pid, :normal}, 5_000
    assert {:ok, _} = q(c, "get", ["a"])
    assert [{pid2, _}] = Registry.lookup(Ket.Connectors.Registry, {cnn.id, c.env, e2.version})
    assert Enum.any?(Pool.list(), &(&1.key == {cnn.id, c.env, e2.version}))

    restore = Application.get_env(:ket, Ket.Connectors)
    Application.put_env(:ket, Ket.Connectors, Keyword.put(restore, :idle_ms, 0))
    on_exit(fn -> Application.put_env(:ket, Ket.Connectors, restore) end)
    ref2 = Process.monitor(pid2)
    send(pid2, :idle)
    assert_receive {:DOWN, ^ref2, :process, ^pid2, :normal}, 5_000
  end

  test "circuit breaker: 5 connection failures open it, mark failing and send connector.failing",
       c do
    {:ok, l} = :gen_tcp.listen(0, ip: {127, 0, 0, 1})
    {:ok, dead} = :inet.port(l)
    :gen_tcp.close(l)
    {:ok, _} = configure(c, %{settings: %{"host" => "127.0.0.1", "port" => dead}})

    for _ <- 1..5,
        do:
          assert(
            {:error, %{code: :connector_error, details: %{reason: "connect"}}} =
              q(c, "get", ["a"])
          )

    assert {:error, %{code: :unavailable, details: %{reason: "circuit_open"}}} =
             q(c, "get", ["a"])

    assert {:ok, %{environments: [%{status: "failing", breaker: "open"}]}} =
             Ops.run("connectors.get", c.admin, %{project_id: c.project, id: "cache"})

    assert [%{args: %{"type" => "connector.failing", "object" => %{"name" => "cache"}}}] =
             Repo.all(from j in Oban.Job, where: j.worker == "Ket.Webhooks.Dispatch")

    # a working config closes it again
    {:ok, _} = configure(c)
    assert {:ok, nil} = q(c, "get", ["a"])
  end
end
