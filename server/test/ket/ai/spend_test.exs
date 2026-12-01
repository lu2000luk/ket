defmodule Ket.AI.SpendTest do
  # Spend counters (04 §10.1, R-12): exact in every window unit, minute to year, calendar-aligned in the project
  # timezone; per scope; cross-node deltas; the ClickHouse base after a restart (15-minute rollup + raw tail) and
  # the anti-entropy repair; pruning; the ai_spend.* Ops. The counters and the Spend process are node-global.
  use Ket.AnalyticsCase, repo: true

  alias Ket.{Actor, Ops, Tenancy}
  alias Ket.AI.{Observe, Spend, Window}
  alias Ket.AI.Observe.Writer
  alias Ket.QueryFixture, as: F
  alias Ket.Tenancy.Membership

  setup_all do
    fx = F.setup_db()
    on_exit(fn -> F.drop(fx) end)
    %{fx: fx}
  end

  setup %{fx: fx} do
    {:ok, conn} = Ch.start_link(F.conn() ++ [database: fx.db])
    previous = Application.get_env(:ket, Ket.AI.Spend)
    Application.put_env(:ket, Ket.AI.Spend, conn: conn)

    on_exit(fn ->
      if previous,
        do: Application.put_env(:ket, Ket.AI.Spend, previous),
        else: Application.delete_env(:ket, Ket.AI.Spend)
    end)

    if Process.whereis(Spend) == nil, do: start_supervised!(Spend)
    start_supervised!({Writer, conn: conn, read_conn: conn, flush_ms: 3_600_000})

    {:ok, org} = Tenancy.create_org(%{slug: "acme", name: "Acme"})

    {:ok, prj} =
      Tenancy.create_project(%{org_id: org.id, slug: "app", name: "App", timezone: "Europe/Rome"})

    {:ok, env} =
      Tenancy.create_environment(%{
        project_id: prj.id,
        slug: "dev",
        name: "D",
        kind: :development
      })

    owner = Repo.insert!(%Ket.Tenancy.Member{email: "o@b.c"})
    Repo.insert!(%Membership{org_id: org.id, member_id: owner.id, role: "owner"})

    %{
      conn: conn,
      env: env.id,
      org: org.id,
      actor: %Actor{kind: :member, id: owner.id, org_id: org.id, request_id: "r1"}
    }
  end

  defp u(iso), do: iso |> DateTime.from_iso8601() |> elem(1) |> DateTime.to_unix()
  defp key, do: Ket.ID.generate("key")
  defp usr(n), do: Ket.ID.encode("usr", <<n::128>>)

  defp at(c, scope, id, s), do: Spend.current(c.env, scope, id, at: s)
  defp req(c, scope, id, unit, s), do: at(c, scope, id, s)[unit].requests

  test "every window unit is exact and calendar-aligned in the project timezone", c do
    # a clock pinned at 1970: the 1 s prune keeps every window of this test
    :ok = Spend.reset(now: 0)
    k = key()

    # Rome: 2026-03-29 23:59:59 CEST (Sunday) vs 2026-03-30 00:00:00 (Monday): new day and ISO week
    a = u("2026-03-29T21:59:59Z")
    b = u("2026-03-29T22:00:00Z")

    # 2026-12-31 23:59:59 CET vs 2027-01-01 00:00:00: new day, month and year (and the minute/hour on the clock)
    y1 = u("2026-12-31T22:59:59Z")
    y2 = u("2026-12-31T23:00:00Z")

    for {s, n} <- [{a, 1}, {b, 2}, {y1, 4}, {y2, 8}],
        _ <- 1..n,
        do: Spend.add(c.env, %{key: k, user: usr(1)}, s * 1000, 10, 100)

    assert %{minute: m, hour: h, day: d, week: w, month: mo, year: y} = at(c, :env, nil, a)

    assert {m.requests, h.requests, d.requests, w.requests, mo.requests, y.requests} ==
             {1, 1, 1, 1, 3, 7}

    assert d.tokens == 10 and d.cost_micros == 100

    b_view = at(c, :env, nil, b)
    assert Enum.map(Window.units(), &b_view[&1].requests) == [2, 2, 2, 2, 3, 7]

    y1_view = at(c, :key, k, y1)
    # 2026-12-31 is a Thursday; the week of Monday 2026-12-28 holds both y1 and y2
    assert Enum.map(Window.units(), &y1_view[&1].requests) == [4, 4, 4, 12, 4, 7]

    y2_view = at(c, :user, usr(1), y2)
    assert Enum.map(Window.units(), &y2_view[&1].requests) == [8, 8, 8, 12, 8, 8]
    assert y2_view.year.tokens == 80 and y2_view.year.cost_micros == 800

    assert req(c, :env, nil, :hour, y1) == 4 and req(c, :env, nil, :hour, y2) == 8
    # other scopes are untouched
    assert req(c, :key, key(), :year, y2) == 0
    assert req(c, :user, usr(2), :year, y2) == 0
  end

  test "deltas go to the other nodes once; their deltas add to the remote column; old windows are pruned",
       c do
    now = u("2026-11-22T10:30:00Z")
    :ok = Spend.reset(now: now, boot: now - 7200)
    Phoenix.PubSub.subscribe(Ket.PubSub, "ai_spend")
    k = key()

    Spend.add(c.env, %{key: k}, now * 1000, 5, 50)
    :ok = Spend.tick()
    # the 1 s timer may have sent part of it first: merge what arrived
    deltas = drain(%{})
    env_day = {c.env, :env, "", :day, Window.start(:day, now, "Europe/Rome")}
    assert deltas[env_day] == {1, 5, 50}
    assert map_size(deltas) == 12

    :ok = Spend.tick()
    assert drain(%{}) == %{}

    Spend.add(c.env, %{key: k}, now * 1000, 1, 1)
    :ok = Spend.tick()
    assert drain(%{})[env_day] == {1, 1, 1}

    send(Process.whereis(Spend), {:ai_spend, :other@node, [{env_day, 3, 30, 300}]})
    :ok = Spend.tick()
    assert at(c, :env, nil, now).day == %{requests: 5, tokens: 36, cost_micros: 351}
    # our own broadcast is not applied twice
    send(Process.whereis(Spend), {:ai_spend, node(), [{env_day, 100, 0, 0}]})
    :ok = Spend.tick()
    assert at(c, :env, nil, now).day.requests == 5

    # a day window three days back is neither current nor previous: dropped; the previous day is kept
    old = now - 3 * 86_400
    prev = now - 86_400
    Spend.add(c.env, %{}, old * 1000, 1, 1)
    Spend.add(c.env, %{}, prev * 1000, 1, 1)
    :ok = Spend.tick()
    assert req(c, :env, nil, :day, old) == 0
    assert req(c, :env, nil, :day, prev) == 1

    # a node with no cached window starts for the env (after a restart, or only remote deltas) prunes in the env's
    # timezone too: in UTC the previous Rome day (from 2026-11-20 23:00 UTC) would look two days old
    :ok = Spend.reset(now: now, boot: now)
    prev_day = {c.env, :env, "", :day, Window.start(:day, prev, "Europe/Rome")}
    send(Process.whereis(Spend), {:ai_spend, :other@node, [{prev_day, 1, 0, 0}]})
    :ok = Spend.tick()
    assert Spend.value(prev_day).requests == 1
  end

  defp drain(acc) do
    receive do
      {:ai_spend, from, deltas} ->
        assert from == node()

        deltas
        |> Enum.reduce(acc, fn {k, r, t, c}, acc ->
          Map.update(acc, k, {r, t, c}, fn {r0, t0, c0} -> {r0 + r, t0 + t, c0 + c} end)
        end)
        |> drain()
    after
      100 -> acc
    end
  end

  defp record(c, ts_ms, extra) do
    Observe.record(
      Map.merge(
        %{
          request_id: Ket.ID.generate("air"),
          ts_ms: ts_ms,
          env_id: c.env,
          org_id: c.org,
          key_id: extra[:key_id],
          key_kind: :sk,
          provider_id: Ket.ID.generate("prv"),
          upstream_model: "m",
          status: :ok,
          http_status: 200,
          usage: %{
            input: 10,
            output: 5,
            cache_read: 2,
            cache_write_5m: 1,
            cache_write_1h: 0,
            upstream_cost_micros: 40
          }
        },
        extra
      )
    )
  end

  test "after a restart the base comes from ClickHouse: exact in every unit and scope", c do
    # second :30 of a minute: the 1 s and 20 s offsets stay in the current minute window (hd(local) below), and the
    # anti-entropy row at now - 5 in the current day
    now = div(System.os_time(:second), 60) * 60 - 30
    :ok = Spend.reset(now: now, boot: now - 30 * 86_400)
    k1 = key()
    k2 = key()

    # spread over the current and previous windows: seconds ago (raw tail and minute windows), minutes, hours
    # (15-minute rollup) and days
    offsets = [1, 20, 70, 400, 1_000, 3_700, 7_300, 40_000, 90_000, 200_000, 800_000, 2_000_000]

    for {off, i} <- Enum.with_index(offsets) do
      record(c, (now - off) * 1000 - 7, %{
        key_id: if(rem(i, 2) == 0, do: k1, else: k2),
        app_user_id: "user-#{rem(i, 3)}"
      })
    end

    :ok = Writer.flush()
    u0 = Ket.ID.derive_user(c.env, :app_user, "user-0")
    scopes = [{:env, nil}, {:key, k1}, {:key, k2}, {:user, u0}]
    tz = "Europe/Rome"

    windows = fn ->
      for {scope, id} <- scopes,
          unit <- Window.units(),
          start <- [Window.start(unit, now, tz)],
          s <- [start, Window.prev(unit, start, tz)] do
        Spend.value({c.env, scope, if(scope == :env, do: "", else: id), unit, s})
      end
    end

    local = windows.()
    assert hd(local).requests > 0

    # the node restarts: nothing local, everything before boot is the base
    :ok = Spend.reset(now: now, boot: now)
    assert Spend.current(c.env, :env, nil, at: now, wait: true).year.requests > 0
    assert windows.() == local

    # anti-entropy: rows another node wrote (never counted here) raise the remote column
    record_elsewhere = fn ->
      row = %{
        env_id: c.env,
        ts: DateTime.from_unix!(now - 5),
        request_id: Ket.ID.generate("air"),
        conversation_id: "",
        message_id: "",
        user_id: nil,
        app_user_id: "",
        key_id: k1,
        key_kind: "sk",
        provider_slug: "p",
        provider_id: Ket.ID.generate("prv"),
        model: "m",
        alias: "",
        alias_id: nil,
        upstream_model: "m",
        route_reason: "direct",
        status: "ok",
        http_status: 200,
        error: "",
        stream: false,
        input: 100,
        output: 0,
        cache_read: 0,
        cache_write_5m: 0,
        cache_write_1h: 0,
        reasoning: 0,
        cost_micros: 1_000,
        upstream_cost_micros: nil,
        usage_estimated: false,
        latency_ms: 1,
        ttft_ms: 0,
        upstream_ms: 0,
        overhead_us: 0,
        retention_days: 30,
        api_type: "openai",
        ingress_format: "oa_chat",
        egress_format: "oa_chat",
        translated: false,
        attempts: 1,
        abort_action: "",
        finish_reason: "",
        client: "",
        trace_id: "",
        properties: %{},
        log_level: "metadata",
        log_level_source: "env",
        body_key: ""
      }

      Writer.push(row, nil)
      :ok = Writer.flush()
    end

    before = Spend.current(c.env, :key, k1, at: now).day
    record_elsewhere.()
    :ok = Spend.tick(anti_entropy: true)
    after_ = Spend.current(c.env, :key, k1, at: now).day
    assert after_.requests == before.requests + 1
    assert after_.tokens == before.tokens + 100
    assert after_.cost_micros == before.cost_micros + 1_000
    # a second pass changes nothing
    :ok = Spend.tick(anti_entropy: true)
    assert Spend.current(c.env, :key, k1, at: now).day == after_
  end

  test "ai_spend.current and ai_spend.query", c do
    now = System.os_time(:second)
    :ok = Spend.reset(boot: now - 86_400)
    k = key()
    for _ <- 1..3, do: record(c, now * 1000 - 1_000, %{key_id: k, app_user_id: "ana"})
    record(c, now * 1000 - 1_000, %{key_id: key()})
    :ok = Writer.flush()

    assert {:ok, out} = Ops.run("ai_spend.current", c.actor, %{"env_id" => c.env})
    assert out.scope == "env" and out.timezone == "Europe/Rome"
    assert out.windows.day.requests == 4
    assert out.windows.day.tokens == 4 * 18 and out.windows.day.cost_micros == 160

    assert {:ok, out} =
             Ops.run("ai_spend.current", c.actor, %{"env_id" => c.env, "key_id" => k})

    assert out.windows.year.requests == 3

    user = Ket.ID.derive_user(c.env, :app_user, "ana")

    assert {:ok, out} =
             Ops.run("ai_spend.current", c.actor, %{"env_id" => c.env, "user_id" => user})

    assert out.windows.minute.requests in [0, 3] and out.windows.month.requests == 3

    assert {:error, %{code: :invalid_input}} =
             Ops.run("ai_spend.current", c.actor, %{
               "env_id" => c.env,
               "user_id" => user,
               "key_id" => k
             })

    o = [conn: c.conn]

    assert {:ok, %{period: "day", timezone: "Europe/Rome", rows: [row]}} =
             Ops.run("ai_spend.query", c.actor, %{"env_id" => c.env}, o)

    assert row.requests == 4 and row.cost_micros == 160 and row.group == nil
    assert DateTime.to_unix(row.window_start) == Window.start(:day, now - 1, "Europe/Rome")

    assert {:ok, %{rows: rows}} =
             Ops.run(
               "ai_spend.query",
               c.actor,
               %{"env_id" => c.env, "period" => "minute", "group_by" => "key"},
               o
             )

    assert rows |> Enum.filter(&(&1.group == k)) |> Enum.map(& &1.requests) |> Enum.sum() == 3
    assert Enum.sum(Enum.map(rows, & &1.requests)) == 4

    for p <- ~w(hour week month year) do
      assert {:ok, %{rows: rows}} =
               Ops.run(
                 "ai_spend.query",
                 c.actor,
                 %{"env_id" => c.env, "period" => p, "group_by" => "user"},
                 o
               )

      assert Enum.sum(Enum.map(rows, & &1.requests)) == 4
      assert Enum.any?(rows, &(&1.group == user and &1.requests == 3))
    end

    assert {:error, %{code: :invalid_input}} =
             Ops.run(
               "ai_spend.query",
               c.actor,
               %{"env_id" => c.env, "period" => "minute", "from" => "2026-01-01T00:00:00Z"},
               o
             )
  end
end
