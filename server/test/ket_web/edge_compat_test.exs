defmodule KetWeb.Edge.CompatTest do
  # realistic PostHog and Segment SDK payloads through the edge (02 §5.1); shares the edge ETS tables and the
  # in-memory WAL with the node: not async
  use Ket.RepoCase, async: false

  import Plug.Conn
  import Plug.Test

  alias Ket.Fixtures.KPK
  alias Ket.Ingest.RateLimit
  alias Ket.{IngestWALMemory, Keys, Tenancy}

  @fixtures Path.expand("../fixtures/compat", __DIR__)

  setup do
    {:ok, org} = Tenancy.create_org(%{slug: "acme", name: "Acme"})
    {:ok, prj} = Tenancy.create_project(%{org_id: org.id, slug: "app", name: "App"})

    {:ok, env} =
      Tenancy.create_environment(%{
        project_id: prj.id,
        slug: "prod",
        name: "P",
        kind: :production,
        settings: %{"consent" => %{"enforcement" => "trust_sdk"}}
      })

    {:ok, pk, _} = Keys.issue(%{kind: :pk, org_id: org.id, env_id: env.id, name: "pk"})
    {:ok, sk, _} = Keys.issue(%{kind: :sk, org_id: org.id, env_id: env.id, name: "sk"})

    IngestWALMemory.reset()
    :ets.delete_all_objects(RateLimit.table())
    :ets.delete_all_objects(:ket_ingest_dedup)

    %{pk: pk, sk: sk}
  end

  defp fixture(name, key),
    do: @fixtures |> Path.join(name) |> File.read!() |> String.replace("__KEY__", key)

  defp call(path, body, headers) do
    headers
    |> Enum.reduce(conn(:post, path, body), fn {k, v}, c -> put_req_header(c, k, v) end)
    |> KetWeb.PathDispatch.call(KetWeb.PathDispatch.init([]))
  end

  defp body(conn), do: Jason.decode!(conn.resp_body)
  # the WAL rows are `{event, enrichment columns}`
  defp appended,
    do:
      IngestWALMemory.appended()
      |> Enum.flat_map(&elem(&1, 1))
      |> Enum.map(fn
        {ev, %{}} -> ev
        ev -> ev
      end)

  defp props(ev), do: :json.decode(elem(ev, 8))

  # the enrichment columns of an appended event (promoted keys left its properties)
  defp cols(ev) do
    hd(
      for {_, rows} <- IngestWALMemory.appended(),
          {e, c} <- rows,
          elem(e, 7) == elem(ev, 7),
          do: c
    )
  end

  defp ids(ev), do: {elem(ev, 0), elem(ev, 2), elem(ev, 3)}

  test "posthog-js: a gzipped array to /e/ with the token in the properties", %{pk: pk} do
    gz = :zlib.gzip(fixture("posthog_js_e.json", pk))

    conn =
      call("/i/v1/compat/posthog/e/?compression=gzip-js&ver=1.194.3&_=1795251600200", gz, [
        {"content-type", "text/plain"}
      ])

    assert %{"accepted" => 3, "rejected" => []} = body(conn)
    [view, identify, checkout] = appended()

    assert [
             {"$pageview", "019aa5c2-0000-7000-8000-00000000a001", nil},
             {"$identify", "019aa5c2-0000-7000-8000-00000000a001", "user_42"},
             {"checkout_started", nil, "user_42"}
           ] == Enum.map([view, identify, checkout], &ids/1)

    assert KPK.uuid_string(elem(view, 7)) == "019aa5c2-3c4d-7e5f-8a9b-0c1d2e3f4a5b"
    assert KPK.uuid_string(elem(view, 4)) == "019aa5c2-1111-7111-8111-111111111111"
    assert cols(view).url =~ "/pricing"
    refute Map.has_key?(props(view), "token")
    assert :json.decode(elem(identify, 9)) == %{"email" => "ada@example.com", "plan" => "pro"}
    assert :json.decode(elem(identify, 10)) == %{"$initial_referrer" => "$direct"}
    assert elem(checkout, 12) == [{"company", "acme-inc"}]
    assert props(checkout)["items"] == [%{"sku" => "A1", "qty" => 2}]
  end

  test "posthog-python / posthog-node /batch/: top-level $set, server ids are app users", %{
    pk: pk
  } do
    conn = call("/i/v1/compat/posthog/batch/", fixture("posthog_server_batch.json", pk), [])
    assert %{"accepted" => 3, "rejected" => []} = body(conn)
    [identify, order, renewed] = appended()

    assert [
             {"$identify", nil, "user_7"},
             {"order_completed", nil, "user_7"},
             {"subscription_renewed", nil, "1007"}
           ] == Enum.map([identify, order, renewed], &ids/1)

    assert :json.decode(elem(identify, 9)) == %{"name" => "Grace", "role" => "admin"}
    assert elem(order, 12) == [{"company", "acme"}]
  end

  describe "clock skew from the compat send time" do
    defp iso(ms), do: ms |> DateTime.from_unix!(:millisecond) |> DateTime.to_iso8601()

    # the client clock is 1 h behind: every event is shifted by received_at - sent_at (rounded to seconds)
    defp assert_shifted(sent) do
      [ev] = appended()
      off = cols(ev).ts_offset_ms
      assert off in 3_598_000..3_602_000
      assert elem(ev, 1) == sent - 1000 + off
    end

    test "posthog sent_at, posthog-js ?_= and Segment sentAt", %{pk: pk} do
      sent = System.os_time(:millisecond) - 3_600_000
      ev = %{"event" => "x", "distinct_id" => "u1", "timestamp" => iso(sent - 1000)}

      raw = Jason.encode!(%{"api_key" => pk, "sent_at" => iso(sent), "batch" => [ev]})
      assert %{"accepted" => 1} = body(call("/i/v1/compat/posthog/batch/", raw, []))
      assert_shifted(sent)

      IngestWALMemory.reset()
      raw = Jason.encode!([Map.put(ev, "properties", %{"token" => pk})])
      assert %{"accepted" => 1} = body(call("/i/v1/compat/posthog/e/?_=#{sent}", raw, []))
      assert_shifted(sent)

      IngestWALMemory.reset()

      raw =
        Jason.encode!(%{
          "writeKey" => pk,
          "event" => "x",
          "anonymousId" => "a1",
          "timestamp" => iso(sent - 1000),
          "sentAt" => iso(sent)
        })

      assert %{"accepted" => 1} = body(call("/i/v1/compat/segment/v1/track", raw, []))
      assert_shifted(sent)
    end
  end

  test "Segment fixture accepted: analytics.js track with the writeKey in the body", %{pk: pk} do
    raw = fixture("segment_analytics_js_track.json", pk)
    conn = call("/i/v1/compat/segment/v1/t", raw, [{"content-type", "text/plain"}])
    assert %{"accepted" => 1, "rejected" => []} = body(conn)
    [ev] = appended()

    assert ids(ev) == {"Signup Clicked", "5d4c3b2a-1f0e-4d9c-8b7a-6f5e4d3c2b1a", nil}
    p = props(ev)
    assert cols(ev).url == "https://shop.example.com/pricing?utm_source=google"
    assert cols(ev).pathname == "/pricing"
    assert cols(ev).lib == "analytics.js"
    assert p["plan"] == "pro"

    # the ajs- messageId is not a UUID: a retry maps it to the same uuid
    IngestWALMemory.reset()
    assert %{"accepted" => 1} = body(call("/i/v1/compat/segment/v1/track", raw, []))
    assert [again] = appended()
    assert <<_::128>> = elem(ev, 7)
    assert elem(again, 7) == elem(ev, 7)
  end

  test "Segment fixture accepted: analytics-node batch with Basic auth", %{sk: sk} do
    raw = fixture("segment_node_batch.json", sk)

    conn =
      call("/i/v1/compat/segment/v1/batch", raw, [
        {"authorization", "Basic " <> Base.encode64(sk <> ":")},
        {"content-type", "application/json"}
      ])

    assert %{"accepted" => 6, "rejected" => []} = body(conn)
    events = appended()

    assert [
             "$identify",
             "Order Completed",
             "$pageview",
             "$screen",
             "$groupidentify",
             "$create_alias"
           ] ==
             Enum.map(events, &elem(&1, 0))

    [identify, order, page, screen, group, alias_ev] = events
    assert ids(identify) == {"$identify", nil, "user_42"}
    assert :json.decode(elem(identify, 9)) == %{"email" => "ada@example.com", "plan" => "pro"}
    assert props(order)["revenue"] == 99.9
    assert cols(order).lib == "@segment/analytics-node"
    assert ids(page) == {"$pageview", "anon-1", nil}
    assert cols(page).url == "https://shop.example.com/"
    assert cols(screen).screen_name == "Checkout"
    assert props(group)["$group_key"] == "acme-inc"
    assert props(alias_ev)["$previous_id"] == "anon-1"
    assert events |> Enum.map(&elem(&1, 7)) |> Enum.uniq() |> length() == 6
  end
end
