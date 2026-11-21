defmodule KetWeb.EdgeEnrichTest do
  # enrichment through the edge (02 §6.5): clock skew, retention, then both formats end to end into a fresh
  # ClickHouse database. Shares the edge ETS tables, the in-memory WAL and the lookup stand-ins' env: not async.
  use Ket.RepoCase, async: false

  import Plug.Conn
  import Plug.Test

  alias Ket.CH.Migrator
  alias Ket.Fixtures.KPK
  alias Ket.Ingest.{RateLimit, Rows}
  alias Ket.{IngestWALMemory, Keys, Tenancy}

  @path Path.expand("../../priv/ch/migrations", __DIR__)
  @host System.get_env("KET_DEPS_HOST", "127.0.0.1")
  @conn [hostname: @host, port: 18_123, username: "ket", password: "ket"]
  @pool :a24e_ch
  @kpk "application/vnd.ket.kpk"

  setup_all do
    db = "a24e_#{System.unique_integer([:positive])}"
    {:ok, c} = Ch.start_link(@conn)

    Migrator.run(c,
      database: db,
      path: @path,
      canon_fn: "ket_canon_#{db}",
      dict_user: "ket",
      dict_password: "ket"
    )

    GenServer.stop(c)

    on_exit(fn ->
      {:ok, c} = Ch.start_link(@conn)
      Ch.query!(c, "DROP DATABASE IF EXISTS #{db} SYNC")
      Ch.query!(c, "DROP FUNCTION IF EXISTS ket_canon_#{db}")
    end)

    %{db: db}
  end

  setup %{db: db} do
    {:ok, org} = Tenancy.create_org(%{slug: "acme", name: "Acme"})
    {:ok, prj} = Tenancy.create_project(%{org_id: org.id, slug: "app", name: "App"})

    {:ok, env} =
      Tenancy.create_environment(%{
        project_id: prj.id,
        slug: "prod",
        name: "P",
        kind: :production,
        retention_days: 30,
        settings: %{"consent" => %{"enforcement" => "trust_sdk"}, "store_ip" => "truncated"}
      })

    {:ok, pk, _} = Keys.issue(%{kind: :pk, org_id: org.id, env_id: env.id, name: "pk"})
    {:ok, sk, _} = Keys.issue(%{kind: :sk, org_id: org.id, env_id: env.id, name: "sk"})

    IngestWALMemory.reset()
    :ets.delete_all_objects(RateLimit.table())
    :ets.delete_all_objects(:ket_ingest_dedup)

    start_supervised!(
      {Ch,
       @conn ++ [name: @pool, database: db, settings: [async_insert: 0, wait_end_of_query: 1]]}
    )

    on_exit(fn -> for k <- [:stub_geo, :stub_ua], do: Application.delete_env(:ket, k) end)

    %{pk: pk, sk: sk, env: env}
  end

  defp post(path, body, key, type) do
    [{"authorization", "Bearer " <> key}, {"content-type", type}, {"user-agent", "UA-test"}]
    |> Enum.reduce(conn(:post, path, body), fn {k, v}, c -> put_req_header(c, k, v) end)
    |> KetWeb.PathDispatch.call(KetWeb.PathDispatch.init([]))
  end

  defp kpk(events, key, opts),
    do: post("/i/v1/batch", KPK.frame(events, opts), key, @kpk)

  defp json(body, key, path \\ "/i/v1/batch"),
    do: post(path, Jason.encode!(body), key, "application/json")

  defp rows, do: IngestWALMemory.appended() |> Enum.flat_map(&elem(&1, 1))
  defp ts([{ev, _} | _]), do: elem(ev, 1)

  defp kpk_event(ts, props \\ %{}),
    do: %{event: "x", ts: ts, anonymous_id: "a", consent: 0x4001, properties: props}

  # a retry to another node: same frame bytes but for sent_at, no dedup-cache hit
  defp retry do
    IngestWALMemory.reset()
    :ets.delete_all_objects(:ket_ingest_dedup)
  end

  describe "clock skew (02 §6.5 step 2)" do
    test "an honest clock keeps its ts, identical across retries", %{pk: pk} do
      now = System.os_time(:millisecond)
      events = [kpk_event(now - 5_000)]

      assert kpk(events, pk, sent_at: now - 200).status == 200
      first = rows()
      retry()
      assert kpk(events, pk, sent_at: now - 900).status == 200

      assert ts(first) == now - 5_000
      assert ts(rows()) == ts(first)
      assert [{_, %{ts_offset_ms: 0}}] = rows()
    end

    test "a skewed clock is shifted by received_at - sent_at, on both formats", %{pk: pk} do
      now = System.os_time(:millisecond)
      # the client clock is 1 h behind
      sent = now - 3_600_000
      t0 = System.os_time(:millisecond)
      assert kpk([kpk_event(sent - 1000)], pk, sent_at: sent).status == 200

      assert json(
               %{
                 "sent_at" => sent,
                 "events" => [%{"event" => "x", "anonymous_id" => "a", "ts" => sent - 1000}]
               },
               pk
             ).status == 200

      t1 = System.os_time(:millisecond)

      for {ev, cols} <- rows() do
        assert cols.ts_offset_ms in (t0 - sent)..(t1 - sent)
        assert elem(ev, 1) == sent - 1000 + cols.ts_offset_ms
      end
    end

    test "an event without ts is sent_at, corrected to the receive time", %{pk: pk} do
      sent = System.os_time(:millisecond) - 3_600_000

      assert json(
               %{"sent_at" => sent, "events" => [%{"event" => "x", "anonymous_id" => "a"}]},
               pk
             ).status == 200

      [{ev, cols}] = rows()
      assert elem(ev, 1) == sent + cols.ts_offset_ms
    end

    test "trust_timestamps from a server key and /import skip the correction; from a public key it is ignored",
         %{pk: pk, sk: sk} do
      sent = System.os_time(:millisecond) - 3_600_000
      event = %{"event" => "x", "anonymous_id" => "a", "ts" => sent}
      body = %{"sent_at" => sent, "trust_timestamps" => true, "events" => [event]}

      assert json(body, sk).status == 200
      assert ts(rows()) == sent
      retry()
      assert json(Map.delete(body, "trust_timestamps"), sk, "/i/v1/import").status == 200
      assert ts(rows()) == sent
      retry()
      assert json(body, pk).status == 200
      assert ts(rows()) > sent + 3_000_000
    end
  end

  test "events older than the env's retention are dropped with too_old", %{sk: sk} do
    now = System.os_time(:millisecond)

    events = [
      %{"event" => "old", "anonymous_id" => "a", "ts" => now - 31 * 86_400_000},
      %{"event" => "ok", "anonymous_id" => "a", "ts" => now - 29 * 86_400_000}
    ]

    conn = json(%{"events" => events}, sk)
    assert %{"accepted" => 1, "warnings" => %{"too_old" => 1}} = Jason.decode!(conn.resp_body)
    assert [{ev, %{retention_days: 30}}] = rows()
    assert elem(ev, 0) == "ok"
  end

  describe "end to end into ClickHouse" do
    setup do
      Application.put_env(:ket, :stub_geo, %{
        {127, 0, 0, 1} => %{country_code: "DE", region: "Berlin", city: "Berlin"}
      })

      Application.put_env(:ket, :stub_ua, %{
        "UA-test" => %{
          browser: "Firefox",
          browser_version: "140",
          os: "Linux",
          os_version: nil,
          device_type: "phablet"
        }
      })

      :ok
    end

    test "KPK and JSON store the same enriched row", %{pk: pk, env: env} do
      now = System.os_time(:millisecond)

      props = %{
        "$current_url" => "https://shop.example/p/a?utm_source=news&gclid=g1",
        "$referrer" => "https://www.google.com/search?q=ket",
        "$lib" => "web",
        "$ip" => "198.51.100.7",
        "plan" => "pro"
      }

      kpk_conn = kpk([kpk_event(now - 1000, props)], pk, sent_at: now)
      assert %{"warnings" => %{"unknown_registry_value" => 1}} = Jason.decode!(kpk_conn.resp_body)
      retry_rows = rows()
      retry()

      event = %{"event" => "x", "anonymous_id" => "a", "ts" => now - 1000, "properties" => props}
      assert json(%{"sent_at" => now, "events" => [event]}, pk).status == 200

      for {via, wal} <- [kpk: retry_rows, json: rows()] do
        {n, data} = Rows.encode(:events, env.id, wal)
        assert n == 1

        :ok =
          Ket.CH.insert_rowbinary("events", Rows.columns(:events), data,
            conn: @pool,
            settings: Rows.settings(:events)
          )

        [{ev, _}] = wal
        uuid = Ecto.UUID.cast!(elem(ev, 7))

        %{rows: [row]} =
          Ch.query!(
            @pool,
            "SELECT host, pathname, url, utm_source, referrer, referring_domain, lib, country_code, city, browser, os, " <>
              "device_type, toString(ip), retention_days, toString(properties.plan), " <>
              "toString(properties.`$gclid`), toString(properties) FROM events WHERE uuid = '#{uuid}'"
          )

        [props_text | values] = Enum.reverse(row)

        assert Enum.reverse(values) == [
                 "shop.example",
                 "/p/a",
                 "https://shop.example/p/a?utm_source=news&gclid=g1",
                 "news",
                 "https://www.google.com/search?q=ket",
                 "www.google.com",
                 "web",
                 "DE",
                 "Berlin",
                 "Firefox",
                 "Linux",
                 "phablet",
                 # a publishable key's $ip is ignored: the socket peer, truncated to /24
                 "::ffff:127.0.0.0",
                 30,
                 "pro",
                 "g1"
               ],
               "#{via}"

        refute props_text =~ "198.51.100.7"
        refute props_text =~ "current_url"
      end
    end
  end
end
