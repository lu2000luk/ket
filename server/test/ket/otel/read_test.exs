defmodule Ket.Otel.ReadTest do
  # #237 (12 §6.4): the otel_* read Ops over the collector fixtures on every shared-suite backend (ClickHouse,
  # DuckDB): traces list (filters, histogram, services), a trace's spans with its linked AI request and crash, log
  # search, metric names and metric series; the otel_metric insight kind. Doris runs the same statements through its
  # goldens (Ket.Otel.ReadGoldenTest).
  use Ket.AnalyticsCase, repo: true

  alias Ket.{Actor, Ops, Tenancy}
  alias Ket.Compliance.PII.Policy
  alias Ket.Fixtures.Otlp
  alias Ket.Ingest.Rows
  alias Ket.Insights.Saved
  alias Ket.Ops.Dashboards.Runner
  alias Ket.Otel.{Decode, Normalize, Settings}
  alias Ket.QueryFixture, as: F
  alias Ket.Tenancy.{Member, Membership, ProjectGrant}

  @trace "5b8efff798038103d269b633813fc60c"

  setup_all do
    fx = F.setup_db()
    on_exit(fn -> F.drop(fx) end)
    %{fx: fx}
  end

  setup %{fx: fx} do
    {:ok, org} = Tenancy.create_org(%{slug: "acme", name: "Acme"})
    {:ok, prj} = Tenancy.create_project(%{org_id: org.id, slug: "app", name: "App"})

    {:ok, env} =
      Tenancy.create_environment(%{project_id: prj.id, slug: "prod", name: "P", kind: :custom})

    owner = Repo.insert!(%Member{email: "o@b.c"})
    Repo.insert!(%Membership{org_id: org.id, member_id: owner.id, role: "owner"})
    viewer = Repo.insert!(%Member{email: "v@b.c"})
    Repo.insert!(%ProjectGrant{project_id: prj.id, member_id: viewer.id, role: "viewer"})

    {:ok, bin} = Ket.ID.decode(env.id, "env")
    # an hour ago, on a whole second: ClickHouse drops rows past their TTL
    at = div(System.os_time(:second) - 3600, 60) * 60

    c = %{
      env: env,
      prj: prj,
      uuid: Ecto.UUID.cast!(bin),
      at: at,
      owner: %Actor{kind: :member, id: owner.id, org_id: org.id, request_id: "r1"},
      viewer: %Actor{kind: :member, id: viewer.id, org_id: org.id, request_id: "r2"}
    }

    for s <- [:traces, :logs, :metrics], do: write!(fx, c, s)
    links!(fx, c)
    c
  end

  defp write!(fx, c, signal) do
    {:ok, msg} = Decode.decode(signal, :json, Otlp.json_body(signal, c.at * 1_000_000_000))

    ctx = %{
      env_id: c.env.id,
      format: :json,
      verified: 1,
      policy: Policy.default(),
      settings: Settings.defaults(),
      retention: %{otel: 14, otel_metrics: 90},
      now_ms: System.os_time(:millisecond)
    }

    %{entries: [e | _] = entries, rejected: 0} = Normalize.run(signal, msg, ctx)
    table = Rows.table(e)
    {_n, data} = Rows.encode(table, c.env.id, entries)

    :ok =
      Ket.Analytics.insert_encoded("#{fx.db}.#{table}", data,
        columns: Rows.columns(table),
        conn: fx.w
      )
  end

  # an AI proxy request and a crash that carry the fixture's trace id
  defp links!(fx, c) do
    ts = c.at |> DateTime.from_unix!() |> Calendar.strftime("%Y-%m-%d %H:%M:%S")

    F.exec!(fx, """
    INSERT INTO #{fx.db}.ai_requests (env_id, ts, uuid, trace_id, span_id, requested_model, status, latency_ms,
      retention_days)
    VALUES ('#{c.uuid}', '#{ts}', '0193f1c2-5a2b-7c3d-8e4f-000000000001', '#{@trace}', 'eee19b7ec3c1b175', 'gpt-x',
      'ok', 840, 30)
    """)

    F.exec!(fx, """
    INSERT INTO #{fx.db}.crash_occurrences (env_id, ts, received_at, uuid, trace_id, level, exception_type,
      message, retention_days)
    VALUES ('#{c.uuid}', '#{ts}', '#{ts}', '0193f1c2-5a2b-7c3d-8e4f-000000000002', '#{@trace}', 'error',
      'CardDeclined', 'card declined for ada@example.com', 30)
    """)
  end

  defp run(c, op, actor, input),
    do: Ops.run(op, actor, Map.put(input, "env_id", c.env.id), conn: c.fx.r, database: c.fx.db)

  defp window(c), do: %{"from" => iso(c.at - 600), "to" => iso(c.at + 600)}
  defp iso(s), do: s |> DateTime.from_unix!() |> DateTime.to_iso8601()

  test "otel_traces.list: the trace, its filters, the histogram and the services", c do
    {:ok, page} = run(c, "otel_traces.list", c.owner, window(c))

    assert [t] = page.traces
    assert t.trace_id == @trace
    assert t.root_name == "POST /cart/checkout"
    assert t.root_service == "checkout"
    assert {t.span_count, t.error_count, t.duration_ms} == {3, 1, 250}
    assert DateTime.to_unix(t.start) == c.at
    assert page.next == nil
    assert page.histogram == [%{min_ms: 128, max_ms: 256, count: 1}]
    assert page.services == ["checkout"]
    parity(Map.take(t, [:trace_id, :span_count, :error_count, :duration_ms]), :list)

    for {filter, n} <- [
          {%{"errors" => true}, 1},
          {%{"service" => "checkout"}, 1},
          {%{"service" => "payments"}, 0},
          {%{"q" => "CART"}, 1},
          {%{"q" => "login"}, 0},
          {%{"min_duration_ms" => 200}, 1},
          {%{"max_duration_ms" => 100}, 0},
          {%{"trace_id" => @trace}, 1}
        ] do
      {:ok, p} = run(c, "otel_traces.list", c.owner, Map.merge(window(c), filter))
      assert length(p.traces) == n, inspect(filter)
    end

    user = Ket.ID.derive_user(c.env.id, :app_user, "user-42")
    {:ok, p} = run(c, "otel_traces.list", c.owner, Map.put(window(c), "user_id", user))
    assert [%{trace_id: @trace}] = p.traces

    other = Ket.ID.encode("usr", <<7::128>>)

    assert {:ok, %{traces: []}} =
             run(c, "otel_traces.list", c.owner, Map.put(window(c), "user_id", other))

    # a second page: the cursor past the only trace
    {:ok, %{traces: [_], next: nil}} =
      run(c, "otel_traces.list", c.owner, Map.put(window(c), "limit", 1))
  end

  test "otel_traces.get: spans in order, linked rows, PII masked for a viewer", c do
    {:ok, t} = run(c, "otel_traces.get", c.owner, %{"trace_id" => String.upcase(@trace)})

    assert t.span_count == 3 and t.error_count == 1 and not t.truncated
    assert t.duration_ms == 250.0
    assert [root, charge, render] = t.spans

    assert {root.name, root.kind, root.parent_span_id, root.offset_ns} ==
             {"POST /cart/checkout", "server", nil, 0}

    assert {charge.kind, charge.status, charge.parent_span_id} ==
             {"client", "error", root.span_id}

    assert charge.offset_ns == 10_000_000 and charge.duration_ns == 190_000_000

    assert [%{name: "exception", attributes: %{"exception.type" => "CardDeclined"}}] =
             charge.events

    assert render.parent_span_id == charge.span_id
    assert root.distinct_id == "user-42"
    assert root.resource["service.name"] == "checkout"

    assert [
             %{
               model: "gpt-x",
               status: "ok",
               latency_ms: 840,
               span_id: "eee19b7ec3c1b175",
               id: "air_" <> _
             }
           ] =
             t.ai_requests

    assert [%{exception_type: "CardDeclined", message: "card declined for ada@example.com"}] =
             t.crashes

    parity(
      Enum.map(t.spans, &Map.take(&1, [:span_id, :offset_ns, :duration_ns, :status])),
      :spans
    )

    {:ok, v} = run(c, "otel_traces.get", c.viewer, %{"trace_id" => @trace})
    assert Enum.all?(v.spans, &is_nil(&1.distinct_id))
    assert [%{message: masked}] = v.crashes
    refute masked =~ "ada@example.com"

    assert {:error, %{code: :not_found}} =
             run(c, "otel_traces.get", c.owner, %{"trace_id" => String.duplicate("a", 32)})

    assert {:error, %{code: :invalid_input}} =
             run(c, "otel_traces.get", c.owner, %{"trace_id" => String.duplicate("z", 32)})
  end

  test "otel_logs.search: severity, text, trace, attributes and resource", c do
    {:ok, %{logs: logs, next: nil}} = run(c, "otel_logs.search", c.owner, window(c))

    assert [
             %{severity: "error", event_name: "payment.failed"},
             %{severity: "info", body: "order 1234 placed"}
           ] = logs

    parity(Enum.map(logs, &Map.take(&1, [:severity, :body])), :logs)

    for {filter, n} <- [
          {%{"severity" => "error"}, 1},
          {%{"severity" => "fatal"}, 0},
          {%{"q" => "ORDER 1234"}, 1},
          {%{"trace_id" => @trace}, 1},
          {%{"service" => "checkout"}, 2},
          {%{"attributes" => [%{"key" => "user.id", "value" => "user-42"}]}, 1},
          {%{"attributes" => [%{"key" => "user.id", "value" => "user-7"}]}, 0},
          {%{"resource" => [%{"key" => "deployment.environment.name", "value" => "production"}]},
           2},
          {%{"resource" => [%{"key" => "deployment.environment.name", "value" => "staging"}]}, 0}
        ] do
      {:ok, p} = run(c, "otel_logs.search", c.owner, Map.merge(window(c), filter))
      assert length(p.logs) == n, inspect(filter)
    end

    {:ok, %{logs: [first], next: next}} =
      run(c, "otel_logs.search", c.owner, Map.put(window(c), "limit", 1))

    assert first.severity == "error"

    {:ok, %{logs: [second], next: nil}} =
      run(
        c,
        "otel_logs.search",
        c.owner,
        window(c) |> Map.put("limit", 1) |> Map.put("after", next)
      )

    assert second.body == "order 1234 placed"
  end

  test "otel_metrics.names and otel_metrics.query", c do
    {:ok, %{metrics: ms}} = run(c, "otel_metrics.names", c.owner, %{"since" => iso(c.at - 600)})
    by = Map.new(ms, &{&1.name, &1})

    assert Map.keys(by) ==
             ~w(gc.pause http.server.duration http.server.requests process.cpu.utilization queue.latency)

    assert %{
             kind: "sum",
             temporality: "cumulative",
             monotonic: true,
             series: 2,
             attribute_keys: ["http.route"]
           } =
             by["http.server.requests"]

    assert by["process.cpu.utilization"].services == ["checkout"]

    assert {:ok, %{metrics: [_]}} =
             run(c, "otel_metrics.names", c.owner, %{"q" => "CPU", "since" => iso(c.at - 600)})

    q = fn spec ->
      {:ok, r} =
        run(
          c,
          "otel_metrics.query",
          c.owner,
          Map.merge(window(c), Map.put(spec, "interval", "minute"))
        )

      r
    end

    r = q.(%{"name" => "process.cpu.utilization"})
    assert r.kind == "trends" and r.interval == "minute"
    assert [%{label: "process.cpu.utilization", math: "avg", total: total, data: data}] = r.series
    assert_in_delta total, 0.42, 1.0e-9
    assert length(data) == 20
    assert Enum.count(data, & &1.value) == 1

    r =
      q.(%{"name" => "http.server.requests", "aggregation" => "sum", "group_by" => "http.route"})

    assert [%{label: "/cart", total: cart}, %{label: "/login", total: login}] = r.series
    assert {cart, login} == {1250, 7}
    parity(Enum.map(r.series, &{&1.label, &1.total}), :sum)

    r =
      q.(%{
        "name" => "http.server.requests",
        "aggregation" => "max",
        "filters" => [%{"key" => "http.route", "value" => "/login"}]
      })

    assert [%{total: max}] = r.series
    assert max == 7

    # the cumulative counter's rise within its one-point buckets is 0
    assert [%{total: rise}] =
             q.(%{"name" => "http.server.requests", "aggregation" => "increase"}).series

    assert rise == 0

    r = q.(%{"name" => "http.server.duration", "aggregation" => "count"})
    assert [%{total: count}] = r.series
    assert count == 6
    r = q.(%{"name" => "http.server.duration"})
    assert [%{total: avg}] = r.series
    assert_in_delta avg, 151.5 / 6, 1.0e-9

    r = q.(%{"name" => "process.cpu.utilization", "group_by" => "service.name"})
    assert [%{label: "checkout", breakdown: "checkout"}] = r.series

    assert {:error, %{code: :invalid_input}} =
             run(c, "otel_metrics.query", c.owner, %{
               "name" => "x",
               "from" => iso(c.at),
               "to" => iso(c.at - 60)
             })
  end

  test "an otel_metric insight saves, runs, and runs as a dashboard tile", c do
    query = %{
      "kind" => "otel_metric",
      "name" => "process.cpu.utilization",
      "aggregation" => "max"
    }

    {:ok, ins} = Saved.create(c.prj.id, %{name: "CPU", query: query}, nil)

    # the metric spec is checked by the Op (Ket.Insights sits below Ket.Otel)
    assert {:error, %{code: :invalid_input}} =
             Ops.run("insights.create", c.owner, %{
               "project_id" => c.prj.id,
               "name" => "bad",
               "query" => Map.put(query, "aggregation", "median")
             })

    assert {:error, %{code: :invalid_input}} =
             Saved.create(c.prj.id, %{name: "bad", query: Map.put(query, "oops", 1)}, nil)

    vars = %{"date_from" => iso(c.at - 600), "date_to" => iso(c.at + 600)}

    {:ok, r} =
      Ops.run(
        "insights.run",
        c.owner,
        %{"env_id" => c.env.id, "id" => ins.id, "variables" => vars},
        conn: c.fx.r,
        database: c.fx.db
      )

    assert [%{math: "max", total: total}] = r.series
    assert_in_delta total, 0.42, 1.0e-9

    tile = %{"id" => "t1", "type" => "insight", "insight_id" => ins.id}
    target = %{env_id: c.env.id, project_id: c.prj.id}

    assert {:ok, [{"otel_metrics.query", input}]} =
             Runner.tile_calls(
               tile,
               %{"range" => "24h"},
               target,
               DateTime.utc_now()
             )

    assert %{"name" => "process.cpu.utilization", "aggregation" => "max", "interval" => "hour"} =
             input
  end
end
