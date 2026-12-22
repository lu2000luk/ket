defmodule Ket.Cloudflare.StorageTest do
  # #580 (28 §4.3, §24; 11 §8): Cloudflare requests in both JSON name forms, gzip and plain, through the edge and the
  # batcher's encoding into otel_spans and otel_logs on every shared-suite backend.
  use Ket.AnalyticsCase, repo: true

  import Plug.Conn
  import Plug.Test

  alias Ket.Cloudflare.Destinations
  alias Ket.Fixtures.Cloudflare, as: Fixtures
  alias Ket.Ingest.{RateLimit, Rows}
  alias Ket.{IngestWALMemory, Tenancy}
  alias Ket.QueryFixture, as: F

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

    target = %{org_id: org.id, project_id: prj.id, env_id: env.id}

    {:ok, [{traces, traces_key}, {logs, logs_key}]} =
      Destinations.create(target, %{service_map: %{"shop-api" => "api"}})

    IngestWALMemory.reset()
    :ets.delete_all_objects(RateLimit.table())
    {:ok, bin} = Ket.ID.decode(env.id, "env")

    %{
      env: env,
      uuid: Ecto.UUID.cast!(bin),
      conn: F.db_conn(fx),
      keys: %{traces: traces_key, logs: logs_key},
      ids: [traces.id, logs.id]
    }
  end

  # recent timestamps: ClickHouse drops rows past their TTL
  defp deliver!(c, signal, form, gzip?) do
    at = System.os_time(:nanosecond) - 3_600_000_000_000
    IngestWALMemory.reset()
    body = Fixtures.body(signal, form, at)

    conn =
      conn(:post, "/otlp/v1/#{signal}", if(gzip?, do: :zlib.gzip(body), else: body))
      |> put_req_header("content-type", "application/json")
      |> put_req_header("authorization", "Bearer " <> c.keys[signal])

    conn = if gzip?, do: put_req_header(conn, "content-encoding", "gzip"), else: conn

    assert %{status: 200, resp_body: "{}"} =
             KetWeb.PathDispatch.call(conn, KetWeb.PathDispatch.init([]))

    entries = Enum.flat_map(IngestWALMemory.appended(), &elem(&1, 1))
    table = Rows.table(hd(entries))
    {_, data} = Rows.encode(table, c.env.id, entries)

    :ok =
      Ket.Analytics.insert_encoded("#{c.fx.db}.#{table}", data,
        columns: Rows.columns(table),
        conn: c.fx.w
      )
  end

  defp rows(c, sql), do: F.db_exec!(c.fx, c.conn, sql, %{"e" => c.uuid}).rows

  test "spans and logs land with the mapped fields", c do
    deliver!(c, :traces, :camel, true)
    deliver!(c, :traces, :snake, false)

    spans =
      rows(c, """
      SELECT name, service_name, status_code, status_message, duration_ns, distinct_id, source, count()
      FROM otel_spans WHERE env_id = {e:UUID}
      GROUP BY name, service_name, status_code, status_message, duration_ns, distinct_id, source ORDER BY name
      """)

    assert spans == [
             ["GET api.example.com", "api", 2, "bad gateway", 30_000_000, "", "cloudflare", 2],
             ["KV GET", "api", 0, "", 4_000_000, "", "cloudflare", 2],
             ["fetch", "api", 2, "exceededCpu", 52_000_000, "user-42", "cloudflare", 2],
             ["queue", "cloudflare-worker", 0, "", 1_000_000, "", "cloudflare", 2],
             ["scheduled", "image-resizer", 1, "", 30_000_000, "", "cloudflare", 2]
           ]

    parity(spans, :spans)

    attrs =
      rows(
        c,
        "SELECT attrs, resource_attrs FROM otel_spans WHERE env_id = {e:UUID} AND name = 'KV GET'"
      )

    for [a, r] <- attrs do
      assert decode(a)["cloudflare.ray_id"] == "8f3a1c2d4e5f6071"
      assert decode(r)["ket.cf.destination"] in c.ids
    end

    deliver!(c, :logs, :snake, true)
    deliver!(c, :logs, :camel, false)

    logs =
      rows(c, """
      SELECT body, severity_number, service_name, trace_id, source, count()
      FROM otel_logs WHERE env_id = {e:UUID}
      GROUP BY body, severity_number, service_name, trace_id, source ORDER BY body
      """)

    trace = "7b2f9c0d1e3a4b5c6d7e8f9012345678"

    assert [
             ["GET https://shop.example.com/cart", 9, "api", ^trace, "cloudflare", 2],
             ["cart loaded", 9, "api", ^trace, "cloudflare", 2],
             ["no trace here", 13, "image-resizer", "", "cloudflare", 2],
             [failed, 17, "api", ^trace, "cloudflare", 2]
           ] = logs

    assert Jason.decode!(failed) == %{"reason" => "stock unavailable", "status" => 503}
    parity(logs, :logs)
  end

  defp decode(s) when is_binary(s), do: Jason.decode!(s)
  defp decode(m), do: m
end
