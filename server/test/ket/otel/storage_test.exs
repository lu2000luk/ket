defmodule Ket.Otel.StorageTest do
  # #235 (12 §6.2, 11 §8): the receiver's rows for the collector fixtures go through the batcher's encoding
  # (Ket.Ingest.Rows) into otel_spans, otel_logs and otel_metrics on every shared-suite backend, read back the same,
  # and otel_spans rolls up into otel_traces. DSR erasure and retention of these tables run in the generic store
  # suites (Ket.Compliance.DSRTest, DuckDBStoresTest, the Doris goldens).
  use Ket.AnalyticsCase, repo: true

  alias Ket.Compliance.PII.Policy
  alias Ket.Fixtures.Otlp
  alias Ket.Ingest.Rows
  alias Ket.Otel.{Decode, Normalize, Settings}
  alias Ket.QueryFixture, as: F
  alias Ket.Tenancy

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

    {:ok, bin} = Ket.ID.decode(env.id, "env")
    %{env: env, uuid: Ecto.UUID.cast!(bin), conn: F.db_conn(fx)}
  end

  # recent timestamps: ClickHouse drops rows past their TTL
  defp write!(c, signal) do
    at = System.os_time(:nanosecond) - 3_600_000_000_000
    {:ok, msg} = Decode.decode(signal, :json, Otlp.json_body(signal, at))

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
    {n, data} = Rows.encode(table, c.env.id, entries)
    assert n == length(entries)

    :ok =
      Ket.Analytics.insert_encoded("#{c.fx.db}.#{table}", data,
        columns: Rows.columns(table),
        conn: c.fx.w
      )
  end

  defp rows(c, sql), do: F.db_exec!(c.fx, c.conn, sql, %{"e" => c.uuid}).rows

  test "spans, logs and metrics round-trip; spans roll up into traces", c do
    for s <- [:traces, :logs, :metrics], do: write!(c, s)

    spans =
      rows(c, """
      SELECT name, trace_id, span_id, parent_span_id, kind, status_code, duration_ns, distinct_id, identity_verified
      FROM otel_spans WHERE env_id = {e:UUID} ORDER BY start_ns
      """)

    assert spans == [
             [
               "POST /cart/checkout",
               "5b8efff798038103d269b633813fc60c",
               "eee19b7ec3c1b174",
               "",
               2,
               1,
               250_000_000,
               "user-42",
               1
             ],
             [
               "charge card",
               "5b8efff798038103d269b633813fc60c",
               "eee19b7ec3c1b175",
               "eee19b7ec3c1b174",
               3,
               2,
               190_000_000,
               "anon-7",
               1
             ],
             [
               "render receipt",
               "5b8efff798038103d269b633813fc60c",
               "eee19b7ec3c1b176",
               "eee19b7ec3c1b175",
               1,
               0,
               30_000_000,
               "anon-7",
               1
             ]
           ]

    parity(spans, :spans)

    # one row per (trace, day, user): the root's app user and the anonymous one of the other two spans
    traces =
      rows(c, """
      SELECT trace_id, span_count, error_count, retention_days
      FROM otel_traces WHERE env_id = {e:UUID} ORDER BY span_count
      """)

    assert traces == [
             ["5b8efff798038103d269b633813fc60c", 1, 0, 14],
             ["5b8efff798038103d269b633813fc60c", 2, 1, 14]
           ]

    parity(traces, :traces)

    logs =
      rows(c, """
      SELECT severity_number, severity_text, body, event_name, trace_id, distinct_id
      FROM otel_logs WHERE env_id = {e:UUID} ORDER BY time_ns
      """)

    assert [
             [9, "INFO", "order 1234 placed", "", "5b8efff798038103d269b633813fc60c", "user-42"],
             [17, "ERROR", body, "payment.failed", "", ""]
           ] = logs

    assert Jason.decode!(body) == %{"reason" => "declined", "attempt" => 3}
    parity(logs, :logs)

    metrics =
      rows(c, """
      SELECT name, kind, value, count, sum, length(bucket_counts), exp_scale, length(quantiles), retention_days
      FROM otel_metrics WHERE env_id = {e:UUID} ORDER BY name, value
      """)

    assert metrics == [
             ["gc.pause", "summary", 0.0, 10, 55.0, 0, 0, 2, 90],
             ["http.server.duration", "histogram", 0.0, 6, 151.5, 3, 0, 0, 90],
             ["http.server.requests", "sum", 7.0, 0, 0.0, 0, 0, 0, 90],
             ["http.server.requests", "sum", 1250.0, 0, 0.0, 0, 0, 0, 90],
             ["process.cpu.utilization", "gauge", 0.42, 0, 0.0, 0, 0, 0, 90],
             ["queue.latency", "exp_histogram", 0.0, 5, 3.5, 2, 3, 0, 90]
           ]

    parity(metrics, :metrics)
  end
end
