defmodule KetWeb.Edge.RouterTest do
  # shares the key cache, the edge ETS tables and the in-memory WAL with the whole node: not async
  use Ket.RepoCase, async: false

  import Plug.Conn
  import Plug.Test

  alias Ket.Fixtures.KPK
  alias Ket.Ingest.RateLimit
  alias Ket.{IngestWALMemory, Keys, Tenancy}

  @vectors Path.expand("../../../packages/wire/vectors", __DIR__)
  @kpk "application/vnd.ket.kpk"
  # a client ts inside the default 365-day retention
  @ts System.os_time(:millisecond) - 86_400_000

  setup do
    {:ok, org} = Tenancy.create_org(%{slug: "acme", name: "Acme"})
    {:ok, prj} = Tenancy.create_project(%{org_id: org.id, slug: "app", name: "App"})

    {:ok, env} =
      Tenancy.create_environment(%{
        project_id: prj.id,
        slug: "prod",
        name: "P",
        kind: :production,
        # these suites test the wire path; consent enforcement has its own (Ket.Compliance.ConsentTest)
        settings: %{"consent" => %{"enforcement" => "trust_sdk"}}
      })

    {:ok, pk, pk_key} = Keys.issue(%{kind: :pk, org_id: org.id, env_id: env.id, name: "pk"})
    {:ok, sk, _} = Keys.issue(%{kind: :sk, org_id: org.id, env_id: env.id, name: "sk"})

    IngestWALMemory.reset()
    :ets.delete_all_objects(RateLimit.table())
    :ets.delete_all_objects(:ket_ingest_dedup)

    # the fixtures carry fixed timestamps and sent_at: no clock-skew shift (KetWeb.EdgeEnrichTest covers it)
    old = Application.get_env(:ket, :ingest, [])

    Application.put_env(
      :ket,
      :ingest,
      Keyword.put(old, :skew_threshold_ms, 100 * 365 * 86_400_000)
    )

    on_exit(fn -> Application.put_env(:ket, :ingest, old) end)

    %{pk: pk, sk: sk, pk_key: pk_key, env: env, org: org}
  end

  defp call(method, path, body \\ "", headers \\ []) do
    headers
    |> Enum.reduce(conn(method, path, body), fn {k, v}, c -> put_req_header(c, k, v) end)
    |> KetWeb.PathDispatch.call(KetWeb.PathDispatch.init([]))
  end

  defp post(path, body, key, headers) do
    call(:post, path, body, [{"authorization", "Bearer " <> key} | headers])
  end

  defp kpk(frame, key, path \\ "/i/v1/batch"),
    do: post(path, frame, key, [{"content-type", @kpk}])

  defp json(body, key, path \\ "/i/v1/batch", headers \\ []),
    do: post(path, Jason.encode!(body), key, [{"content-type", "application/json"} | headers])

  defp body(conn), do: Jason.decode!(conn.resp_body)

  # events with groups are stored as `{event, group columns}` (Ket.Groups.enrich/2); compare the events
  defp appended,
    do:
      IngestWALMemory.appended()
      |> Enum.flat_map(&elem(&1, 1))
      |> Enum.map(fn
        {ev, %{}} -> ev
        ev -> ev
      end)

  # a decoded event with its JSON texts decoded, so the two paths compare by value
  defp comparable(
         {name, ts, anon, app, ses, _ctx_idx, consent, uuid, props, set, once, unset, groups,
          verified}
       ) do
    dec = fn j -> j && :json.decode(j) end

    {name, ts, anon, app, ses, consent, uuid, dec.(props), dec.(set), dec.(once), unset,
     Enum.sort(groups), verified}
  end

  describe "golden vectors" do
    files = @vectors |> File.ls!() |> Enum.filter(&String.ends_with?(&1, ".json")) |> Enum.sort()

    for file <- files do
      v = @vectors |> Path.join(file) |> File.read!() |> Jason.decode!()

      case v do
        %{"kind" => "reject", "error" => error} ->
          {status, code} =
            case error do
              "body_too_large" -> {413, "payload_too_large"}
              e when e in ~w(unsupported_codec unsupported_dict) -> {415, e}
              e -> {400, e}
            end

          test "reject #{file} is #{status} #{code}", %{sk: sk} do
            kpk =
              File.read!(
                Path.join(@vectors, unquote(String.replace_suffix(file, ".json", ".kpk")))
              )

            conn = kpk(kpk, sk)
            assert {conn.status, body(conn)["code"]} == {unquote(status), unquote(code)}
            assert IngestWALMemory.appended() == []
          end

        %{"expected" => %{"batch_id" => batch_id}} ->
          test "KPK and JSON produce identical events for #{file}", %{sk: sk} do
            v = @vectors |> Path.join(unquote(file)) |> File.read!() |> Jason.decode!()

            kpk =
              File.read!(
                Path.join(@vectors, unquote(String.replace_suffix(file, ".json", ".kpk")))
              )

            conn = kpk(kpk, sk)
            assert conn.status == 200, conn.resp_body
            via_kpk = appended()

            IngestWALMemory.reset()
            :ets.delete_all_objects(:ket_ingest_dedup)

            # encode vectors replay their input (derived uuids included), decode vectors their expected events
            events =
              case v do
                %{"input" => %{"events" => events}} ->
                  events

                %{"expected" => %{"events" => events}} ->
                  Enum.map(events, &Map.delete(&1, "context"))
              end

            conn = json(%{"batch_id" => unquote(batch_id), "events" => events}, sk)
            assert conn.status == 200, conn.resp_body
            via_json = appended()

            assert Enum.map(via_json, &comparable/1) == Enum.map(via_kpk, &comparable/1)
            assert body(conn)["accepted"] == length(via_kpk)
          end

        _ ->
          :ok
      end
    end
  end

  test "KPK responses carry accepted, rejected and the decoder's warnings", %{sk: sk} do
    path = Path.join(@vectors, "0013-missing-distinct-id.kpk")
    conn = kpk(File.read!(path), sk)

    assert %{"accepted" => 1, "rejected" => [], "duplicate" => false, "warnings" => warnings} =
             body(conn)

    # the vector's fixed timestamp ages past the 7-day mark, which adds the edge's old_timestamp
    assert Map.delete(warnings, "old_timestamp") == %{"missing_distinct_id" => 1}
  end

  test "KPK: an event's groups reach the WAL as group_<i> columns of the project's types", %{
    sk: sk
  } do
    kpk = File.read!(Path.join(@vectors, "0007-value-types.kpk"))
    assert kpk(kpk, sk).status == 200

    stored = IngestWALMemory.appended() |> Enum.flat_map(&elem(&1, 1))
    assert {_ev, %{group_0: "acme", group_1: "core"}} = Enum.find(stored, &match?({_, %{}}, &1))
  end

  describe "auth" do
    test "missing, malformed, unknown and revoked keys are 401", %{pk: pk, pk_key: key} do
      frame = KPK.frame(KPK.web_events(1))

      assert call(:post, "/i/v1/batch", frame, [{"content-type", @kpk}]).status == 401
      assert kpk(frame, "nope").status == 401
      assert kpk(frame, "ket_pk_" <> String.duplicate("0", 36)).status == 401

      assert kpk(frame, pk).status == 200
      :ok = Keys.revoke(key.id)
      conn = kpk(frame, pk)
      assert {conn.status, body(conn)["code"]} == {401, "unauthenticated"}
      assert IngestWALMemory.appended() |> length() == 1
    end

    test "the key may come as ?k= for beacons", %{pk: pk} do
      conn =
        call(:post, "/i/v1/batch?k=#{pk}", KPK.frame(KPK.web_events(2)), [{"content-type", @kpk}])

      assert conn.status == 200
    end

    test "a key that is not pk or sk is refused", %{env: env, org: org, pk: pk} do
      {:ok, vk, _} = Keys.issue(%{kind: :vk, org_id: org.id, env_id: env.id, name: "vk"})
      assert kpk(KPK.frame(KPK.web_events(1)), vk).status == 401
      assert kpk(KPK.frame(KPK.web_events(1)), pk).status == 200
    end

    test "import needs a secret key", %{pk: pk, sk: sk} do
      event = %{"event" => "old", "anonymous_id" => "a", "ts" => 1_700_000_000_000}
      assert json(%{"events" => [event]}, pk, "/i/v1/import").status == 403
      assert json(%{"events" => [event]}, sk, "/i/v1/import").status == 200
    end
  end

  describe "rate limit" do
    setup do
      old = Application.get_env(:ket, :ingest)
      rates = %{pk: {5, 5}, sk: {5, 5}, ip: {1000, 1000}}
      Application.put_env(:ket, :ingest, Keyword.put(old, :rates, rates))
      on_exit(fn -> Application.put_env(:ket, :ingest, old) end)
    end

    test "an event costs a token; an empty bucket is 429 with Retry-After", %{pk: pk} do
      assert kpk(KPK.frame(KPK.web_events(5)), pk).status == 200

      conn = kpk(KPK.frame(KPK.web_events(1), batch_id: <<1::128>>), pk)
      assert {conn.status, body(conn)["code"]} == {429, "rate_limited"}
      assert [retry] = get_resp_header(conn, "retry-after")
      assert String.to_integer(retry) >= 1
      assert length(appended()) == 5
    end

    test "a batch larger than the burst takes the whole bucket", %{sk: sk} do
      assert kpk(KPK.frame(KPK.web_events(8)), sk).status == 200
    end

    test "import gets no burst", %{sk: sk} do
      Application.put_env(
        :ket,
        :ingest,
        Keyword.put(Application.get_env(:ket, :ingest), :rates, %{sk: {2, 100}})
      )

      events = for i <- 1..3, do: %{"event" => "e#{i}", "anonymous_id" => "a", "ts" => @ts}

      # three events cost min(3, rate 2) = 2 with no burst, so the second import finds the bucket empty
      assert json(%{"events" => events}, sk, "/i/v1/import").status == 200
      assert json(%{"events" => events}, sk, "/i/v1/import").status == 429
    end

    test "per-IP limit applies to pk only, and trusted proxies use X-Forwarded-For", %{
      pk: pk,
      sk: sk
    } do
      old = Application.get_env(:ket, :ingest)

      Application.put_env(
        :ket,
        :ingest,
        old
        |> Keyword.put(:rates, %{pk: {1000, 1000}, sk: {1000, 1000}, ip: {2, 2}})
        |> Keyword.put(:trusted_proxies, ["127.0.0.1"])
      )

      xff = fn ip -> [{"content-type", @kpk}, {"x-forwarded-for", ip}] end
      frame = KPK.frame(KPK.web_events(2))
      assert post("/i/v1/batch", frame, pk, xff.("9.9.9.9")).status == 200

      assert post(
               "/i/v1/batch",
               KPK.frame(KPK.web_events(1), batch_id: <<2::128>>),
               pk,
               xff.("9.9.9.9")
             ).status == 429

      assert post(
               "/i/v1/batch",
               KPK.frame(KPK.web_events(1), batch_id: <<3::128>>),
               pk,
               xff.("8.8.8.8")
             ).status == 200

      assert post(
               "/i/v1/batch",
               KPK.frame(KPK.web_events(2), batch_id: <<4::128>>),
               sk,
               xff.("9.9.9.9")
             ).status == 200
    end
  end

  describe "body limits and encodings" do
    test "a body over 1 MiB is 413", %{sk: sk} do
      conn =
        post("/i/v1/batch", :binary.copy("x", 1_048_577), sk, [
          {"content-type", "application/json"}
        ])

      assert {conn.status, body(conn)["code"]} == {413, "payload_too_large"}

      big = [{"content-length", "2000000"}, {"content-type", "application/json"}]
      assert post("/i/v1/batch", "{}", sk, big).status == 413
    end

    test "gzip and zstd JSON bodies are inflated within the 4 MiB bound", %{sk: sk} do
      b = %{
        "batch_id" => "019aa0f1-2c3d-7a11-9b22-334455667788",
        "events" => [%{"event" => "x", "anonymous_id" => "a", "ts" => @ts}]
      }

      raw = Jason.encode!(b)

      assert post("/i/v1/batch", :zlib.gzip(raw), sk, [{"content-encoding", "gzip"}]).status ==
               200

      IngestWALMemory.reset()
      :ets.delete_all_objects(:ket_ingest_dedup)
      zstd = IO.iodata_to_binary(:zstd.compress(raw))
      assert post("/i/v1/batch", zstd, sk, [{"content-encoding", "zstd"}]).status == 200

      bomb = :zlib.gzip(:binary.copy("a", 5 * 1024 * 1024))
      assert post("/i/v1/batch", bomb, sk, [{"content-encoding", "gzip"}]).status == 413

      conn = post("/i/v1/batch", raw, sk, [{"content-encoding", "br"}])
      assert {conn.status, body(conn)["code"]} == {415, "unsupported_codec"}
    end

    test "malformed JSON is 400 invalid_frame, deep nesting is 413 and does not hurt the node",
         %{sk: sk} do
      assert body(post("/i/v1/batch", "{not json", sk, []))["code"] == "invalid_frame"
      assert post("/i/v1/batch", "[]", sk, []).status == 400
      assert post("/i/v1/batch", ~s({"events": []}), sk, []).status == 400

      deep = :binary.copy("[", 500_000) <> :binary.copy("]", 500_000)

      assert post(
               "/i/v1/batch",
               ~s({"events": [{"event": "x", "properties": {"d": #{deep}}}]}),
               sk,
               []
             ).status == 413
    end

    test "more than 1000 events is 400 batch_too_large", %{sk: sk} do
      events = for _ <- 1..1001, do: %{"event" => "x", "anonymous_id" => "a"}
      conn = json(%{"events" => events}, sk)
      assert {conn.status, body(conn)["code"]} == {400, "batch_too_large"}
    end
  end

  describe "per-event limits are warnings and rejections" do
    test "the rest of the batch is accepted", %{sk: sk} do
      many = for i <- 1..600, into: %{}, do: {"k#{i}", i}
      deep = Enum.reduce(1..10, 1, fn _, acc -> [acc] end)

      events = [
        %{"event" => "ok", "anonymous_id" => "a", "ts" => @ts},
        %{"event" => String.duplicate("n", 201), "anonymous_id" => "a", "ts" => @ts},
        %{"event" => "who", "anonymous_id" => String.duplicate("i", 201), "ts" => @ts},
        %{"event" => "nobody", "ts" => @ts},
        %{"anonymous_id" => "a"},
        %{"event" => "bad_ts", "anonymous_id" => "a", "ts" => "yesterday"},
        %{
          "event" => "huge",
          "anonymous_id" => "a",
          "ts" => @ts,
          "properties" => %{
            "a" => String.duplicate("x", 60_000),
            "b" => String.duplicate("y", 60_000),
            "c" => String.duplicate("z", 60_000),
            "d" => String.duplicate("w", 60_000),
            "e" => String.duplicate("v", 60_000)
          }
        },
        %{"event" => "many", "anonymous_id" => "a", "ts" => @ts, "properties" => many},
        %{
          "event" => "long",
          "anonymous_id" => "a",
          "ts" => @ts,
          "properties" => %{"s" => String.duplicate("é", 40_000), String.duplicate("k", 201) => 1}
        },
        %{"event" => "deep", "anonymous_id" => "a", "ts" => @ts, "properties" => %{"d" => deep}}
      ]

      conn = json(%{"events" => events}, sk)
      assert conn.status == 200

      assert %{"accepted" => 4, "rejected" => rejected, "warnings" => warnings} = body(conn)

      assert rejected == [
               %{"index" => 1, "code" => "name_too_long"},
               %{"index" => 2, "code" => "distinct_id_too_long"},
               %{"index" => 4, "code" => "invalid_event"},
               %{"index" => 5, "code" => "invalid_timestamp"},
               %{"index" => 6, "code" => "event_too_large"}
             ]

      assert %{
               "missing_distinct_id" => 1,
               "properties_truncated" => 1,
               "string_truncated" => 1,
               "key_too_long" => 1,
               "depth_exceeded" => 1
             } = warnings

      [ok, many_ev, long, deep_ev] = appended()
      assert elem(ok, 0) == "ok"
      assert map_size(:json.decode(elem(many_ev, 8))) == 512
      %{"s" => s} = props = :json.decode(elem(long, 8))
      assert byte_size(s) <= 65_536 and String.valid?(s) and map_size(props) == 1
      assert %{"d" => d} = :json.decode(elem(deep_ev, 8))
      assert [text] = List.flatten(d)
      assert is_binary(text)
    end

    test "KPK applies the same value limits as warnings and stores what JSON stores", %{sk: sk} do
      long = "x" <> String.duplicate("é", 35_000)
      key = String.duplicate("k", 201)
      many = for i <- 1..600, into: %{}, do: {"p#{i}", i}
      limited = %{"s" => long, key => 1, "nest" => %{key => 2, "s" => long}}

      events =
        for {p, i} <- Enum.with_index([many, limited]),
            do: %{
              event: "e#{i}",
              ts: System.os_time(:millisecond) - 60_000 + i,
              anonymous_id: "a",
              consent: 0,
              properties: p
            }

      conn = kpk(KPK.frame(events), sk)
      assert conn.status == 200, conn.resp_body
      via_kpk = appended()
      warnings = body(conn)["warnings"]

      assert warnings == %{
               "properties_truncated" => 1,
               "string_truncated" => 2,
               "key_too_long" => 2
             }

      IngestWALMemory.reset()
      :ets.delete_all_objects(:ket_ingest_dedup)

      json_events =
        for e <- events,
            do: %{
              "event" => e.event,
              "ts" => e.ts,
              "anonymous_id" => "a",
              "properties" => e.properties
            }

      conn = json(%{"batch_id" => KPK.uuid_string(KPK.batch_id()), "events" => json_events}, sk)
      assert body(conn)["warnings"] == warnings
      assert Enum.map(appended(), &comparable/1) == Enum.map(via_kpk, &comparable/1)
    end

    # regression: `"set": false` was appended as `false` and crash-looped the events batcher
    test "set and set_once that are not objects are absent", %{pk: pk} do
      events = [
        %{"event" => "x", "anonymous_id" => "a", "set" => false, "set_once" => "s"},
        %{"event" => "y", "anonymous_id" => "a", "set" => [1], "set_once" => true}
      ]

      assert %{"accepted" => 2} = json(%{"events" => events}, pk) |> body()

      assert [
               {_, _, _, _, _, _, _, _, _, nil, nil, _, _, _},
               {_, _, _, _, _, _, _, _, _, nil, nil, _, _, _}
             ] =
               appended()
    end

    test "timestamps are bounded: future is the receive time, past retention is dropped", %{
      sk: sk
    } do
      now = System.os_time(:millisecond)

      events = [
        %{"event" => "future", "anonymous_id" => "a", "ts" => now + 86_400_000},
        %{"event" => "old", "anonymous_id" => "a", "ts" => 1},
        %{"event" => "ok", "anonymous_id" => "a", "ts" => now - 1000}
      ]

      conn = json(%{"events" => events}, sk)
      assert %{"future_timestamp" => 1, "too_old" => 1} = body(conn)["warnings"]
      [future, ok] = appended()

      assert elem(future, 1) in now..System.os_time(:millisecond)
      assert %{"$ts_adjusted" => true} = :json.decode(elem(future, 8))
      assert elem(ok, 1) == now - 1000
    end

    test "a malformed batch_id is a warning, not a failure", %{sk: sk} do
      batch = %{"batch_id" => "nope", "events" => [%{"event" => "x", "anonymous_id" => "a"}]}

      assert %{"accepted" => 1, "warnings" => %{"invalid_batch_id" => 1}} =
               json(batch, sk) |> body()
    end

    test "import takes KPK", %{sk: sk} do
      assert %{"accepted" => 2} =
               KPK.frame(KPK.web_events(2)) |> kpk(sk, "/i/v1/import") |> body()
    end
  end

  describe "dedup keys (02 4.9)" do
    test "a derived uuid is stable across retries and unique within the batch", %{sk: sk} do
      batch = %{
        "batch_id" => "019aa0f1-2c3d-7a11-9b22-334455667788",
        "events" => [
          %{"event" => "a", "anonymous_id" => "x", "ts" => 1_795_168_800_000},
          %{"event" => "b", "anonymous_id" => "x", "ts" => 1_795_168_801_500}
        ]
      }

      assert json(batch, sk).status == 200
      first = appended() |> Enum.map(&elem(&1, 7)) |> Enum.map(&KPK.uuid_string/1)
      # the plan's worked example (02 4.11)
      assert first == [
               "01a1f866-0d00-7a11-9b22-334455667788",
               "01a1f866-12dc-7a11-9b22-334455667789"
             ]
    end

    test "a retried batch_id answers duplicate without a second append", %{sk: sk} do
      batch = %{
        "batch_id" => "019aa0f1-2c3d-7a11-9b22-334455667788",
        "events" => [%{"event" => "a", "anonymous_id" => "x", "ts" => @ts}]
      }

      assert %{"accepted" => 1, "duplicate" => false} = batch |> json(sk) |> body()
      assert body(json(batch, sk)) == %{"accepted" => 0, "duplicate" => true}
      assert length(IngestWALMemory.appended()) == 1

      frame = KPK.frame(KPK.web_events(2), batch_id: <<7::128>>)
      assert body(kpk(frame, sk))["accepted"] == 2
      assert body(kpk(frame, sk)) == %{"accepted" => 0, "duplicate" => true}
    end

    test "events without a uuid or batch_id still get distinct v7 uuids", %{sk: sk} do
      events = for n <- 1..2, do: %{"event" => "e#{n}", "anonymous_id" => "x", "ts" => @ts}
      assert json(%{"events" => events}, sk).status == 200
      assert [<<_::48, 7::4, _::12, 2::2, _::62>> = a, b] = appended() |> Enum.map(&elem(&1, 7))
      assert a != b
    end
  end

  describe "the sink" do
    test "200 only after the WAL acknowledges; a failing sink is 503 and the batch may be retried",
         %{sk: sk} do
      IngestWALMemory.fail(true)
      frame = KPK.frame(KPK.web_events(2), batch_id: <<9::128>>)
      conn = kpk(frame, sk)
      assert {conn.status, body(conn)["code"]} == {503, "unavailable"}
      assert get_resp_header(conn, "retry-after") != []

      IngestWALMemory.fail(false)
      assert %{"accepted" => 2, "duplicate" => false} = frame |> kpk(sk) |> body()
    end

    test "the default sink refuses so no event is acked without durability", %{sk: sk} do
      old = Application.get_env(:ket, :ingest)
      Application.put_env(:ket, :ingest, Keyword.delete(old, :wal))
      on_exit(fn -> Application.put_env(:ket, :ingest, old) end)
      assert kpk(KPK.frame(KPK.web_events(1)), sk).status == 503
    end
  end

  describe "single event, capabilities, CORS, routing" do
    test "POST /i/v1/e takes one event", %{pk: pk} do
      conn =
        json(
          %{"event" => "click", "anonymous_id" => "a", "ts" => "2026-11-20T10:00:01.500Z"},
          pk,
          "/i/v1/e"
        )

      assert %{"accepted" => 1} = body(conn)

      assert [
               {"click", 1_795_168_801_500, "a", nil, nil, nil, 0, _, "{}", nil, nil, [], [],
                false}
             ] =
               appended()
    end

    test "capabilities is public and cacheable" do
      conn = call(:get, "/i/v1/capabilities")
      assert conn.status == 200
      assert get_resp_header(conn, "cache-control") == ["public, max-age=86400"]
      assert %{"kpk_versions" => [1], "max_events" => 1000} = body(conn)
    end

    test "OPTIONS is answered with CORS headers" do
      conn = call(:options, "/i/v1/batch")
      assert conn.status == 204
      assert get_resp_header(conn, "access-control-max-age") == ["86400"]
      assert get_resp_header(conn, "access-control-allow-origin") == ["*"]
    end

    test "prefixes of subsystems that are not built answer a Ket.Error 404" do
      for path <- [
            "/f/v0/x",
            "/c/v0/x",
            "/ofrep/v1/x",
            "/api/v1/x",
            "/"
          ] do
        conn = call(:get, path)
        assert {conn.status, body(conn)["code"]} == {404, "not_found"}, path
        assert ["application/problem+json" <> _] = get_resp_header(conn, "content-type")
      end
    end
  end

  describe "compat endpoints" do
    test "PostHog single, batch and the api_key in the body", %{pk: pk} do
      single = %{
        "api_key" => pk,
        "event" => "purchase",
        "distinct_id" => "anon-1",
        "timestamp" => "2026-11-20T10:00:00.000Z",
        "properties" => %{"plan" => "pro", "$set" => %{"tier" => "gold"}}
      }

      conn =
        call(:post, "/i/v1/compat/posthog/capture", Jason.encode!(single), [
          {"content-type", "application/json"}
        ])

      assert body(conn)["accepted"] == 1

      batch = %{
        "api_key" => pk,
        "batch" => [
          %{
            "event" => "$identify",
            "distinct_id" => "user-9",
            "properties" => %{"$anon_distinct_id" => "anon-1", "$set" => %{"n" => 1}}
          }
        ]
      }

      conn = call(:post, "/i/v1/compat/posthog/batch", Jason.encode!(batch), [])
      assert body(conn)["accepted"] == 1

      assert [
               {"purchase", _, "anon-1", nil, _, _, _, _, props, set, _, _, _, false},
               {"$identify", _, "anon-1", "user-9", _, _, _, _, _, set2, _, _, _, false}
             ] = appended()

      assert :json.decode(props) == %{"plan" => "pro"}
      assert :json.decode(set) == %{"tier" => "gold"}
      assert :json.decode(set2) == %{"n" => 1}

      assert call(
               :post,
               "/i/v1/compat/posthog/e",
               Jason.encode!(%{"event" => "x", "distinct_id" => "a"}),
               []
             ).status == 401
    end

    test "Segment with the sk as the Basic user", %{sk: sk} do
      auth = "Basic " <> Base.encode64(sk <> ":")

      send_segment = fn type, payload ->
        call(:post, "/i/v1/compat/segment/v1/#{type}", Jason.encode!(payload), [
          {"authorization", auth}
        ])
      end

      assert send_segment.("track", %{
               "event" => "Order",
               "userId" => "u1",
               "properties" => %{"n" => 1},
               "messageId" => "019aa0f1-2c3d-7a11-9b22-334455667788"
             }).status == 200

      assert send_segment.("identify", %{"userId" => "u1", "traits" => %{"plan" => "pro"}}).status ==
               200

      assert send_segment.("page", %{
               "anonymousId" => "a1",
               "name" => "Home",
               "properties" => %{"url" => "https://x.dev/"}
             }).status == 200

      batch = %{
        "batch" => [
          %{"type" => "group", "userId" => "u1", "groupId" => "acme", "traits" => %{"n" => 3}},
          %{"type" => "alias", "userId" => "u2", "previousId" => "u1"}
        ]
      }

      assert body(send_segment.("batch", batch))["accepted"] == 2
      assert send_segment.("nonsense", %{}).status == 404

      assert ["Order", "$identify", "$pageview", "$groupidentify", "$create_alias"] ==
               Enum.map(appended(), &elem(&1, 0))

      assert [{_, _, _, "u1", _, _, _, <<_::128>> = uuid, _, _, _, _, _, true} | _] = appended()
      assert KPK.uuid_string(uuid) == "019aa0f1-2c3d-7a11-9b22-334455667788"
    end

    test "PostHog: $is_identified events are the app user; token and numeric ids", %{pk: pk} do
      batch = %{
        "token" => pk,
        "batch" => [
          %{
            "event" => "after",
            "distinct_id" => "alice@x.com",
            "properties" => %{"$is_identified" => true}
          },
          %{"event" => "anon", "distinct_id" => 42}
        ]
      }

      assert %{"accepted" => 2} =
               call(:post, "/i/v1/compat/posthog/batch", Jason.encode!(batch), []) |> body()

      assert [{"after", nil, "alice@x.com"}, {"anon", "42", nil}] ==
               Enum.map(appended(), &{elem(&1, 0), elem(&1, 2), elem(&1, 3)})
    end

    test "Segment batch: a malformed entry keeps its index", %{sk: sk} do
      batch = %{
        "batch" => [
          "junk",
          %{"type" => "nope"},
          %{"type" => "track", "event" => "e", "userId" => 7}
        ]
      }

      conn =
        call(:post, "/i/v1/compat/segment/v1/batch", Jason.encode!(batch), [
          {"authorization", "Basic " <> Base.encode64(sk <> ":")}
        ])

      assert %{"accepted" => 1, "rejected" => rejected} = body(conn)

      assert rejected == [
               %{"index" => 0, "code" => "invalid_event"},
               %{"index" => 1, "code" => "invalid_event"}
             ]

      assert [{"e", nil, "7"}] == Enum.map(appended(), &{elem(&1, 0), elem(&1, 2), elem(&1, 3)})
    end
  end

  describe "identity_verified (01 §4.7)" do
    alias Ket.Fixtures.UserToken

    defp ev(name, user),
      do: %{event: name, ts: 1_795_168_800_000, anonymous_id: "a1", app_user_id: user}

    defp jev(name, user),
      do: %{
        "event" => name,
        "anonymous_id" => "a1",
        "app_user_id" => user,
        "ts" => 1_795_168_800_000
      }

    defp marks, do: Enum.map(appended(), &{elem(&1, 3), elem(&1, 13)})

    test "KPK IDENTITY marks only the events of the user each token proves", %{pk: pk, env: env} do
      events = [ev("a", "alice"), ev("b", "bob"), ev("c", nil), ev("d", "mallory")]
      # bob's entry carries alice's token: it proves nothing for bob
      identity = [{"alice", UserToken.mint(env, "alice")}, {"bob", UserToken.mint(env, "alice")}]

      assert kpk(KPK.frame(events, identity: identity), pk).status == 200

      assert marks() ==
               [{"alice", true}, {"bob", false}, {nil, false}, {"mallory", false}]
    end

    test "the ket-user-token header and the JSON user_token field", %{pk: pk, env: env} do
      events = [jev("x", "alice"), jev("y", "bob")]

      conn =
        json(%{"events" => events}, pk, "/i/v1/batch", [
          {"ket-user-token", UserToken.mint(env, "alice")}
        ])

      assert conn.status == 200
      assert marks() == [{"alice", true}, {"bob", false}]

      IngestWALMemory.reset()
      body = %{"events" => events, "user_token" => UserToken.mint(env, "bob")}
      assert json(body, pk).status == 200
      assert marks() == [{"alice", false}, {"bob", true}]

      # the header also works on KPK and the single-event endpoint
      IngestWALMemory.reset()
      header = [{"content-type", @kpk}, {"ket-user-token", UserToken.mint(env, "bob")}]
      assert post("/i/v1/batch", KPK.frame([ev("k", "bob")]), pk, header).status == 200

      single = Map.put(jev("s", "carol"), "user_token", UserToken.mint(env, "carol"))
      assert json(single, pk, "/i/v1/e").status == 200
      assert marks() == [{"bob", true}, {"carol", true}]
    end

    test "an unverified pk caller acting as another user is kept but unverified", %{
      pk: pk,
      env: env,
      org: org
    } do
      {:ok, prj2} = Tenancy.create_project(%{org_id: org.id, slug: "other", name: "O"})

      {:ok, env2} =
        Tenancy.create_environment(%{
          project_id: prj2.id,
          slug: "p",
          name: "P",
          kind: :production
        })

      identify = fn ->
        Map.merge(jev("$identify", "victim"), %{"set" => %{"plan" => "enterprise"}})
      end

      for token <- [
            nil,
            "garbage",
            UserToken.mint(env, "attacker"),
            UserToken.mint(env, "victim", ttl: 7 * 86_400 + 1),
            UserToken.mint(env, "victim", now: System.os_time(:second) - 90_000),
            UserToken.mint(env2, "victim", kid_in: :none)
          ] do
        IngestWALMemory.reset()
        :ets.delete_all_objects(:ket_ingest_dedup)
        body = %{"events" => [identify.()]}
        body = if token, do: Map.put(body, "user_token", token), else: body
        conn = json(body, pk)
        assert conn.status == 200
        assert body(conn)["accepted"] == 1
        assert marks() == [{"victim", false}]
      end
    end

    test "sk traffic is verified by definition", %{sk: sk} do
      assert json(
               %{"events" => [jev("x", "anyone"), jev("y", nil) |> Map.put("anonymous_id", "z")]},
               sk
             ).status ==
               200

      assert Enum.map(appended(), &elem(&1, 13)) == [true, true]
    end

    test "browsers may send the ket-user-token header (CORS)" do
      conn = call(:options, "/i/v1/batch")
      assert [allowed] = get_resp_header(conn, "access-control-allow-headers")
      assert allowed =~ "ket-user-token"
    end
  end

  test "the public listener serves the router on a port of its choosing" do
    pid =
      start_supervised!(
        {Bandit, plug: KetWeb.PathDispatch, port: 0, ip: :loopback, startup_log: false}
      )

    {:ok, {_, port}} = ThousandIsland.listener_info(pid)

    {:ok, sock} = :gen_tcp.connect(~c"127.0.0.1", port, [:binary, active: false])

    :ok =
      :gen_tcp.send(
        sock,
        "GET /i/v1/capabilities HTTP/1.1\r\nhost: x\r\nconnection: close\r\n\r\n"
      )

    {:ok, resp} = :gen_tcp.recv(sock, 0, 5000)
    assert resp =~ "HTTP/1.1 200"
    assert resp =~ "kpk_versions"
  end
end
