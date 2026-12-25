defmodule Ket.Otel.ImportTest do
  # #397 (21 §4.2): pulled pages through Ket.Otel.Import on every shared-suite backend (ClickHouse, DuckDB; Doris
  # by its goldens, Ket.Otel.ImportGoldenTest): rows marked `import:<kind>` with the install's id, otel_traces
  # carrying the source, receiver rows defaulting to `otlp`, a retried page (same token) and an overlapping page
  # writing nothing twice for spans, log records and points, and the insert token alone dropping a replay.
  use Ket.AnalyticsCase, repo: true

  alias Ket.Analytics
  alias Ket.Ingest.Rows
  alias Ket.Integrations.Obs
  alias Ket.Integrations.Obs.Otlp
  alias Ket.Otel.Import
  alias Ket.QueryFixture, as: F
  alias Ket.Test.ConnectorsFixture

  @min 60_000

  setup_all do
    fx = F.setup_db()
    on_exit(fn -> F.drop(fx) end)
    %{fx: fx}
  end

  setup %{fx: fx} do
    c = ConnectorsFixture.tenancy()
    {:ok, bin} = Ket.ID.decode(c.env, "env")
    inst = %{id: Ket.ID.generate("int"), kind: "jaeger"}
    # an hour ago on a whole minute: ClickHouse drops rows past their TTL
    at = div(System.os_time(:millisecond) - 3_600_000, @min) * @min

    Map.merge(c, %{
      inst: inst,
      uuid: Ecto.UUID.cast!(bin),
      at: at,
      opts: [database: fx.db, conn: fx.w, read_conn: fx.r]
    })
  end

  defp span(t, s, at) do
    %{
      "trace_id" => hex(t, 32),
      "span_id" => hex(s, 16),
      "parent_span_id" => nil,
      "name" => "GET /items",
      "kind" => 2,
      "status_code" => 0,
      "service" => "web",
      "start_ns" => at * 1_000_000,
      "end_ns" => (at + 20) * 1_000_000,
      "attributes" => %{},
      "resource" => %{}
    }
  end

  defp log(n, at),
    do: %{
      "time_ns" => at * 1_000_000 + n,
      "service" => "web",
      "severity_number" => 9,
      "severity_text" => "info",
      "body" => "line #{n}",
      "trace_id" => nil,
      "span_id" => nil,
      "attributes" => %{},
      "resource" => %{}
    }

  defp point(code, at),
    do: %{
      "name" => "http_requests_total",
      "service" => "api",
      "labels" => %{"code" => code},
      "ts_ms" => at,
      "value" => 1.0
    }

  defp hex(n, w),
    do: n |> Integer.to_string(16) |> String.downcase() |> String.pad_leading(w, "0")

  defp write(c, sig, items, from, to) do
    Import.write(
      c.inst,
      c.env,
      sig,
      Otlp.request(sig, items),
      Obs.token(c.inst, sig, from, to),
      c.opts
    )
  end

  defp rows(c, table, cols) do
    sql = "SELECT #{cols} FROM #{c.fx.db}.#{table} WHERE env_id = {env:UUID} ORDER BY 1"
    {:ok, %{rows: rows}} = Analytics.query({sql, %{"env" => c.uuid}}, conn: c.fx.r)
    rows
  end

  test "spans: marked with the source and install; a retried and an overlapping page write nothing twice",
       c do
    page1 = for t <- 1..4, do: span(t, t, c.at + t * 1000)

    assert {:ok, %{"written" => 4, "deduped" => 0, "read" => 4}} =
             write(c, "traces", page1, c.at, c.at + 5000)

    # the same page again (a retry after a timeout)
    assert {:ok, %{"written" => 0, "deduped" => 4}} = write(c, "traces", page1, c.at, c.at + 5000)

    # the next window re-reads the last two spans (the overlap) and brings two new ones
    page2 = for t <- 3..6, do: span(t, t, c.at + t * 1000)

    assert {:ok, %{"written" => 2, "deduped" => 2}} =
             write(c, "traces", page2, c.at + 2500, c.at + 7000)

    {:ok, int} = Ket.ID.decode(c.inst.id, "int")
    int = Ecto.UUID.load!(int)
    stored = rows(c, "otel_spans", "span_id, source, toString(integration_id)")
    assert length(stored) == 6
    assert Enum.all?(stored, fn [_, src, id] -> src == "import:jaeger" and id == int end)

    # the rollup carries the trace's source
    sql =
      "SELECT trace_id, max(source) FROM #{c.fx.db}.otel_traces WHERE env_id = {env:UUID} GROUP BY trace_id ORDER BY 1"

    {:ok, %{rows: traces}} = Analytics.query({sql, %{"env" => c.uuid}}, conn: c.fx.r)
    assert Enum.map(traces, &List.last/1) == List.duplicate("import:jaeger", 6)
  end

  test "logs and points dedupe by their keys", c do
    logs = for n <- 1..5, do: log(n, c.at)
    assert {:ok, %{"written" => 5}} = write(c, "logs", logs, c.at, c.at + 1000)
    more = for n <- 4..8, do: log(n, c.at)
    assert {:ok, %{"written" => 3, "deduped" => 2}} = write(c, "logs", more, c.at, c.at + 2000)
    assert length(rows(c, "otel_logs", "time_ns")) == 8

    pts = for m <- 0..2, code <- ["200", "500"], do: point(code, c.at + m * @min)
    assert {:ok, %{"written" => 6}} = write(c, "metrics", pts, c.at, c.at + 3 * @min)
    more = for m <- 2..3, code <- ["200", "500"], do: point(code, c.at + m * @min)

    assert {:ok, %{"written" => 2, "deduped" => 2}} =
             write(c, "metrics", more, c.at + 2 * @min, c.at + 4 * @min)

    assert length(rows(c, "otel_metrics", "ts")) == 8
  end

  test "pull_filter keeps only the items it matches; the others count as filtered", c do
    logs = for n <- 1..4, do: Map.put(log(n, c.at), "severity_number", if(n > 3, do: 17, else: 9))
    keep = fn src -> put_in(c, [:inst], Map.put(c.inst, :config, %{"pull_filter" => src})) end

    assert {:ok, %{"read" => 4, "written" => 1, "deduped" => 0, "filtered" => 3}} =
             write(keep.("severity >= 17"), "logs", logs, c.at, c.at + 1000)

    # a filter that stopped compiling fails the page: the cursor stays before it, so nothing is lost
    assert {:error, msg} = write(keep.("nope =="), "logs", logs, c.at, c.at + 2000)
    assert msg =~ "pull_filter" and msg =~ "integrations.update"

    assert length(rows(c, "otel_logs", "time_ns")) == 1
    assert Import.check_filter(~s(service == "web" && severity >= 13)) == :ok
    assert {:error, "pull_filter" <> _} = Import.check_filter("nope ==")
  end

  test "pull_filter keeps a trace whole when one of its spans matches", c do
    slow = %{span(1, 1, c.at) | "end_ns" => (c.at + 500) * 1_000_000}
    spans = [slow, span(1, 2, c.at), span(2, 3, c.at)]
    c = put_in(c, [:inst], Map.put(c.inst, :config, %{"pull_filter" => "duration_ms > 100"}))

    assert {:ok, %{"written" => 2, "filtered" => 1}} =
             write(c, "traces", spans, c.at, c.at + 1000)

    assert rows(c, "otel_spans", "trace_id") |> List.flatten() |> Enum.uniq() == [hex(1, 32)]
  end

  test "the insert token alone drops a replayed page; receiver rows are `otlp`", c do
    entries = [{:otel_log, otlp_log(c, 42)}]
    {_n, data} = Rows.encode(:otel_logs, c.env, entries)

    opts = [
      columns: Rows.columns(:otel_logs),
      conn: c.fx.w,
      token: "obs:replay-#{System.unique_integer([:positive])}"
    ]

    :ok = Analytics.insert_encoded("#{c.fx.db}.otel_logs", data, opts)
    :ok = Analytics.insert_encoded("#{c.fx.db}.otel_logs", data, opts)

    assert [["otlp", "00000000-0000-0000-0000-000000000000"]] =
             rows(c, "otel_logs", "source, toString(integration_id)")
  end

  # a receiver entry: no source, no integration_id (Rows fills the defaults)
  defp otlp_log(c, n) do
    %{
      service_name: "web",
      ts: c.at,
      observed_ts: c.at,
      time_ns: c.at * 1_000_000 + n,
      severity_number: 9,
      severity_text: "info",
      body: "receiver line",
      event_name: "",
      trace_id: "",
      span_id: "",
      flags: 0,
      scope_name: "",
      resource_attrs: "{}",
      attrs: "{}",
      dropped: 0,
      user_id: <<0::128>>,
      distinct_id: "",
      session_id: <<0::128>>,
      identity_verified: 1,
      retention_days: 14
    }
  end
end
