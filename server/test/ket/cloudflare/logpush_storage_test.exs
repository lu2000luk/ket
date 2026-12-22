defmodule Ket.Cloudflare.LogpushStorageTest do
  # #582 (28 §11.2–§11.4, §24; 11 §8): Logpush rows in otel_logs and edge_http_logs on every shared-suite backend,
  # matched to kept request traces, and DSR erasure of Cloudflare's edge rows.
  use Ket.AnalyticsCase, repo: true

  alias Ket.Cloudflare.{Logpush, LogpushJobs, State}
  alias Ket.Compliance.DSR.{CH, Stores}
  alias Ket.Compliance.Subject
  alias Ket.Fixtures.Cloudflare, as: Fixtures
  alias Ket.Ingest.{RateLimit, Rows}
  alias Ket.{IngestWALMemory, Tenancy}
  alias Ket.QueryFixture, as: F
  alias Ket.Traces.Store

  setup_all do
    fx = F.setup_db()
    on_exit(fn -> F.drop(fx) end)
    %{fx: fx}
  end

  setup %{fx: fx} do
    conn = F.db_conn(fx)
    saved = Application.get_env(:ket, Logpush, [])
    Application.put_env(:ket, Logpush, read: [conn: conn])
    Application.put_env(:ket, Store, enabled: true)

    on_exit(fn ->
      Application.put_env(:ket, Logpush, saved)
      Application.put_env(:ket, Store, enabled: false)
    end)

    suffix = Base.encode16(:crypto.strong_rand_bytes(4), case: :lower)
    {:ok, org} = Tenancy.create_org(%{slug: "cf-" <> suffix, name: "Acme"})
    {:ok, prj} = Tenancy.create_project(%{org_id: org.id, slug: "app", name: "App"})

    [env, other] =
      for slug <- ~w(prod stage) do
        {:ok, e} =
          Tenancy.create_environment(%{project_id: prj.id, slug: slug, name: "P", kind: :custom})

        e.id
      end

    IngestWALMemory.reset()
    :ets.delete_all_objects(RateLimit.table())
    :ets.delete_all_objects(State.table())

    %{
      env: env,
      other: other,
      conn: conn,
      now: System.system_time(:millisecond) - 600_000,
      target: %{org_id: org.id, project_id: prj.id, env_id: env}
    }
  end

  defp ray, do: Base.encode16(:crypto.strong_rand_bytes(8), case: :lower)

  defp deliver!(c, dataset, records, attrs \\ %{}) do
    {:ok, _job, token} = LogpushJobs.create(c.target, Map.put(attrs, :dataset, dataset))
    {:ok, auth} = Logpush.authenticate(token, dataset, nil)
    {:ok, st} = Logpush.open(auth)
    {:ok, st} = Logpush.feed(st, Enum.map_join(records, "\n", &Jason.encode!/1))
    {:ok, summary} = Logpush.finish(st)
    flush!(c)
    summary
  end

  # the batcher's encoding into the fixture database
  defp flush!(c) do
    for {env, entries} <- IngestWALMemory.appended(),
        {table, es} <- Enum.group_by(entries, &Rows.table/1) do
      {_, data} = Rows.encode(table, env, es)

      :ok =
        Ket.Analytics.insert_encoded("#{c.fx.db}.#{table}", data,
          columns: Rows.columns(table),
          conn: c.fx.w
        )
    end

    IngestWALMemory.reset()
  end

  defp http(ray, ms, extra \\ %{}),
    do:
      Map.merge(
        %{
          "RayID" => ray,
          "EdgeStartTimestamp" => ms,
          "EdgeEndTimestamp" => ms + 40,
          "EdgeResponseStatus" => 200,
          "EdgeColoCode" => "AMS",
          "ClientRequestPath" => "/cart?x=1",
          "CacheCacheStatus" => "dynamic",
          "WorkerScriptName" => "shop-api"
        },
        extra
      )

  # a kept request of `env` that came through Cloudflare: the cf-ray header has the data center
  defp trace!(c, env, ms, ray, user) do
    <<_::48, rest::80>> = :crypto.strong_rand_bytes(16)

    root = %{
      id: <<1::64>>,
      parent: nil,
      name: "GET /cart",
      kind: :server,
      start: 0,
      end: 5_000_000
    }

    t = %{
      trace_id: :crypto.strong_rand_bytes(16),
      root_span_id: <<1::64>>,
      parent_span_id: nil,
      tracestate: nil,
      request_id: Ket.ID.encode("req", <<ms::48, rest::80>>),
      start_unix_ns: ms * 1_000_000,
      duration_ns: 5_000_000,
      ttfb_ns: 1_000_000,
      response_end_ns: 5_000_000,
      recording: :full,
      env_id: env,
      span_count: 1,
      error_count: 0,
      dropped: 0,
      late: 0,
      truncated: false,
      client_request_id: nil,
      edge: %{edge_kind: "cloudflare", edge_request_id: ray, edge_region: "", edge_queue_us: 0},
      spans: [Map.merge(root, %{status: :ok, message: nil, attrs: %{}, events: []})],
      vars: %{
        "request.type" => "api",
        "request.method" => "GET",
        "request.listener" => "public",
        "response.status" => 200,
        "user.id" => user
      }
    }

    :ok = Store.write(t, %{reason: :sampled, ttl_days: 5})
    flush!(c)
    t
  end

  defp edge_rows(c, rays) do
    table = Ket.Analytics.dialect().final("#{c.fx.db}.edge_http_logs")

    sql = """
    SELECT edge_request_id, toString(env_id), toString(request_id), edge_only, status, path, cache_status,
      security_action, worker_script, edge_region
    FROM #{table} WHERE edge_request_id IN {ids:Array(String)} ORDER BY edge_request_id
    """

    {:ok, %{rows: rows}} = Ket.Analytics.query({sql, %{"ids" => rays}}, conn: c.fx.w)

    Map.new(rows, fn [ray, env, rid, only, status, path, cache, action, script, colo] ->
      {ray,
       [
         Ket.ID.encode("env", Ecto.UUID.dump!(env)),
         rid,
         int(only),
         int(status),
         path,
         cache,
         action,
         script,
         colo
       ]}
    end)
  end

  defp int(n) when is_integer(n), do: n
  defp int(s), do: String.to_integer(s)
  defp uuid(req), do: req |> Ket.ID.decode("req") |> elem(1) |> Ecto.UUID.cast!()
  @none "00000000-0000-0000-0000-000000000000"

  test "logs land with the mapped fields", c do
    ms = c.now

    records =
      for r <- Fixtures.logpush("workers_trace_events"), r["EventTimestampMs"] do
        shift = &Map.replace(&1, "TimestampMs", ms)

        r
        |> Map.put("EventTimestampMs", ms)
        |> Map.update!("Logs", fn l -> Enum.map(l, shift) end)
        |> Map.update!("Exceptions", fn l -> Enum.map(l, shift) end)
      end

    assert %{stored: 6} = deliver!(c, "workers_trace_events", records)

    sql = """
    SELECT service_name, severity_number, body, source FROM #{c.fx.db}.otel_logs
    WHERE toString(env_id) = {e:String} ORDER BY service_name, severity_number, body
    """

    {:ok, bin} = Ket.ID.decode(c.env, "env")

    {:ok, %{rows: rows}} =
      Ket.Analytics.query({sql, %{"e" => Ecto.UUID.cast!(bin)}}, conn: c.fx.w)

    assert [
             ["image-resizer", 9, "image-resizer scheduled ok", "cloudflare:logpush"],
             ["shop-api", 5, "cache miss", _],
             ["shop-api", 9, "cart loaded {\"items\":3}", _],
             ["shop-api", 17, "TypeError: Cannot read" <> _, _],
             ["shop-api", 17, "shop-api fetch exception", _],
             ["shop-api", 17, "stock unavailable", _]
           ] = rows

    parity(rows, :logs)
  end

  test "edge rows take the request, user and env of a kept trace; the others are edge only", c do
    [kept, there, error, fine, block] = rays = for _ <- 1..5, do: ray()
    user = Ket.ID.generate("usr")
    t1 = trace!(c, c.env, c.now, kept <> "-AMS", user)
    # another env of the same org, and an org this job has nothing to do with
    t2 = trace!(c, c.other, c.now, there, user)
    {:ok, org} = Tenancy.create_org(%{slug: "x" <> fine, name: "X"})
    {:ok, prj} = Tenancy.create_project(%{org_id: org.id, slug: "app", name: "App"})

    {:ok, foreign} =
      Tenancy.create_environment(%{project_id: prj.id, slug: "p", name: "P", kind: :custom})

    trace!(c, foreign.id, c.now, fine, user)

    assert %{stored: 3} =
             deliver!(c, "http_requests", [
               http(kept, c.now),
               http(there, c.now),
               http(error, c.now, %{"EdgeResponseStatus" => 503}),
               http(fine, c.now)
             ])

    fw = %{
      "Datetime" => c.now,
      "Action" => "block",
      "EdgeResponseStatus" => 403,
      "RayID" => block
    }

    # the fuller http_requests row of a blocked request stays
    known = %{fw | "RayID" => error}
    assert %{stored: 3} = deliver!(c, "firewall_events", [fw, known])

    rows = edge_rows(c, rays)
    env = c.env
    other = c.other
    [r1, r2] = [uuid(t1.request_id), uuid(t2.request_id)]
    assert [^env, ^r1, 0, 200, "/cart", "dynamic", "", "shop-api", "AMS"] = rows[kept]
    assert [^other, ^r2, 0, 200 | _] = rows[there]
    assert [^env, @none, 1, 503, "/cart", "dynamic", "", "shop-api", "AMS"] = rows[error]
    assert [^env, @none, 1, 403, "", "", "block", "", ""] = rows[block]
    refute Map.has_key?(rows, fine)
  end

  test "DSR erasure covers Cloudflare edge rows", c do
    [mine, theirs] = rays = [ray(), ray()]
    user = Ket.ID.generate("usr")
    trace!(c, c.env, c.now, mine, user)
    trace!(c, c.env, c.now, theirs, Ket.ID.generate("usr"))
    deliver!(c, "http_requests", for(r <- rays, do: http(r, c.now)))
    assert map_size(edge_rows(c, rays)) == 2

    subject = %Subject{env_id: c.env, user_ids: [user]}
    assert {:ok, 1} = CH.count_linked("edge_http_logs", subject, conn: c.conn)
    assert {:ok, n} = Stores.Otel.erase([subject], conn: c.conn)
    assert n >= 2
    assert {:ok, 0} = Stores.Otel.verify(subject, conn: c.conn)
    assert [^theirs] = Map.keys(edge_rows(c, rays))
  end
end
