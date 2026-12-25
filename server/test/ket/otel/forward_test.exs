defmodule Ket.Otel.ForwardTest do
  # #402 (21 §5.2): collector forwarding from the OTLP receiver through a real WAL to a fake collector: delivery,
  # batching, an outage inside and past max_lag, forward_only, loops, and the forward_rules.* Ops. The log, the
  # group, the app env and the collector are node-global: not async.
  use Ket.RepoCase, async: false

  import Plug.Conn
  import Plug.Test

  alias Ket.Events.PropertyDefinition
  alias Ket.Ingest.{RateLimit, Rows}
  alias Ket.Ingest.WAL.{Disk, Group, Log}
  alias Ket.Integrations.Integration
  alias Ket.Integrations.Kinds.Otlp
  alias Ket.{Keys, Ops}
  alias Ket.Otel.{Forward, Series}
  alias Ket.Otel.Forward.{Item, Rule, Stats, Worker}
  alias Ket.Test.ConnectorsFixture

  @moduletag :tmp_dir
  @moduletag :capture_log

  defmodule Collector do
    @moduledoc false
    import Plug.Conn
    def init(o), do: o

    def call(conn, _) do
      {:ok, body, conn} = read_body(conn, length: 20_000_000)

      body =
        if get_req_header(conn, "content-encoding") == ["gzip"],
          do: :zlib.gunzip(body),
          else: body

      signal = conn.request_path |> Path.basename() |> String.to_existing_atom()
      {pid, status} = Agent.get(:fwd_collector, & &1)

      if status == 200 do
        send(pid, {:got, signal, Jason.decode!(body), Map.new(conn.req_headers)})
      else
        send(pid, {:refused, signal})
      end

      # `{status, retry_after}`
      case status do
        {s, after_s} -> conn |> put_resp_header("retry-after", after_s) |> send_resp(s, "")
        s -> send_resp(conn, s, "")
      end
    end
  end

  setup %{tmp_dir: dir} do
    c = ConnectorsFixture.tenancy()
    test = self()

    start_supervised!(%{
      id: :collector_state,
      start: {Agent, :start_link, [fn -> {test, 200} end, [name: :fwd_collector]]}
    })

    bandit =
      start_supervised!({Bandit, plug: Collector, port: 0, ip: :loopback, startup_log: false})

    {:ok, {_ip, port}} = ThousandIsland.listener_info(bandit)

    ingest = Application.get_env(:ket, :ingest)
    Application.put_env(:ket, Otlp, allow_hosts: ["127.0.0.1"])
    Application.put_env(:ket, :ingest, Keyword.put(ingest, :wal, Disk))

    on_exit(fn ->
      Application.delete_env(:ket, Otlp)
      Application.put_env(:ket, :ingest, ingest)
    end)

    log = [dir: dir, disk_free: fn _ -> nil end, consumers: [:otel_forward]]

    start_supervised!(
      Supervisor.child_spec({Log, log ++ [budgeted: [otel_forward: 1_000_000_000]]},
        restart: :temporary
      )
    )

    :ets.delete_all_objects(RateLimit.table())
    if Process.whereis(Series), do: Series.reset(), else: start_supervised!(Series)
    {:ok, sk, _} = Keys.issue(%{kind: :sk, org_id: c.org, env_id: c.env, name: "sk"})
    start_supervised!({Agent, fn -> 0 end}) |> then(&:persistent_term.put(__MODULE__, &1))

    c = Map.merge(c, %{sk: sk, endpoint: "http://127.0.0.1:#{port}/otlp"})
    Map.put(c, :dest, install(c, "collector"))
  end

  defp install(c, name) do
    {:ok, created} =
      Ops.run("integrations.create", c.admin, %{
        org_id: c.org,
        project_id: c.project,
        kind: "otlp",
        name: name,
        config: %{"endpoint" => c.endpoint, "protocol" => "http/json"},
        credentials: %{"headers" => %{"Authorization" => "Bearer t"}}
      })

    created.id
  end

  # the group as the edge role starts it, with a clock the test moves
  defp forwarding(opts \\ []) do
    clock = :persistent_term.get(__MODULE__)

    {:otel_forward, spec, _cap} =
      Forward.consumer(
        Keyword.take(opts, [:forward_max_lag_s, :forward_max_lag_bytes]),
        check_ms: :infinity,
        now: fn -> System.os_time(:millisecond) + Agent.get(clock, & &1) end,
        worker: [poll_ms: 10, report_ms: 3_600_000, backoff_ms: 20, max_wait_ms: 100]
      )

    start_supervised!(spec)
    Group.check(Forward)
  end

  defp advance(s), do: Agent.update(:persistent_term.get(__MODULE__), &(&1 + s * 1000))
  defp collector(status), do: Agent.update(:fwd_collector, fn {pid, _} -> {pid, status} end)

  defp run(c, op, input, actor \\ nil),
    do: Ops.run("forward_rules." <> op, actor || c.admin, Map.put(input, "env_id", c.env))

  defp rule!(c, d \\ %{}) do
    d =
      Map.merge(
        %{"destination" => "collector", "name" => "all", "batch" => %{"max_delay_ms" => 0}},
        d
      )

    {:ok, r} = run(c, "create", d)
    if Process.whereis(Forward), do: Group.check(Forward)
    r
  end

  defp post(c, signal, body, headers \\ []) do
    conn =
      Enum.reduce(
        [{"content-type", "application/json"}, {"authorization", "Bearer " <> c.sk} | headers],
        conn(:post, "/otlp/v1/#{signal}", Jason.encode!(body)),
        fn {k, v}, conn -> put_req_header(conn, k, v) end
      )

    conn = KetWeb.PathDispatch.call(conn, KetWeb.PathDispatch.init([]))
    assert conn.status == 200, conn.resp_body
    conn
  end

  defp spans(names, attrs \\ %{}) do
    now = System.os_time(:nanosecond)

    list =
      for {n, i} <- Enum.with_index(names) do
        %{
          "traceId" => Base.encode16(:crypto.hash(:md5, n), case: :lower),
          "spanId" => String.pad_leading("#{i + 1}", 16, "0"),
          "name" => n,
          "kind" => 2,
          "startTimeUnixNano" => Integer.to_string(now),
          "endTimeUnixNano" => Integer.to_string(now + 1_000_000),
          "attributes" => Item.kv(attrs)
        }
      end

    %{
      "resourceSpans" => [
        %{
          "resource" => %{"attributes" => Item.kv(%{"service.name" => "shop"})},
          "scopeSpans" => [%{"scope" => %{"name" => "lib"}, "spans" => list}]
        }
      ]
    }
  end

  # the names of delivered spans, until `n` arrived
  defp names(n, acc \\ []) do
    if length(acc) >= n do
      Enum.sort(acc)
    else
      assert_receive {:got, :traces, body, _}, 5_000
      names(n, acc ++ span_names(body))
    end
  end

  defp span_names(body),
    do:
      for(
        r <- body["resourceSpans"],
        s <- r["scopeSpans"],
        span <- s["spans"],
        do: span["name"]
      )

  # the counts once `matched` items are done: the collector answers before the worker has counted
  defp stats(c, id, matched, tries \\ 100) do
    for {_, %{pid: pid}} <- Group.status(Forward).members, do: :ok = Worker.report(pid)
    {:ok, s} = run(c, "stats", %{"id" => id, "window" => "1h"})

    if s.matched >= matched or tries == 0 do
      s
    else
      Process.sleep(20)
      stats(c, id, matched, tries - 1)
    end
  end

  defp watch_drops do
    test = self()
    handler = "fwd-#{System.unique_integer()}"

    :telemetry.attach_many(
      handler,
      [[:ket, :otel, :forward, :dropped], [:ket, :otel, :forward, :looped]],
      fn event, m, meta, _ -> send(test, {List.last(event), m.items, meta}) end,
      nil
    )

    on_exit(fn -> :telemetry.detach(handler) end)
  end

  # an actor with everything the Ops need but pii:read
  defp no_pii(c) do
    scopes = ["integrations:read", "integrations:write", "analytics:read"]

    {:ok, token, _} =
      Keys.issue(%{kind: :sk, org_id: c.org, env_id: c.env, name: "ops", scopes: scopes})

    {:ok, actor} = Keys.authenticate(token)
    actor
  end

  defp logged(c) do
    {:ok, records, :eof} = Log.read_range(:start, :end, 10_000, :infinity, c.env)
    Enum.flat_map(records, &elem(&1, 2))
  end

  test "received telemetry reaches the destination through its rules, and is stored too", c do
    r =
      rule!(c, %{
        "filter" => ~s(name != "health"),
        "attributes" => [%{"op" => "drop", "keys" => ["secret.*"]}]
      })

    forwarding()
    post(c, :traces, spans(["cart", "health", "pay"], %{"secret.a" => "x", "n" => 7}))

    assert_receive {:got, :traces, body, headers}, 5_000
    assert Enum.sort(span_names(body)) == ["cart", "pay"]
    [%{"scopeSpans" => [%{"spans" => [span | _]}]}] = body["resourceSpans"]
    assert span["attributes"] == [%{"key" => "n", "value" => %{"intValue" => "7"}}]
    assert headers["authorization"] == "Bearer t"
    assert headers["x-ket-forwarded"] == c.env

    # stored as always: the batchers' entries are the plain ones
    assert [:otel_spans, :otel_spans, :otel_spans] = c |> logged() |> Enum.map(&Rows.table/1)

    assert %{matched: 2, sent: 2, sampled_out: 0, dropped: 0, points: [%{sent: 2}]} =
             stats(c, r.id, 2)

    assert Group.check(Forward).members |> Map.values() |> Enum.all?(&(&1.lag_bytes >= 0))
  end

  test "a destination without rules, or without an enabled one, receives nothing", c do
    rule!(c, %{"enabled" => false})
    forwarding()
    assert Group.check(Forward).members == %{}
    post(c, :traces, spans(["cart"]))
    refute_receive {:got, _, _, _}, 150
    assert [{:otel_span, columns}] = logged(c)
    refute is_map_key(columns, :fwd)
  end

  test "batches keep to max_items, and max_delay_ms sends what is left", c do
    rule!(c, %{"batch" => %{"max_items" => 4, "max_delay_ms" => 300}})
    forwarding()
    post(c, :traces, spans(for(i <- 1..10, do: "s#{i}")))

    sizes =
      for _ <- 1..3 do
        assert_receive {:got, :traces, body, _}, 5_000
        length(span_names(body))
      end

    assert sizes == [4, 4, 2]
  end

  test "a batch stops before max_bytes", c do
    rule!(c, %{"batch" => %{"max_bytes" => 3_000, "max_delay_ms" => 0}})
    forwarding()

    post(
      c,
      :traces,
      spans(for(i <- 1..6, do: "s#{i}"), %{"blob" => String.duplicate("x", 1_000)})
    )

    assert_receive {:got, :traces, body, _}, 5_000
    assert length(span_names(body)) <= 2
    assert length(names(6, span_names(body))) == 6
  end

  test "an outage within max_lag loses nothing, also over a restart of the node", c do
    r = rule!(c)
    forwarding()
    collector(503)

    for i <- 1..5, do: post(c, :traces, spans(["a#{i}", "b#{i}"]))
    assert_receive {:refused, :traces}, 5_000
    # the head's age is sampled once a second
    advance(1)
    Group.check(Forward)
    advance(600)
    post(c, :traces, spans(["late"]))
    assert %{members: m} = Group.check(Forward)
    assert [%{lag_ms: lag}] = Map.values(m)
    assert lag >= 600_000

    # the restart: a new group and worker go on from the stored cursor
    stop_supervised!({Ket.Ingest.WAL.Group, :otel_forward})
    forwarding()
    refute_received {:got, _, _, _}

    collector(200)
    want = for(i <- 1..5, l <- ["a", "b"], do: "#{l}#{i}") ++ ["late"]
    assert Enum.uniq(names(11)) == Enum.sort(want)

    assert %{dropped: 0} = stats(c, r.id, 11)
    refute Repo.get!(Integration, c.dest).status == :degraded
  end

  test "past max_lag what waited is dropped and counted, and the install is degraded", c do
    r = rule!(c)
    watch_drops()
    forwarding()
    collector(503)
    post(c, :traces, spans(["a", "b", "c"]))
    assert_receive {:refused, :traces}, 5_000
    advance(1)
    Group.check(Forward)
    advance(901)
    Group.check(Forward)
    assert_receive {:dropped, 3, %{signal: "traces", reason: "lag"}}, 5_000

    # what comes after goes through
    collector(200)
    post(c, :traces, spans(["new"]))
    assert names(1) == ["new"]

    assert %{sent: 1, dropped: 3, matched: 4, dropped_by: %{lag: 3}} = stats(c, r.id, 4)

    assert %{status: :degraded, last_error: "forwarding fell behind: 3 items were dropped"} =
             Repo.get!(Integration, c.dest)

    {:ok, %{last_error: "the destination is unavailable" <> _}} = run(c, "get", %{"id" => r.id})

    # its health is in the environment's own telemetry, which is not forwarded
    own = for {kind, %{service_name: "ket"} = i} <- logged(c), do: {kind, i[:name], i[:body]}

    assert Enum.any?(
             own,
             &match?({:otel_log, _, "forward to collector: it fell behind" <> _}, &1)
           )

    assert Enum.any?(own, &match?({:otel_metric, "ket.forward.dropped", _}, &1))
    refute_receive {:got, _, _, _}, 100
  end

  test "a refused batch is dropped and counted, not retried", c do
    r = rule!(c)
    forwarding()
    collector(400)
    post(c, :traces, spans(["a", "b"]))
    assert_receive {:refused, :traces}, 5_000
    refute_receive {:refused, :traces}, 150
    assert %{sent: 0, dropped: 2, dropped_by: %{rejected: 2}} = stats(c, r.id, 2)
  end

  test "forward_only stores nothing and still forwards", c do
    settings = fn store ->
      Ops.run("otel_settings.update", c.admin, %{"env_id" => c.env, "store" => store})
    end

    assert {:error, %{code: :conflict}} = settings.("forward_only")
    r = rule!(c)
    assert {:ok, %{store: "forward_only"}} = settings.("forward_only")
    forwarding()
    post(c, :traces, spans(["cart", "pay"]))
    assert names(2) == ["cart", "pay"]

    entries = logged(c)
    assert [{:otel_forward, {:otel_span, _}}, {:otel_forward, {:otel_span, _}}] = entries
    assert Enum.map(entries, &Rows.table/1) == [nil, nil]

    # the last rule out cannot go while nothing is stored
    assert {:error, %{code: :conflict}} = run(c, "update", %{"id" => r.id, "enabled" => false})
    assert {:error, %{code: :conflict}} = run(c, "delete", %{"id" => r.id})
    assert {:ok, %{store: "all"}} = settings.("all")
    assert {:ok, _} = run(c, "delete", %{"id" => r.id})
  end

  test "telemetry that already went through this environment is stored, not sent on", c do
    rule!(c)
    forwarding()
    other = Ket.ID.generate("env")
    post(c, :traces, spans(["back"]), [{"x-ket-forwarded", "#{other},#{c.env}"}])
    refute_receive {:got, _, _, _}, 150
    assert [{:otel_span, _}] = logged(c)

    post(c, :traces, spans(["on"]), [{"x-ket-forwarded", other}])
    assert_receive {:got, :traces, _, %{"x-ket-forwarded" => via}}, 5_000
    assert via == "#{c.env},#{other}"
  end

  test "items that came different ways are sent apart, each with its own hops", c do
    rule!(c, %{"batch" => %{"max_delay_ms" => 300}})
    forwarding()
    [a, b] = for _ <- 1..2, do: Ket.ID.generate("env")
    post(c, :traces, spans(["own"]))
    post(c, :traces, spans(["via a"]), [{"x-ket-forwarded", a}])
    post(c, :traces, spans(["via b"]), [{"x-ket-forwarded", "#{b},#{a}"}])

    got =
      for _ <- 1..3, into: %{} do
        assert_receive {:got, :traces, body, %{"x-ket-forwarded" => via}}, 5_000
        {via, span_names(body)}
      end

    assert got == %{
             c.env => ["own"],
             "#{c.env},#{a}" => ["via a"],
             "#{c.env},#{b},#{a}" => ["via b"]
           }
  end

  test "a Retry-After longer than the longest pause is honoured, for the whole signal", c do
    r = rule!(c)
    forwarding()
    collector({429, "1"})
    start = System.monotonic_time(:millisecond)
    post(c, :traces, spans(["a"]))
    assert_receive {:refused, :traces}, 5_000
    collector(200)
    post(c, :traces, spans(["b"]), [{"x-ket-forwarded", Ket.ID.generate("env")}])
    assert_receive {:got, :traces, first, _}, 5_000
    # max_wait_ms is 100 here: neither batch comes before the second is over
    assert System.monotonic_time(:millisecond) - start >= 1_000
    assert_receive {:got, :traces, second, _}, 5_000
    refute_received {:refused, _}
    assert Enum.sort(span_names(first) ++ span_names(second)) == ["a", "b"]
    assert %{sent: 2, dropped: 0} = stats(c, r.id, 2)
  end

  test "forward_only counts what no forwarder takes: a loop, a signal without a rule", c do
    rule!(c, %{"signals" => ["traces"]})
    watch_drops()
    back = [{"x-ket-forwarded", c.env}]

    # stored: a loop loses nothing
    post(c, :traces, spans(["stored"]), back)
    assert_received {:looped, 1, %{signal: "traces"}}
    refute_received {:dropped, _, _}

    {:ok, s} =
      Ops.run("otel_settings.update", c.admin, %{"env_id" => c.env, "store" => "forward_only"})

    assert s.lost_signals == ["logs", "metrics"]
    assert ["received logs are neither" <> _, "received metrics are neither" <> _] = s.warnings

    post(c, :traces, spans(["a", "b"]), back)
    assert_received {:dropped, 2, %{signal: "traces", reason: "loop"}}

    log = %{"timeUnixNano" => "#{System.os_time(:nanosecond)}", "body" => %{"stringValue" => "x"}}
    post(c, :logs, %{"resourceLogs" => [%{"scopeLogs" => [%{"logRecords" => [log]}]}]})
    assert_received {:dropped, 1, %{signal: "logs", reason: "unmatched"}}

    assert {:ok, %{warnings: []}} =
             Ops.run("otel_settings.update", c.admin, %{"env_id" => c.env, "store" => "all"})
  end

  test "counts are kept forward_stats_days", c do
    r = rule!(c)
    boot = Application.get_env(:ket, :boot, [])
    on_exit(fn -> Application.put_env(:ket, :boot, boot) end)
    now = DateTime.utc_now()
    old = DateTime.add(now, -10, :day)
    matched = fn -> Stats.read(r.id, "30d", now).matched end

    Application.put_env(:ket, :boot, Keyword.put(boot, :forward_stats_days, 30))
    :ok = Stats.add(%{{r.id, "sent"} => 5}, old)
    :ok = Stats.add(%{{r.id, "sent"} => 1}, now)
    assert matched.() == 6

    Application.put_env(:ket, :boot, Keyword.delete(boot, :forward_stats_days))
    :ok = Stats.add(%{{r.id, "sent"} => 1}, now)
    assert matched.() == 2
  end

  test "pulled telemetry goes on when a rule asks for it", c do
    rule!(c, %{"include_pulled" => true})
    forwarding()
    post(c, :traces, spans(["pushed"]))
    assert names(1) == ["pushed"]
    [{:otel_span, columns} | _] = logged(c)

    pulled =
      Map.merge(Map.delete(columns, :fwd), %{
        name: "pulled",
        source: "import:tempo",
        integration_id: <<9::128>>
      })

    :ok = Forward.pulled(c.env, [{:otel_span, pulled}])
    assert names(1) == ["pulled"]
  end

  describe "the Ops" do
    test "rules keep an order per destination", c do
      install(c, "second")
      [a, b] = for n <- ["a", "b"], do: rule!(c, %{"name" => n})
      first = rule!(c, %{"name" => "first", "position" => 0})
      other = rule!(c, %{"name" => "other", "destination" => "second"})
      assert {first.position, other.position} == {0, 0}

      list = fn input ->
        {:ok, %{rules: rules}} = run(c, "list", input)
        Enum.map(rules, &{&1.name, &1.position})
      end

      assert list.(%{"destination" => c.dest}) == [{"first", 0}, {"a", 1}, {"b", 2}]
      assert length(list.(%{})) == 4

      ids = [b.id, first.id, a.id]
      {:ok, %{rules: rules}} = run(c, "reorder", %{"destination" => "collector", "ids" => ids})
      assert Enum.map(rules, & &1.name) == ["b", "first", "a"]

      assert {:error, %{code: :invalid_input}} =
               run(c, "reorder", %{"destination" => "collector", "ids" => [a.id]})

      {:ok, _} = run(c, "delete", %{"id" => b.id})
      assert list.(%{"destination" => c.dest}) == [{"first", 0}, {"a", 1}]
      assert {:error, %{code: :not_found}} = run(c, "get", %{"id" => b.id})
    end

    test "create and update validate the rule, the destination and the limits", c do
      assert {:error, %{code: :invalid_input, details: %{field: "destination"}}} =
               run(c, "create", %{"destination" => "nope", "name" => "x"})

      assert {:error, %{code: :invalid_input, details: %{field: "filter"}}} =
               run(c, "create", %{"destination" => "collector", "name" => "x", "filter" => "a b"})

      {:ok, _} =
        Ops.run("otel_settings.update", c.admin, %{
          "env_id" => c.env,
          "max_forward_rules" => 2,
          "max_forward_destinations" => 1
        })

      install(c, "second")
      r = rule!(c, %{"filter" => ~s(service == "shop")})
      rule!(c, %{"name" => "two"})

      assert {:error, %{code: :conflict, message: "this destination has 2" <> _}} =
               run(c, "create", %{"destination" => "collector", "name" => "x"})

      assert {:error, %{code: :conflict, message: "this environment forwards to 1" <> _}} =
               run(c, "create", %{"destination" => "second", "name" => "x"})

      {:ok, u} = run(c, "update", %{"id" => r.id, "filter" => nil, "name" => "renamed"})
      assert {u.name, u.filter, u.batch["max_delay_ms"]} == {"renamed", nil, 0}
      assert u.destination == %{id: c.dest, name: "collector", kind: "otlp", status: "on"}
    end

    test "raw needs pii:read", c do
      actor = no_pii(c)
      raw = %{"destination" => "collector", "name" => "raw", "pii" => %{"mode" => "raw"}}

      forbidden = {:error, :forbidden, %{permission: "pii:read"}}
      code = fn {:error, e} -> {:error, e.code, e.details} end

      assert code.(run(c, "create", raw, actor)) == forbidden
      r = rule!(c, %{"pii" => %{"mode" => "raw"}})
      assert Repo.get!(Rule, r.id).pii == %{"mode" => "raw"}

      # neither may it widen one, but it may stop one
      assert code.(run(c, "update", %{"id" => r.id, "sample_pct" => 100}, actor)) == forbidden
      assert {:ok, _} = run(c, "update", %{"id" => r.id, "enabled" => false}, actor)
    end

    test "without pii:read nothing in front of a raw rule may let more through to it", c do
      actor = no_pii(c)

      front =
        rule!(c, %{
          "name" => "front",
          "signals" => ["traces", "logs"],
          "filter" => ~s(service == "shop")
        })

      raw = rule!(c, %{"name" => "raw", "pii" => %{"mode" => "raw"}})
      last = rule!(c, %{"name" => "last"})

      order = fn rules, who ->
        input = %{"destination" => "collector", "ids" => Enum.map(rules, & &1.id)}
        run(c, "reorder", input, who)
      end

      for change <- [%{"enabled" => false}, %{"filter" => "false"}, %{"signals" => ["logs"]}] do
        assert {:error, %{code: :forbidden, details: %{permission: "pii:read"}}} =
                 run(c, "update", Map.put(change, "id", front.id), actor)
      end

      assert {:error, %{code: :forbidden}} = run(c, "delete", %{"id" => front.id}, actor)
      assert {:error, %{code: :forbidden}} = order.([raw, front, last], actor)

      # what reaches the raw rule stays the same or shrinks
      assert {:ok, _} = run(c, "update", %{"id" => front.id, "sample_pct" => 5}, actor)
      assert {:ok, _} = order.([front, last, raw], actor)
      assert {:ok, _} = order.([front, raw, last], c.admin)
      assert {:ok, _} = run(c, "delete", %{"id" => last.id}, actor)
      assert {:ok, _} = run(c, "delete", %{"id" => front.id})
    end
  end

  test "the preview equals the pipeline on the same items", c do
    d = %{
      "signals" => ["traces"],
      "filter" => ~s(name != "health"),
      "sample_pct" => 50,
      "pii" => %{"mode" => "raw"},
      "attributes" => [%{"op" => "rename", "from" => "contact", "to" => "mail"}],
      "batch" => %{"max_delay_ms" => 0}
    }

    body = spans(["health" | for(i <- 1..40, do: "s#{i}")], %{"contact" => "ada@example.com"})

    {:ok, p} =
      run(c, "preview", %{
        "destination" => "collector",
        "rule" => d,
        "sample" => %{"otlp" => body}
      })

    assert {p.unmatched, p.matched, p.rejected, p.estimate} == {1, 40, 0, nil}
    assert p.sent + p.sampled_out == 40
    assert p.sent in 5..35

    rule!(c, Map.put(d, "name", "half"))
    forwarding()
    post(c, :traces, body)

    got =
      Stream.repeatedly(fn ->
        receive do
          {:got, :traces, b, _} -> b
        after
          1_000 -> nil
        end
      end)
      |> Enum.take_while(& &1)

    sent =
      for b <- got, r <- b["resourceSpans"], s <- r["scopeSpans"], span <- s["spans"], do: span

    previewed =
      for %{after: %{} = a} = i <- p.items, do: {i.name, Item.kv(a["attributes"])}

    assert Enum.sort(previewed) == Enum.sort(for s <- sent, do: {s["name"], s["attributes"]})

    assert {_, [%{"key" => "mail", "value" => %{"stringValue" => "ada@example.com"}}]} =
             hd(previewed)

    assert Enum.frequencies_by(p.items, & &1.dropped_by) ==
             %{"filter" => 1, "sample" => p.sampled_out, nil => p.sent}

    # without drafts the stored rules run
    {:ok, stored} =
      run(c, "preview", %{"destination" => "collector", "sample" => %{"otlp" => body}})

    assert Enum.map(stored.items, & &1.after) == Enum.map(p.items, & &1.after)

    assert {:error, %{code: :invalid_input, details: %{field: "sample.otlp"}}} =
             run(c, "preview", %{"destination" => "collector", "sample" => %{"otlp" => %{}}})
  end

  test "a preview hides PII before the rules run, from an agent too", c do
    Repo.insert!(%PropertyDefinition{project_id: c.project, key: "nick", pii: "hash"})

    [%{"scopeSpans" => [%{"spans" => [span]}]} = res] =
      spans(["s"], %{"nick" => "ada-l", "plan" => "pro"})["resourceSpans"]

    span =
      Map.merge(span, %{
        "events" => [
          %{
            "timeUnixNano" => span["startTimeUnixNano"],
            "name" => "e",
            "attributes" => Item.kv(%{"nick" => "ada-l"})
          }
        ],
        "links" => [
          %{
            "traceId" => span["traceId"],
            "spanId" => span["spanId"],
            "attributes" => Item.kv(%{"nick" => "ada-l"})
          }
        ]
      })

    body = %{"resourceSpans" => [%{res | "scopeSpans" => [%{"spans" => [span]}]}]}

    preview = fn rule, actor ->
      input = %{"destination" => "collector", "rule" => rule, "sample" => %{"otlp" => body}}
      {:ok, p} = run(c, "preview", input, actor)
      p
    end

    rename = %{
      "pii" => %{"mode" => "raw"},
      "attributes" => [%{"op" => "rename", "from" => "nick", "to" => "x"}]
    }

    %{items: [%{after: seen}]} = preview.(rename, c.admin)
    assert seen["attributes"] == %{"x" => "ada-l", "plan" => "pro"}

    agent = %Ket.Actor{kind: :agent, id: "run_1", org_id: c.org, on_behalf_of: c.admin.id}

    for actor <- [no_pii(c), agent] do
      p = preview.(rename, actor)
      refute inspect(p) =~ "ada-l"
      assert [%{after: %{"attributes" => %{"x" => "[masked]", "plan" => "pro"}}}] = p.items

      # nor may a filter ask for the value
      assert %{matched: 0} = preview.(%{"filter" => ~s(attrs.nick == "ada-l")}, actor)
    end
  end
end
