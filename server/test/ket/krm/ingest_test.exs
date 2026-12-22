defmodule Ket.Krm.IngestTest do
  # #552 (26 §8.2, §8.3, §12.4): `krm.ingest` through the listener (KetWeb.PathDispatch -> KetWeb.Krm) and OTLP mode
  # through the edge (KetWeb.Edge.Otlp), over the node's key cache, KRM ingest state and the in-memory WAL: not
  # async. The agent's golden batch (packages/krm/tests/fixtures/transport) decodes in the NIF and as JSON, and its
  # OTLP twin lands in the same krm_samples rows.
  use Ket.RepoCase, async: false

  import Plug.Conn
  import Plug.Test

  alias Ket.{Actor, IngestWALMemory, Ops, Tenancy}
  alias Ket.Krm.{Ingest, IngestState, Monitor}
  alias Ket.Otel.Decode
  alias Ket.Tenancy.{Member, Membership}

  @fx Path.expand("../../../../packages/krm/tests/fixtures/transport", __DIR__)
  @proto "application/x-krm-batch+protobuf"
  @t0 1_796_464_800_000

  setup do
    {:ok, org} = Tenancy.create_org(%{slug: "acme", name: "Acme"})
    {:ok, prj} = Tenancy.create_project(%{org_id: org.id, slug: "app", name: "App"})

    {:ok, env} =
      Tenancy.create_environment(%{project_id: prj.id, slug: "prod", name: "P", kind: :custom})

    m = Repo.insert!(%Member{email: "o@b.c"})
    Repo.insert!(%Membership{org_id: org.id, member_id: m.id, role: "owner"})
    owner = %Actor{kind: :member, id: m.id, org_id: org.id, request_id: "r1"}

    IngestWALMemory.reset()
    IngestState.reset()
    # late points queue a re-roll job
    opts = Ket.Jobs.options(false, Ket.Application.jobs())
    start_supervised!({Oban, Keyword.put(opts, :testing, :manual)})

    ctx = %{env: env, owner: owner}
    {:ok, mon} = run("krm_monitors.create", ctx, %{"name" => "web-1"})
    Map.merge(ctx, %{monitor: mon, token: token!(ctx, "web-1")})
  end

  defp run(name, ctx, params), do: Ops.run(name, ctx.owner, Map.put(params, "env_id", ctx.env.id))

  defp token!(ctx, name, extra \\ %{}) do
    {:ok, %{token: t}} =
      run("krm_monitors.rotate_token", ctx, Map.merge(%{"monitor" => name}, extra))

    t
  end

  # scopes apply to a monitor's first token only
  defp scoped!(ctx, name, scopes) do
    {:ok, _} = run("krm_monitors.create", ctx, %{"name" => name})
    token!(ctx, name, %{"scopes" => scopes})
  end

  defp batch_bin,
    do:
      @fx
      |> Path.join("batch.hex")
      |> File.read!()
      |> String.replace(~r/\s/, "")
      |> Base.decode16!(case: :mixed)

  defp post(path, token, body, type, headers \\ []) do
    [{"content-type", type}, {"authorization", "Bearer " <> token} | headers]
    |> Enum.reduce(conn(:post, path, body), fn {k, v}, c -> put_req_header(c, k, v) end)
    |> KetWeb.PathDispatch.call(KetWeb.PathDispatch.init([]))
  end

  defp ingest(token, body, type \\ @proto, headers \\ []),
    do: post("/krm/v1/ingest", token, body, type, headers)

  defp json(conn), do: Jason.decode!(conn.resp_body)
  defp entries, do: IngestWALMemory.appended() |> Enum.flat_map(&elem(&1, 1))
  defp samples, do: for({:krm_sample, c} <- entries(), do: c)

  defp sample_view(c),
    do:
      Map.take(c, [
        :metric,
        :series_hash,
        :ts,
        :labels,
        :kind,
        :value,
        :v_min,
        :v_max,
        :v_p95,
        :v_count
      ])

  defp json_batch(points, extra \\ %{}) do
    Map.merge(
      %{
        "batchId" => Ecto.UUID.generate(),
        "seq" => 1,
        "defs" => [
          %{
            "ref" => 1,
            "name" => "system.cpu.utilization",
            "kind" => "KIND_GAUGE",
            "unit" => "1"
          },
          %{
            "ref" => 2,
            "name" => "system.load.1m",
            "kind" => "gauge",
            "labels" => %{"monitor" => "web-1"}
          }
        ],
        "points" => points
      },
      extra
    )
  end

  test "decode: the agent's golden batch through the NIF, JSON and bad bodies" do
    {:ok, b} = Ingest.decode(batch_bin(), @proto, nil)

    assert {b.seq, b.config_version, byte_size(b.batch_id)} ==
             {42, "krv_01h455vb4pex5vsknk084sn03r", 16}

    assert [{_, "system.memory.usage", 1, _, labels, h1}, {_, "system.network.io", 2, _, _, h2}] =
             b.defs

    assert {"monitor", "web-1"} in labels
    assert Ket.Wire.krm_series_hashes([{"system.memory.usage", labels}]) == [h1]
    assert h1 != h2

    assert [{_, @t0, 512.0, nil, nil, nil, nil}, _, {_, ts, 512.5, 500.0, 530.0, 10, 529.0}] =
             b.points

    assert ts == @t0 + 10_000
    assert b.stats.points_collected == 3 and b.stats.series_active == 2

    # zstd through OTP and gzip decode to the same batch
    assert {:ok, ^b} =
             Ingest.decode(IO.iodata_to_binary(:zstd.compress(batch_bin())), @proto, "zstd")

    assert {:ok, ^b} = Ingest.decode(:zlib.gzip(batch_bin()), @proto, "gzip")

    {:ok, j} =
      Ingest.decode(
        Jason.encode!(
          json_batch([%{"ref" => 1, "tsMs" => "#{@t0}", "value" => 0.5}], %{
            "stats" => %{"droppedBatches" => "2"}
          })
        ),
        "application/json; charset=utf-8",
        nil
      )

    assert [
             {1, "system.cpu.utilization", 1, "1", [], 0},
             {2, "system.load.1m", 1, "", [{"monitor", "web-1"}], 0}
           ] =
             j.defs

    assert j.points == [{1, @t0, 0.5, nil, nil, nil, nil}]
    assert j.stats.dropped_batches == 2

    assert {:error, %{code: :invalid_frame}} = Ingest.decode("garbage", @proto, nil)
    assert {:error, %{code: :unsupported_codec}} = Ingest.decode(batch_bin(), "text/plain", nil)

    assert {:error, %{code: :invalid_frame}} =
             Ingest.decode(~s({"batchId": "short"}), "application/json", nil)

    assert {:error, %{code: :payload_too_large}} =
             Ingest.decode(:binary.copy("a", 9_000_000), @proto, nil)

    # wrong-typed JSON fields are a 400, not a crash; a value past the float range drops the point
    bad = fn defs, extra ->
      Ingest.decode(
        Jason.encode!(json_batch([], Map.put(extra, "defs", defs))),
        "application/json",
        nil
      )
    end

    def1 = &Map.merge(%{"ref" => 1, "name" => "m"}, &1)
    assert {:error, %{code: :invalid_frame}} = bad.([def1.(%{"unit" => %{"a" => 1}})], %{})
    assert {:error, %{code: :invalid_frame}} = bad.([def1.(%{"labels" => %{"k" => [1]}})], %{})

    assert {:error, %{code: :invalid_frame}} =
             bad.([def1.(%{"labels" => [%{"key" => "k", "value" => %{}}]})], %{})

    assert {:error, %{code: :invalid_frame}} = bad.([], %{"configVersion" => [1]})

    assert {:error, %{code: :payload_too_large}} =
             bad.([def1.(%{"labels" => Map.new(1..257, &{"k#{&1}", "v"})})], %{})

    huge = String.duplicate("9", 400)

    {:ok, j} =
      Ingest.decode(
        Jason.encode!(json_batch([%{"ref" => 1, "tsMs" => "#{@t0}", "value" => huge}])),
        "application/json",
        nil
      )

    assert [{1, @t0, nil, nil, nil, nil, nil}] = j.points
  end

  test "series caps: series unseen for 2 hours give their slots back; idle delta sums reset" do
    h = div(@t0, 3_600_000)
    s = div(@t0, 1000)

    assert {:ok, true, _} = IngestState.admit("e1", "m1", 1, 1, 10, h, @t0)
    assert :refused = IngestState.admit("e1", "m1", 2, 1, 10, h, @t0)

    # still within 2 hours: kept
    IngestState.sweep(s + 2 * 3600)
    assert :refused = IngestState.admit("e1", "m1", 2, 1, 10, h + 2, @t0)

    IngestState.sweep(s + 3 * 3600)
    assert {:ok, true, _} = IngestState.admit("e1", "m1", 2, 1, 10, h + 3, @t0 + 3 * 3_600_000)
    assert :refused = IngestState.admit("e1", "m1", 1, 1, 10, h + 3, @t0 + 3 * 3_600_000)

    assert IngestState.cumulate("m1", 9, 5) == 5.0
    assert IngestState.cumulate("m1", 9, 5) == 10.0
    IngestState.sweep(System.os_time(:second) + 4 * 3600)
    assert IngestState.cumulate("m1", 9, 5) == 5.0
  end

  test "krm.ingest: the golden batch into the krm WAL kind, dedupe by batch_id, late re-roll",
       ctx do
    conn =
      ingest(ctx.token, IO.iodata_to_binary(:zstd.compress(batch_bin())), @proto, [
        {"content-encoding", "zstd"}
      ])

    assert conn.status == 200
    m = Repo.get!(Monitor, ctx.monitor.id)

    assert json(conn) == %{
             "accepted" => 3,
             "duplicate" => false,
             "config_version" => m.config_version_id,
             "series_refused" => 0,
             "logs" => 0
           }

    {:ok, mid} = Ket.ID.decode(m.id, "krm")
    [{env, _}] = IngestWALMemory.appended()
    assert env == ctx.env.id

    assert [mem, net, agg] = samples()
    assert mem.monitor_id == mid and mem.retention_h > 0
    assert mem.labels == %{"host.name" => "web-1.fra1", "dc" => "fra1", "state" => "used"}

    assert {mem.metric, mem.kind, mem.value, mem.v_count, mem.v_p95} ==
             {"system.memory.usage", "gauge", 512.0, 1, nil}

    assert {net.metric, net.kind, net.value} == {"system.network.io", "counter", 123_456.0}

    assert {agg.series_hash, agg.v_min, agg.v_max, agg.v_p95, agg.v_count} ==
             {mem.series_hash, 500.0, 530.0, 529.0, 10}

    assert [s1, s2] = for({:krm_series, c} <- entries(), do: c)
    assert {s1.metric, s1.unit, s2.metric} == {"system.memory.usage", "By", "system.network.io"}
    assert s1.first_seen == s1.last_seen

    # a resend answers duplicate and writes nothing
    IngestWALMemory.reset()

    assert json(ingest(ctx.token, batch_bin())) |> Map.take(["accepted", "duplicate"]) == %{
             "accepted" => 0,
             "duplicate" => true
           }

    assert entries() == []

    # the points are days old: their range is re-rolled
    assert [job] = for(j <- Repo.all(Oban.Job), j.worker == "Ket.Krm.Rollup", do: j)

    assert job.args == %{
             "env_id" => ctx.env.id,
             "monitor_id" => m.id,
             "from" => @t0,
             "to" => @t0 + 10_000
           }
  end

  test "JSON batches, series caps, gap points, scopes and errors", ctx do
    now = System.os_time(:millisecond) - 1000

    conn =
      ingest(
        ctx.token,
        Jason.encode!(json_batch([%{"ref" => 1, "ts_ms" => now, "value" => 0.25}])),
        "application/json"
      )

    assert json(conn)["accepted"] == 1
    assert [s] = samples()
    assert s.labels == %{}

    assert [s.series_hash] ==
             Ket.Wire.krm_series_hashes([{"system.cpu.utilization", [{"monitor", "web-1"}]}])

    # recent points: no re-roll
    assert for(j <- Repo.all(Oban.Job), j.worker == "Ket.Krm.Rollup", do: j) == []

    # a rise of dropped_batches writes a krm.buffer.gap point just before the batch
    for {dropped, n} <- [{1, 1}, {3, 2}] do
      IngestWALMemory.reset()

      body =
        json_batch([%{"ref" => 2, "ts_ms" => now + n, "value" => 1.0}], %{
          "stats" => %{"dropped_batches" => dropped}
        })

      assert ingest(ctx.token, Jason.encode!(body), "application/json").status == 200

      assert [_ | _] = got = samples()

      assert Enum.map(got, & &1.metric) ==
               if(n == 2, do: ["krm.buffer.gap", "system.load.1m"], else: ["system.load.1m"])
    end

    assert [%{ts: ts, value: 2.0}, _] = samples()
    assert ts == now + 1

    # max_series per monitor
    {:ok, _} = run("krm_monitors.create", ctx, %{"name" => "cap-1"})

    {:ok, _} =
      run("krm_config.update", ctx, %{"monitor" => "cap-1", "patch" => %{"max_series" => 1}})

    cap = token!(ctx, "cap-1")

    points = [
      %{"ref" => 1, "ts_ms" => now, "value" => 1},
      %{"ref" => 2, "ts_ms" => now, "value" => 2}
    ]

    defs = [%{"ref" => 1, "name" => "a"}, %{"ref" => 2, "name" => "b"}]

    out =
      json(ingest(cap, Jason.encode!(json_batch(points, %{"defs" => defs})), "application/json"))

    assert {out["accepted"], out["series_refused"]} == {1, 1}

    # scope, codec and frame errors
    config_only = scoped!(ctx, "cfg-1", ["config"])
    assert ingest(config_only, batch_bin()).status == 403
    assert ingest(ctx.token, batch_bin(), "text/plain").status == 415
    assert ingest(ctx.token, "garbage").status == 400
    assert ingest("ket_krm_nope", batch_bin()).status == 401

    # the per-monitor rate (10 batches/s)
    assert Enum.any?(1..30, fn _ ->
             match?(
               {:error, %{code: :rate_limited}},
               Ingest.rate(Repo.get!(Monitor, ctx.monitor.id))
             )
           end)
  end

  test "batch logs go to otel_logs with source krm (scope logs)", ctx do
    logs = [
      %{
        "resource" => %{
          "attributes" => [
            %{"key" => "service.name", "value" => %{"stringValue" => "krm"}},
            # an agent claiming another monitor's name is overwritten with its token's
            %{"key" => "ket.krm.monitor", "value" => %{"stringValue" => "someone-else"}}
          ]
        },
        "scopeLogs" => [
          %{
            "logRecords" => [
              %{
                "timeUnixNano" => "#{System.os_time(:nanosecond)}",
                "severityNumber" => 17,
                "body" => %{"stringValue" => "oom-killer invoked"}
              }
            ]
          }
        ]
      }
    ]

    body = Jason.encode!(json_batch([], %{"logs" => logs}))
    assert json(ingest(ctx.token, body, "application/json"))["logs"] == 1

    assert [%{source: "krm", body: "oom-killer invoked", service_name: "krm"} = log] =
             for({:otel_log, c} <- entries(), do: c)

    # the Loki API's ket_krm_monitor label (#555)
    assert Jason.decode!(log.resource_attrs)["ket.krm.monitor"] == ctx.monitor.name

    IngestWALMemory.reset()
    no_logs = scoped!(ctx, "nolog-1", ["ingest"])
    assert json(ingest(no_logs, body, "application/json"))["logs"] == 0
    assert entries() == []
  end

  test "OTLP mode: the golden batch's OTLP twin lands in the same krm_samples rows", ctx do
    assert ingest(ctx.token, batch_bin()).status == 200
    native = Enum.map(samples(), &sample_view/1)
    IngestWALMemory.reset()
    IngestState.reset()

    otlp = File.read!(Path.join(@fx, "otlp_metrics.json"))
    conn = post("/otlp/v1/metrics", ctx.token, otlp, "application/json")
    assert conn.status == 200
    assert Enum.map(samples(), &sample_view/1) == native
    assert for({:otel_metric, _} <- entries(), do: 1) == []

    # another monitor's resource is rejected; logs land with source krm
    IngestWALMemory.reset()
    other = String.replace(otlp, ~s("stringValue": "web-1"), ~s("stringValue": "web-2"))
    conn = post("/otlp/v1/metrics", ctx.token, other, "application/json")
    assert conn.status == 200
    assert Decode.decode_response(:metrics, :json, conn.resp_body) |> elem(0) == 3
    assert samples() == []

    logs = %{
      "resourceLogs" => [
        %{
          "scopeLogs" => [
            %{
              "logRecords" => [
                %{
                  "timeUnixNano" => "#{System.os_time(:nanosecond)}",
                  "body" => %{"stringValue" => "x"}
                }
              ]
            }
          ]
        }
      ]
    }

    assert post("/otlp/v1/logs", ctx.token, Jason.encode!(logs), "application/json").status == 200
    assert [%{source: "krm"}] = for({:otel_log, c} <- entries(), do: c)
  end

  # what the agent's local OTLP receiver took (26 §7.5, #549): resources of other apps, named after the monitor

  defp shop(data),
    do:
      Map.merge(
        %{
          resource: %{
            attributes: [
              %{key: "service.name", value: %{value: {:string_value, "shop"}}},
              %{key: "ket.krm.monitor", value: %{value: {:string_value, "someone-else"}}}
            ]
          }
        },
        data
      )

  defp otlp_body(:traces) do
    now = System.os_time(:nanosecond)

    span = %{
      trace_id: :binary.copy(<<7>>, 16),
      span_id: :binary.copy(<<8>>, 8),
      name: "GET /cart",
      kind: :SPAN_KIND_SERVER,
      start_time_unix_nano: now - 1_000_000,
      end_time_unix_nano: now
    }

    %{resource_spans: [shop(%{scope_spans: [%{spans: [span]}]})]}
    |> :opentelemetry_exporter_trace_service_pb.encode_msg(:export_trace_service_request)
  end

  defp otlp_body(:logs) do
    record = %{
      time_unix_nano: System.os_time(:nanosecond),
      body: %{value: {:string_value, "paid"}}
    }

    %{resource_logs: [shop(%{scope_logs: [%{log_records: [record]}]})]}
    |> :opentelemetry_exporter_logs_service_pb.encode_msg(:export_logs_service_request)
  end

  defp otlp_body(:metrics) do
    point = %{
      time_unix_nano: System.os_time(:nanosecond),
      count: 3,
      sum: 6.0,
      bucket_counts: [1, 2],
      explicit_bounds: [2.0]
    }

    metric = %{
      name: "http.server.request.duration",
      unit: "s",
      data:
        {:histogram,
         %{data_points: [point], aggregation_temporality: :AGGREGATION_TEMPORALITY_DELTA}}
    }

    %{resource_metrics: [shop(%{scope_metrics: [%{metrics: [metric]}]})]}
    |> :opentelemetry_exporter_metrics_service_pb.encode_msg(:export_metrics_service_request)
  end

  defp field(tag, body) when byte_size(body) < 16_384 do
    n = byte_size(body)
    len = if n < 128, do: <<n>>, else: <<1::1, rem(n, 128)::7, div(n, 128)>>
    <<tag, len::binary, body::binary>>
  end

  test "OTLP an app sent to the agent lands in the OTLP tables under the monitor", ctx do
    # `Batch.otlp` (field 11) of `{signal: 2 traces, body}`, and a signal this server does not know
    batch = field(0x5A, <<0x08, 2>> <> field(0x12, otlp_body(:traces)))
    batch = batch <> field(0x5A, <<0x08, 9>> <> field(0x12, "x"))
    conn = ingest(ctx.token, field(0x0A, :crypto.strong_rand_bytes(16)) <> batch)
    assert conn.status == 200

    assert [%{name: "GET /cart", service_name: "shop"} = span] =
             for({:otel_span, c} <- entries(), do: c)

    # the sender's claim to be another monitor does not count
    assert Jason.decode!(span.resource_attrs)["ket.krm.monitor"] == ctx.monitor.name

    IngestWALMemory.reset()

    otlp =
      for s <- [:logs, :metrics],
          do: %{"signal" => to_string(s), "body" => Base.encode64(otlp_body(s))}

    body = Jason.encode!(json_batch([], %{"otlp" => otlp}))
    assert ingest(ctx.token, body, "application/json").status == 200

    assert [%{body: "paid", service_name: "shop", source: "krm"}] =
             for({:otel_log, c} <- entries(), do: c)

    # an app's histogram keeps its buckets
    assert [%{name: "http.server.request.duration", kind: "histogram", bucket_counts: [1, 2]} = h] =
             for({:otel_metric, c} <- entries(), do: c)

    assert Jason.decode!(h.resource_attrs)["ket.krm.monitor"] == ctx.monitor.name
    assert samples() == []

    # a token without the scope logs, a bad body and a bad entry
    IngestWALMemory.reset()
    no_logs = scoped!(ctx, "nolog-2", ["ingest"])
    body = Jason.encode!(json_batch([], %{"otlp" => otlp}))
    assert ingest(no_logs, body, "application/json").status == 200
    assert Enum.map(entries(), &elem(&1, 0)) == [:otel_metric]

    broken = [%{"signal" => "traces", "body" => Base.encode64("nope")}]
    body = Jason.encode!(json_batch([], %{"otlp" => broken}))
    assert ingest(ctx.token, body, "application/json").status == 200

    for bad <- [[%{"signal" => "events", "body" => ""}], [%{"body" => "%"}], ["x"]] do
      body = Jason.encode!(json_batch([], %{"otlp" => bad}))
      assert ingest(ctx.token, body, "application/json").status == 400
    end
  end

  test "OTLP mode takes an app's traces and keeps its metrics as they are", ctx do
    for signal <- [:traces, :metrics] do
      conn =
        post("/otlp/v1/#{signal}", ctx.token, otlp_body(signal), "application/x-protobuf")

      assert conn.status == 200
    end

    assert [:otel_span, :otel_metric] = Enum.map(entries(), &elem(&1, 0))
    no_otlp = scoped!(ctx, "nootlp", ["ingest"])
    assert post("/otlp/v1/traces", no_otlp, "", "application/x-protobuf").status == 403
  end

  test "vault references reach the agent as values and nobody else", ctx do
    {:ok, _} =
      Ket.Secrets.create(
        %{org_id: ctx.owner.org_id, project_id: ctx.env.project_id},
        %{name: "nodeToken", values: %{ctx.env.id => "s3cret"}},
        "test"
      )

    target = %{
      "name" => "node",
      "url" => "http://127.0.0.1:9100/metrics",
      "auth" => %{"bearer" => "vault:nodeToken", "headers" => %{"x-a" => "vault:missing"}}
    }

    {:ok, _} =
      run("krm_config.update", ctx, %{
        "monitor" => "web-1",
        "patch" => %{"collectors" => %{"scrape" => %{"targets" => [target]}}}
      })

    poll = fn query ->
      :get
      |> conn("/krm/v1/config?" <> query)
      |> put_req_header("authorization", "Bearer " <> ctx.token)
      |> KetWeb.PathDispatch.call(KetWeb.PathDispatch.init([]))
    end

    conn = poll.("wait=0")

    assert conn.status == 200
    config = json(conn)["config"]["config"] || json(conn)["config"]
    [%{"auth" => auth}] = config["collectors"]["scrape"]["targets"]
    assert auth["bearer"] == "s3cret"
    # the agent fails this target and names the secret
    assert auth["headers"]["x-a"] == "vault:missing"

    m = Repo.get!(Monitor, ctx.monitor.id)
    stored = Repo.get!(Ket.Krm.ConfigVersion, m.config_version_id)
    refute Jason.encode!(stored.config) =~ "s3cret"

    # a rotated secret wakes the poll with the same version under another id
    have = json(conn)["config"]["id"]
    assert poll.("wait=0&have=#{have}").status == 304
    wait = Task.async(fn -> poll.("wait=10&have=#{have}") end)
    Process.sleep(100)

    {:ok, _, _} =
      Ket.Secrets.rotate(ctx.env.project_id, "nodeToken", ctx.env.id, "n3w", "test")

    two = json(Task.await(wait, 5_000))["config"]
    assert [%{"auth" => %{"bearer" => "n3w"}}] = two["config"]["collectors"]["scrape"]["targets"]
    assert two["id"] != have

    ack = Jason.encode!(%{"version" => two["id"], "ok" => true})
    assert post("/krm/v1/config/ack", ctx.token, ack, "application/json").status == 200

    # a token without the scope config gets the references
    {:ok, ingest, _} = Ket.Krm.mint_token(m, %{scopes: ["ingest"]}, nil)
    hello = Jason.encode!(%{"protocol_min" => 1, "protocol_max" => 1})
    out = json(post("/krm/v1/hello", ingest, hello, "application/json"))["config"]["config"]
    assert [%{"auth" => %{"bearer" => "vault:" <> _}}] = out["collectors"]["scrape"]["targets"]
  end
end
