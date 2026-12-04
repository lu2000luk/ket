defmodule Ket.OtelTest do
  # #235 (12 §6.2): the OTLP/HTTP receiver through the real edge (KetWeb.PathDispatch -> KetWeb.Edge.Router), over the
  # node's key cache, rate table, series table and in-memory WAL: not async.
  use Ket.RepoCase, async: false

  import Plug.Conn
  import Plug.Test

  alias Ket.{Actor, Error, IngestWALMemory, Keys, Ops, Tenancy}
  alias Ket.Fixtures.Otlp
  alias Ket.Ingest.{RateLimit, Rows}
  alias Ket.Otel.{Decode, Series}
  alias Ket.Tenancy.{Member, Membership}

  @json "application/json"
  @proto "application/x-protobuf"
  @trace "5b8efff798038103d269b633813fc60c"

  setup do
    {:ok, org} = Tenancy.create_org(%{slug: "acme", name: "Acme"})
    {:ok, prj} = Tenancy.create_project(%{org_id: org.id, slug: "app", name: "App"})

    {:ok, env} =
      Tenancy.create_environment(%{project_id: prj.id, slug: "prod", name: "P", kind: :custom})

    {:ok, pk, _} = Keys.issue(%{kind: :pk, org_id: org.id, env_id: env.id, name: "pk"})
    {:ok, sk, _} = Keys.issue(%{kind: :sk, org_id: org.id, env_id: env.id, name: "sk"})
    owner = Repo.insert!(%Member{email: "o@b.c"})
    Repo.insert!(%Membership{org_id: org.id, member_id: owner.id, role: "owner"})

    IngestWALMemory.reset()
    :ets.delete_all_objects(RateLimit.table())
    if Process.whereis(Series), do: Series.reset(), else: start_supervised!(Series)

    %{
      env: env,
      pk: pk,
      sk: sk,
      owner: %Actor{kind: :member, id: owner.id, org_id: org.id, request_id: "r1"}
    }
  end

  defp send!(signal, key, body, type) do
    headers = [
      {"content-type", type} | if(key, do: [{"authorization", "Bearer " <> key}], else: [])
    ]

    headers
    |> Enum.reduce(conn(:post, "/otlp/v1/#{signal}", body), fn {k, v}, conn ->
      put_req_header(conn, k, v)
    end)
    |> KetWeb.PathDispatch.call(KetWeb.PathDispatch.init([]))
  end

  defp entries, do: IngestWALMemory.appended() |> Enum.flat_map(&elem(&1, 1))

  defp export(signal, key, format, body) do
    IngestWALMemory.reset()
    type = if format == :json, do: @json, else: @proto
    conn = send!(signal, key, body, type)
    assert conn.status == 200, conn.resp_body

    assert [^type | _] =
             get_resp_header(conn, "content-type") |> Enum.map(&hd(String.split(&1, ";")))

    {Decode.decode_response(signal, format, conn.resp_body), entries()}
  end

  defp user(env, kind, id) do
    {:ok, {_, bin}} = env.id |> Ket.ID.derive_user(kind, id) |> Ket.ID.decode()
    bin
  end

  defp settings!(c, params),
    do:
      {:ok, _} =
        Ops.run("otel_settings.update", c.owner, Map.put(params, "env_id", c.env.id))

  test "collector fixtures round-trip for all three signals in protobuf and JSON", c do
    for {signal, n} <- [traces: 3, logs: 2, metrics: 6] do
      {json_resp, json} = export(signal, c.sk, :json, Otlp.json_body(signal))
      {proto_resp, proto} = export(signal, c.sk, :proto, Otlp.proto_body(signal))

      assert json_resp == {0, ""}
      assert proto_resp == {0, ""}
      assert length(json) == n, "#{signal}"
      assert proto == json, "#{signal}: protobuf and JSON give the same rows"

      # every entry encodes into its table's columns
      for e <- json do
        assert {1, _} = Rows.encode(Rows.table(e), c.env.id, [e])
      end
    end
  end

  test "spans: ids, timing, kinds, status, events, links, attributes and user/session linking",
       c do
    {_, entries} = export(:traces, c.sk, :json, Otlp.json_body(:traces))
    spans = Map.new(entries, fn {:otel_span, s} -> {s.name, s} end)

    root = spans["POST /cart/checkout"]
    assert root.trace_id == @trace
    assert root.span_id == "eee19b7ec3c1b174"
    assert root.parent_span_id == ""
    assert root.duration_ns == 250_000_000
    assert root.ts == 1_793_491_200_000
    assert {root.kind, root.status_code} == {2, 1}

    assert {root.service_name, root.scope_name, root.scope_version} ==
             {"checkout", "io.opentelemetry.http", "1.2.0"}

    # enduser.id on the span beats the resource's anonymous id
    assert root.user_id == user(c.env, :app_user, "user-42")
    assert root.distinct_id == "user-42"
    assert root.session_id == Ecto.UUID.dump!("0190c4d2-0000-7000-8000-000000000042")
    assert {root.identity_verified, root.retention_days} == {1, 14}
    assert Jason.decode!(root.resource_attrs)["host.name"] == "web-1"
    assert Jason.decode!(root.attrs)["http.response.status_code"] == 200

    child = spans["charge card"]
    assert {child.parent_span_id, child.kind, child.status_code} == {"eee19b7ec3c1b174", 3, 2}
    assert child.status_message == "card declined"
    assert child.dropped == 2

    assert [%{"name" => "exception", "attributes" => %{"exception.type" => "CardDeclined"}}] =
             Jason.decode!(child.events)

    assert [%{"trace_id" => "0af7651916cd43dd8448eb211c80319c", "span_id" => "b7ad6b7169203331"}] =
             Jason.decode!(child.links)

    leaf = spans["render receipt"]

    assert Jason.decode!(leaf.attrs) == %{
             "items" => ["a", 2],
             "meta" => %{"tier" => "gold"},
             "digest" => "3q2+7w=="
           }

    assert leaf.user_id == user(c.env, :anonymous, "anon-7")
    assert leaf.distinct_id == "anon-7"
  end

  test "a client cannot claim Ket's own service name", c do
    body =
      :traces
      |> Otlp.json_body()
      |> String.replace(~s("stringValue":"checkout"), ~s("stringValue":"ket"))

    {_, entries} = export(:traces, c.sk, :json, body)

    assert entries != []
    assert Enum.all?(entries, fn {:otel_span, s} -> s.service_name == "ket (client)" end)
  end

  test "logs and metrics columns", c do
    {_, logs} = export(:logs, c.sk, :proto, Otlp.proto_body(:logs))
    [{:otel_log, info}, {:otel_log, error}] = logs

    assert {info.severity_number, info.severity_text, info.body} ==
             {9, "INFO", "order 1234 placed"}

    assert {info.trace_id, info.span_id, info.flags} == {@trace, "eee19b7ec3c1b174", 1}
    assert info.user_id == user(c.env, :app_user, "user-42")
    # no time: the observed time
    assert error.ts == 1_793_491_200_300
    assert error.event_name == "payment.failed"
    assert Jason.decode!(error.body) == %{"reason" => "declined", "attempt" => 3}
    assert error.user_id == <<0::128>>

    {_, metrics} = export(:metrics, c.sk, :json, Otlp.json_body(:metrics))
    by = Enum.group_by(Enum.map(metrics, &elem(&1, 1)), & &1.name)

    assert [%{kind: "gauge", value: 0.42, attrs: %{"cpu" => "0"}, retention_days: 90}] =
             by["process.cpu.utilization"]

    [cart, login] = by["http.server.requests"]

    assert {cart.value, cart.temporality, cart.monotonic, cart.attrs} ==
             {1250.0, 2, 1, %{"http.route" => "/cart"}}

    assert login.value == 7.0 and login.series_hash != cart.series_hash
    assert cart.start_ts == 1_793_491_140_000

    [h] = by["http.server.duration"]
    assert {h.count, h.sum, h.min, h.max, h.temporality} == {6, 151.5, 2.0, 90.5, 1}
    assert {h.bucket_bounds, h.bucket_counts} == {[10.0, 50.0], [1, 3, 2]}

    [e] = by["queue.latency"]

    assert {e.kind, e.exp_scale, e.exp_zero_count, e.exp_offset, e.bucket_counts} ==
             {"exp_histogram", 3, 1, -2, [1, 2]}

    assert {e.exp_negative_offset, e.exp_negative_counts} == {1, [1]}

    [s] = by["gc.pause"]

    assert {s.kind, s.count, s.quantiles, s.quantile_values} ==
             {"summary", 10, [0.5, 0.99], [4.0, 20.0]}
  end

  test "limits give partial_success counts in both encodings", c do
    settings!(c, %{"max_items" => 2, "max_attributes" => 1})

    for format <- [:json, :proto] do
      body = if format == :json, do: Otlp.json_body(:traces), else: Otlp.proto_body(:traces)
      {{rejected, message}, entries} = export(:traces, c.sk, format, body)
      assert rejected == 1
      assert message =~ "1 items over the per-request limit"
      assert [{:otel_span, root}, {:otel_span, _}] = entries
      # 4 attributes, 1 kept
      assert map_size(Jason.decode!(root.attrs)) == 1 and root.dropped == 3
    end

    # invalid ids and missing start times are rejected, counted by reason
    bad =
      Otlp.json(:traces)
      |> update_in(["resourceSpans", Access.at(0), "scopeSpans", Access.at(0), "spans"], fn [
                                                                                              a,
                                                                                              b
                                                                                              | _
                                                                                            ] ->
        [Map.put(a, "spanId", "0000000000000000"), Map.delete(b, "startTimeUnixNano")]
      end)

    settings!(c, %{"max_items" => 10})
    {{2, message}, []} = export(:traces, c.sk, :json, Jason.encode!(bad))
    assert message =~ "spans without a valid trace or span id"
    assert message =~ "items without a valid timestamp"
  end

  test "new series past the per-metric cap are rejected", c do
    settings!(c, %{"max_series_per_metric" => 1})
    {{1, message}, entries} = export(:metrics, c.sk, :json, Otlp.json_body(:metrics))
    assert message =~ "series over the per-metric limit"
    assert length(entries) == 5
    # a known series still passes
    {{1, _}, again} = export(:metrics, c.sk, :proto, Otlp.proto_body(:metrics))
    assert length(again) == 5
  end

  test "keys, content types, encodings and the settings switches", c do
    assert send!(:traces, nil, Otlp.json_body(:traces), @json).status == 401
    assert send!(:traces, "ket_sk_nope", Otlp.json_body(:traces), @json).status == 401
    # publishable keys: traces and logs only
    assert send!(:metrics, c.pk, Otlp.json_body(:metrics), @json).status == 403
    assert send!(:traces, c.pk, Otlp.json_body(:traces), @json).status == 200
    assert send!(:traces, c.sk, "<xml/>", "text/xml").status == 415
    assert send!(:traces, c.sk, "{", @json).status == 400
    assert send!(:traces, c.sk, "\xFF\xFF\xFF", @proto).status == 400

    # gzip
    IngestWALMemory.reset()

    conn =
      conn(:post, "/otlp/v1/logs", :zlib.gzip(Otlp.proto_body(:logs)))
      |> put_req_header("content-type", @proto)
      |> put_req_header("content-encoding", "gzip")
      |> put_req_header("x-ket-key", c.sk)
      |> KetWeb.PathDispatch.call(KetWeb.PathDispatch.init([]))

    assert conn.status == 200
    assert length(entries()) == 2

    settings!(c, %{"accept_publishable_keys" => false})
    assert send!(:traces, c.pk, Otlp.json_body(:traces), @json).status == 403
    settings!(c, %{"enabled" => false})
    assert send!(:traces, c.sk, Otlp.json_body(:traces), @json).status == 403

    assert {:ok, %{enabled: false, accept_publishable_keys: false, max_items: 10_000}} =
             Ops.run("otel_settings.get", c.owner, %{"env_id" => c.env.id})

    assert {:error, %Error{code: :invalid_input}} =
             Ops.run("otel_settings.update", c.owner, %{"env_id" => c.env.id, "max_items" => 0})
  end
end
