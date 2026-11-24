defmodule KetWeb.Edge.EnvelopeTest do
  # shares the key cache, the edge ETS tables, the spool counter and the in-memory WAL: not async
  use Ket.RepoCase, async: false

  import Plug.Conn
  import Plug.Test

  alias Ket.Crashes.Spool
  alias Ket.Ingest.RateLimit
  alias Ket.{IngestWALMemory, Keys, Tenancy}

  @moduletag :tmp_dir
  @fixtures Path.expand("../fixtures/sentry", __DIR__)
  @sentry "/i/v1/sentry/api/7/envelope/"
  @header ~s({"event_id":"9ec79c33ec9942ab8353589fcb2e04dc","sent_at":"2026-11-21T10:00:00Z"})
  @event ~s({"exception":{"values":[{"type":"TypeError","value":"x is undefined"}]},"user":{"id":"u1"}})

  setup %{tmp_dir: dir} do
    {:ok, org} = Tenancy.create_org(%{slug: "acme", name: "Acme"})
    {:ok, prj} = Tenancy.create_project(%{org_id: org.id, slug: "app", name: "App"})

    env = fn slug, settings ->
      {:ok, env} =
        Tenancy.create_environment(%{
          project_id: prj.id,
          slug: slug,
          name: slug,
          kind: :production,
          settings: settings
        })

      env
    end

    trust = %{"consent" => %{"enforcement" => "trust_sdk"}}
    a = env.("prod", trust)
    b = env.("stage", trust)
    strict = env.("eu", %{"consent" => %{"mode" => "opt_in"}})

    key = fn kind, e ->
      {:ok, k, _} = Keys.issue(%{kind: kind, org_id: org.id, env_id: e.id, name: "#{kind}"})
      k
    end

    IngestWALMemory.reset()
    :ets.delete_all_objects(RateLimit.table())
    :ets.delete_all_objects(:ket_ingest_dedup)

    old = Application.get_env(:ket, :ingest)
    Application.put_env(:ket, :ingest, Keyword.put(old, :wal_dir, dir))
    Spool.reset()

    on_exit(fn ->
      Application.put_env(:ket, :ingest, old)
      Spool.reset()
    end)

    %{
      pk: key.(:pk, a),
      sk: key.(:sk, a),
      pk_b: key.(:pk, b),
      pk_strict: key.(:pk, strict),
      env: a,
      env_b: b,
      dir: dir
    }
  end

  defp post(path, body, headers \\ []) do
    headers
    |> Enum.reduce(conn(:post, path, body), fn {k, v}, c -> put_req_header(c, k, v) end)
    |> KetWeb.PathDispatch.call(KetWeb.PathDispatch.init([]))
  end

  defp envelope(items, header \\ @header), do: Enum.join([header | items], "\n")
  defp body(conn), do: Jason.decode!(conn.resp_body)

  defp records,
    do:
      for({env, entries} <- IngestWALMemory.appended(), {:crash_raw, r} <- entries, do: {env, r})

  defp payload(r), do: r.payload |> :zstd.decompress() |> IO.iodata_to_binary() |> Jason.decode!()

  defp put_ingest(key, value),
    do:
      Application.put_env(
        :ket,
        :ingest,
        Keyword.put(Application.get_env(:ket, :ingest), key, value)
      )

  describe "Sentry SDK envelopes (recorded and hand-built fixtures)" do
    fixtures =
      Path.expand("../fixtures/sentry", __DIR__)
      |> File.ls!()
      |> Enum.filter(&String.ends_with?(&1, ".json"))
      |> Enum.map(&String.replace_suffix(&1, ".json", ""))

    for name <- fixtures do
      test "#{name} through the DSN route", ctx do
        name = unquote(name)
        meta = @fixtures |> Path.join(name <> ".json") |> File.read!() |> Jason.decode!()
        raw = File.read!(Path.join(@fixtures, name <> ".body"))
        fake = "ket_pk_" <> String.duplicate("A", 36)

        # the SDK's own auth mechanism, with a real key
        {path, headers} =
          case meta["headers"]["x-sentry-auth"] do
            nil ->
              q = meta["query"] |> Map.put("sentry_key", ctx.pk) |> URI.encode_query()
              {meta["path"] <> "?" <> q, []}

            auth ->
              {meta["path"], [{"x-sentry-auth", String.replace(auth, fake, ctx.pk)}]}
          end

        headers =
          Enum.to_list(Map.take(meta["headers"], ~w(content-type content-encoding user-agent))) ++
            headers

        conn = post(path, raw, headers)
        assert conn.status == 200, conn.resp_body

        case records() do
          [] ->
            assert name =~ "session"
            assert body(conn) == %{}

          [{env_id, r}] ->
            assert env_id == ctx.env.id
            e = payload(r)
            assert body(conn) == %{"id" => String.replace(e["event_id"], "-", "")}
            assert r.columns.exception_type != "" or e["message"] != nil
            assert r.columns.issue_id == <<0::128>>
            assert r.columns.identity_verified == 0
            assert r.columns.release != ""
            # a spooled attachment per attachment item, fsynced in the WAL dir
            for a <- r.attachments, do: assert(File.regular?(a.path) and a.path =~ ctx.dir)
            assert length(e["attachments"]) == length(r.attachments)
        end
      end
    end

    test "android-attachment spools the screenshot and the log byte for byte", ctx do
      raw = File.read!(Path.join(@fixtures, "android-attachment.body"))
      auth = "Sentry sentry_version=7, sentry_key=" <> ctx.pk
      conn = post(@sentry, raw, [{"x-sentry-auth", auth}])
      assert conn.status == 200, conn.resp_body

      [{_, r}] = records()
      assert [png, log] = r.attachments

      assert {png["name"], png["content_type"], log["name"]} ==
               {"screenshot.png", "image/png", "app.log"}

      assert <<0x89, "PNG", _::binary>> = File.read!(png.path)
      assert byte_size(File.read!(png.path)) == png["size"]
      assert File.read!(log.path) == "10:01:59 I cart: pay tapped\n10:02:00 E cart: npe\n"
    end
  end

  describe "the Ket route" do
    test "ket.crash with an attachment, an unknown item and an invalid session item", ctx do
      crash =
        Jason.encode!(%{
          "timestamp" => System.os_time(:millisecond),
          "platform" => "javascript",
          "exception" => [
            %{
              "type" => "TypeError",
              "value" => "x",
              "stacktrace" => %{"frames" => [%{"function" => "f"}]}
            }
          ],
          "user" => %{"app_user_id" => "u_1", "anonymous_id" => "a_1"},
          "contexts" => %{"os" => %{"name" => "macOS", "version" => "15"}},
          "tags" => %{"route" => "/checkout"}
        })

      body =
        envelope([
          ~s({"type":"ket.crash","length":#{byte_size(crash)}}),
          crash,
          ~s({"type":"attachment","length":4,"filename":"s.txt","content_type":"text/plain"}),
          "a\nb\n",
          ~s({"type":"replay_event"}),
          "{}",
          ~s({"type":"ket.session"}),
          "{}"
        ])

      conn = post("/i/v1/envelope", body, [{"authorization", "Bearer " <> ctx.pk}])
      assert conn.status == 200

      assert body(conn) == %{
               "accepted" => 1,
               "id" => "9ec79c33-ec99-42ab-8353-589fcb2e04dc",
               "duplicate" => false,
               "warnings" => %{"unsupported_item" => 1, "session_dropped" => 1}
             }

      [{_, r}] = records()
      c = r.columns

      assert {c.exception_type, c.platform, c.os, c.os_version} ==
               {"TypeError", "javascript", "macOS", "15"}

      assert c.distinct_id == "u_1" and c.user_id != <<0::128>>
      assert Jason.decode!(c.properties) == %{"route" => "/checkout"}

      assert [%{name: "s.txt", size: 4} = a] =
               Enum.map(r.attachments, &%{name: &1["name"], size: &1["size"], path: &1.path})

      assert File.read!(a.path) == "a\nb\n"
    end

    test "sk traffic is identity_verified", ctx do
      conn =
        post("/i/v1/envelope", envelope([~s({"type":"event"}), @event]), [
          {"authorization", "Bearer " <> ctx.sk}
        ])

      assert body(conn)["accepted"] == 1
      assert [{_, %{columns: %{identity_verified: 1}}}] = records()
    end

    test "malformed JSON in one item drops only that item", ctx do
      bad_report = ~s({"type":"client_report"}\n{"discarded_events":[)

      conn =
        post("/i/v1/envelope", envelope([bad_report, ~s({"type":"event"}), @event]), [
          {"authorization", "Bearer " <> ctx.pk}
        ])

      assert body(conn)["accepted"] == 1

      IngestWALMemory.reset()
      att = ~s({"type":"attachment","length":3,"filename":"x"}\nabc)

      conn =
        post("/i/v1/envelope", envelope([~s({"type":"event"}), "{nope", att]), [
          {"authorization", "Bearer " <> ctx.pk}
        ])

      assert %{"accepted" => 0, "warnings" => %{"invalid_item" => 1, "attachment_dropped" => 1}} =
               body(conn)

      assert records() == []
      # the spooled attachment was removed again
      assert File.ls!(Path.join(ctx.dir, "blobs")) == []
      assert Spool.used() == 0
    end

    test "a deeply nested or huge-valued event is dropped, not a crash of the request", ctx do
      deep = String.duplicate("[", 1_000_000)

      conn =
        post("/i/v1/envelope", envelope([~s({"type":"event"}), deep]), [
          {"authorization", "Bearer " <> ctx.pk}
        ])

      assert %{"accepted" => 0, "warnings" => %{"invalid_item" => 1}} = body(conn)

      wide = "{" <> Enum.map_join(1..60_000, ",", &~s("k#{&1}":[1,2,3])) <> "}"

      conn =
        post("/i/v1/envelope", envelope([~s({"type":"event"}), wide]), [
          {"authorization", "Bearer " <> ctx.pk}
        ])

      assert conn.status == 200
    end

    test "invalid envelopes, codecs and sizes", ctx do
      auth = [{"authorization", "Bearer " <> ctx.pk}]
      assert post("/i/v1/envelope", "not an envelope\n", auth).status == 400
      assert post("/i/v1/envelope", "", auth).status == 400
      assert post("/i/v1/envelope", "x", [{"content-encoding", "br"} | auth]).status == 415
      assert post("/i/v1/envelope", "x", [{"content-encoding", "gzip"} | auth]).status == 400

      conn = post("/i/v1/envelope", "x", [{"content-length", "#{26 * 1024 * 1024}"} | auth])
      assert conn.status == 413

      bomb =
        :zlib.gzip(
          envelope([~s({"type":"x","length":20000000}), String.duplicate("0", 20_000_000)])
        )

      assert post("/i/v1/envelope", bomb, [{"content-encoding", "gzip"} | auth]).status == 413
      assert records() == []
    end

    test "a truncated body keeps the crash before the cut", ctx do
      body =
        envelope([
          ~s({"type":"event"}),
          @event,
          ~s({"type":"attachment","length":99,"filename":"a"}),
          "abc"
        ])

      conn = post("/i/v1/envelope", body, [{"authorization", "Bearer " <> ctx.pk}])
      assert %{"accepted" => 1, "warnings" => %{"truncated" => 1}} = body(conn)
      assert [{_, %{attachments: []}}] = records()
      assert File.ls!(Path.join(ctx.dir, "blobs")) == []
    end

    test "an unavailable WAL is a 503 and the spooled attachments are removed", ctx do
      IngestWALMemory.fail(true)
      att = ~s({"type":"attachment","length":3,"filename":"x"}\nabc)

      conn =
        post("/i/v1/envelope", envelope([~s({"type":"event"}), @event, att]), [
          {"authorization", "Bearer " <> ctx.pk}
        ])

      assert conn.status == 503
      assert get_resp_header(conn, "retry-after") == ["5"]
      assert File.ls!(Path.join(ctx.dir, "blobs")) == []

      IngestWALMemory.fail(false)
      IngestWALMemory.set_pressure(true)

      conn =
        post("/i/v1/envelope", envelope([~s({"type":"event"}), @event]), [
          {"authorization", "Bearer " <> ctx.pk}
        ])

      assert conn.status == 503
    end

    test "attachments past KET_CRASH_SPOOL_MAX_BYTES are dropped, the crash is kept", ctx do
      put_ingest(:crash_spool_max_bytes, 5)
      atts = for n <- ~w(a b), do: ~s({"type":"attachment","length":3,"filename":"#{n}"}\nabc)

      conn =
        post("/i/v1/envelope", envelope([~s({"type":"event"}), @event | atts]), [
          {"authorization", "Bearer " <> ctx.pk}
        ])

      assert %{"accepted" => 1, "warnings" => %{"attachment_dropped" => 1}} = body(conn)
      assert [{_, %{attachments: [%{"name" => "a"}]}}] = records()
      assert Spool.used() == 3
    end

    test "the legacy store endpoint takes a bare (gzipped) event", ctx do
      event = ~s({"event_id":"0123456789abcdef0123456789abcdef","message":"hi"})

      conn =
        post("/i/v1/sentry/api/7/store/?sentry_key=#{ctx.pk}", :zlib.gzip(event), [
          {"content-encoding", "gzip"}
        ])

      assert body(conn) == %{"id" => "0123456789abcdef0123456789abcdef"}
      assert [{_, r}] = records()
      assert payload(r)["message"] == "hi"
    end
  end

  describe "auth, dedupe, rate limits, isolation" do
    test "keys from every place a Sentry SDK puts them, or the envelope dsn", ctx do
      ev = fn id -> envelope([~s({"type":"event"}), ~s({"event_id":"#{id}"})], "{}") end
      id = fn n -> String.pad_leading("#{n}", 32, "0") end

      ok = [
        {@sentry <> "?sentry_key=" <> ctx.pk, []},
        {@sentry,
         [{"x-sentry-auth", "Sentry sentry_version=7,sentry_client=x/1,sentry_key=#{ctx.pk}"}]},
        {"/i/v1/envelope?api_key=" <> ctx.pk, []},
        {"/i/v1/envelope?k=" <> ctx.pk, []},
        {"/i/v1/envelope", [{"authorization", "Bearer " <> ctx.pk}]}
      ]

      for {{path, headers}, n} <- Enum.with_index(ok, 1) do
        assert post(path, ev.(id.(n)), headers).status == 200, path
      end

      dsn = ~s({"dsn":"https://#{ctx.pk}@ket.example/i/v1/sentry/7"})
      conn = post(@sentry, envelope([~s({"type":"event"}), ~s({"event_id":"#{id.(9)}"})], dsn))
      assert conn.status == 200
      assert length(records()) == 6
    end

    test "missing and invalid keys are 401" do
      assert post(@sentry, envelope([~s({"type":"event"}), @event])).status == 401
      assert post(@sentry <> "?sentry_key=ket_pk_nope", "").status == 401
      assert post(@sentry, "", [{"x-sentry-auth", "Sentry sentry_key=bad"}]).status == 401

      dsn = ~s({"dsn":"https://ket_pk_#{String.duplicate("B", 36)}@ket.example/i/v1/sentry/7"})
      assert post(@sentry, envelope([~s({"type":"event"}), @event], dsn)).status == 401
      assert post(@sentry, envelope([], ~s({"dsn":42}))).status == 401
      assert records() == []
    end

    test "a retried event_id is acknowledged once", ctx do
      body = envelope([~s({"type":"event"}), @event])

      for _ <- 1..3 do
        conn = post(@sentry <> "?sentry_key=" <> ctx.pk, body)
        assert body(conn) == %{"id" => "9ec79c33ec9942ab8353589fcb2e04dc"}
      end

      assert length(records()) == 1
      conn = post("/i/v1/envelope", body, [{"authorization", "Bearer " <> ctx.pk}])
      assert %{"accepted" => 0, "duplicate" => true} = body(conn)

      # the same id in another env is another crash
      assert post("/i/v1/envelope", body, [{"authorization", "Bearer " <> ctx.pk_b}]).status ==
               200

      assert length(records()) == 2
    end

    test "the crash bucket is per env and answers the Sentry rate-limit headers", ctx do
      put_ingest(:rates, %{crash: {1, 2}})

      ev = fn n ->
        envelope(
          [~s({"type":"event"}), ~s({"event_id":"#{String.pad_leading("#{n}", 32, "0")}"})],
          "{}"
        )
      end

      assert post(@sentry <> "?sentry_key=" <> ctx.pk, ev.(1)).status == 200
      assert post(@sentry <> "?sentry_key=" <> ctx.pk, ev.(2)).status == 200
      conn = post(@sentry <> "?sentry_key=" <> ctx.pk, ev.(3))
      assert conn.status == 429
      assert get_resp_header(conn, "retry-after") == ["1"]
      assert get_resp_header(conn, "x-sentry-rate-limits") == ["1::project"]

      # a dsn-authenticated request is limited too, before its items are read
      dsn = ~s({"dsn":"https://#{ctx.pk}@ket.example/i/v1/sentry/7"})
      assert post(@sentry, envelope([~s({"type":"event"}), @event], dsn)).status == 429

      # another env has its own bucket
      assert post(@sentry <> "?sentry_key=" <> ctx.pk_b, ev.(4)).status == 200
    end

    test "the key decides the env, not the envelope dsn", ctx do
      dsn = ~s({"dsn":"https://#{ctx.pk}@ket.example/i/v1/sentry/7"})

      conn =
        post(@sentry <> "?sentry_key=" <> ctx.pk_b, envelope([~s({"type":"event"}), @event], dsn))

      assert conn.status == 200
      assert [{env_id, _}] = records()
      assert env_id == ctx.env_b.id
    end

    test "consent: an opt_in env strips identifiers unless the envelope carries the analytics grant",
         ctx do
      ev = ~s({"user":{"id":"u_9"},"session_id":"0193f1c2-0000-7000-8000-000000000000"})

      post(@sentry <> "?sentry_key=" <> ctx.pk_strict, envelope([~s({"type":"event"}), ev], "{}"))
      [{_, r}] = records()
      assert r.columns.distinct_id == "" and r.columns.user_id == <<0::128>>
      assert payload(r)["user"] == %{"app_user_id" => nil, "anonymous_id" => nil}
      assert payload(r)["session_id"] == nil

      IngestWALMemory.reset()
      # PRESENT | analytics (06 §5.3.2)
      post(
        @sentry <> "?sentry_key=" <> ctx.pk_strict,
        envelope([~s({"type":"event"}), ev], ~s({"consent":16385}))
      )

      [{_, r}] = records()
      assert r.columns.distinct_id == "u_9"
    end

    test "CORS: preflight allows the Sentry headers, responses expose the rate-limit headers",
         ctx do
      conn = conn(:options, @sentry) |> KetWeb.PathDispatch.call(KetWeb.PathDispatch.init([]))
      assert conn.status == 204
      assert hd(get_resp_header(conn, "access-control-allow-headers")) =~ "x-sentry-auth"
      conn = post(@sentry <> "?sentry_key=" <> ctx.pk, envelope([]))
      assert hd(get_resp_header(conn, "access-control-expose-headers")) =~ "x-sentry-rate-limits"
      assert get_resp_header(conn, "access-control-allow-origin") == ["*"]
    end
  end
end
