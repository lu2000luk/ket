defmodule Ket.Otel.ExportTest do
  # Per-env OTLP export (12 §6.3, roadmap #238) against a fake OTLP/HTTP collector (Bandit on loopback): script
  # invocation spans with bridge children and their logs (protobuf, gzip), AI spans with the GenAI attributes joined
  # to the inbound trace (JSON), crash log records, sampling that keeps errors, Retry-After retries, counted drops
  # and the kind's test. The app env and the named exporter are node-global: not async.
  use Ket.RepoCase, async: false

  alias Ket.Crashes.{Normalize, Pipeline}
  alias Ket.Integrations.Kinds.Otlp
  alias Ket.Ops
  alias Ket.Otel.{Decode, Export}
  alias Ket.Test.ConnectorsFixture
  alias Ket.Traces.Store

  defmodule Collector do
    @moduledoc false
    import Plug.Conn

    def init(o), do: o

    def call(conn, _) do
      {:ok, body, conn} = read_body(conn, length: 20_000_000)
      gzip? = get_req_header(conn, "content-encoding") == ["gzip"]
      body = if gzip?, do: :zlib.gunzip(body), else: body
      [ctype] = get_req_header(conn, "content-type")
      format = if ctype == "application/json", do: :json, else: :proto
      signal = conn.request_path |> Path.basename() |> String.to_existing_atom()
      {:ok, msg} = Decode.decode(signal, format, body)
      pid = :persistent_term.get({__MODULE__, :pid})
      send(pid, {:otlp, signal, format, gzip?, get_req_header(conn, "authorization"), msg})

      case Agent.get_and_update(:otlp_answers, fn
             [a | rest] -> {a, rest}
             [] -> {200, []}
           end) do
        {status, retry_after} ->
          conn |> put_resp_header("retry-after", retry_after) |> send_resp(status, "")

        status ->
          send_resp(conn, status, "")
      end
    end
  end

  setup do
    c = ConnectorsFixture.tenancy()

    bandit =
      start_supervised!({Bandit, plug: Collector, port: 0, ip: :loopback, startup_log: false})

    {:ok, {_ip, port}} = ThousandIsland.listener_info(bandit)

    start_supervised!(%{
      id: :answers,
      start: {Agent, :start_link, [fn -> [] end, [name: :otlp_answers]]}
    })

    test_pid = self()
    :persistent_term.put({Collector, :pid}, test_pid)
    Application.put_env(:ket, Otlp, allow_hosts: ["127.0.0.1"])

    Application.put_env(:ket, Export,
      enabled: false,
      flush_ms: 3_600_000,
      sleep: fn ms -> send(test_pid, {:slept, ms}) end
    )

    start_supervised!(Export)

    handler = "otlp-export-#{System.unique_integer()}"

    :telemetry.attach_many(
      handler,
      [[:ket, :otlp, :export, :dropped], [:ket, :otlp, :export, :sent]],
      fn event, m, meta, _ -> send(test_pid, {:telemetry, List.last(event), m.items, meta}) end,
      nil
    )

    on_exit(fn ->
      :telemetry.detach(handler)
      Application.delete_env(:ket, Otlp)
      Application.delete_env(:ket, Export)
      :persistent_term.erase({Collector, :pid})
    end)

    Map.put(c, :endpoint, "http://127.0.0.1:#{port}/otlp")
  end

  defp install(c, config, name \\ "collector") do
    {:ok, created} =
      Ops.run("integrations.create", c.admin, %{
        org_id: c.org,
        project_id: c.project,
        kind: "otlp",
        name: name,
        config: Map.put(config, "endpoint", c.endpoint),
        credentials: %{"headers" => %{"Authorization" => "Bearer otlp-token"}}
      })

    :ok = Export.reload(c.env)
    created
  end

  defp inv_row(c, status, extra \\ %{}) do
    Map.merge(
      %{
        env_id: c.env,
        ts: DateTime.utc_now(),
        inv_id: Ket.ID.generate("inv"),
        script: "enrich",
        script_id: Ket.ID.generate("scr"),
        version_id: Ket.ID.generate("scv"),
        deployment_id: nil,
        hook: "event.received",
        hook_class: "sync",
        runtime: "js",
        trigger_id: "",
        user_id: nil,
        status: status,
        error_name: if(status == "ok", do: "", else: "TypeError"),
        error_message: if(status == "ok", do: "", else: "x is undefined"),
        wall_us: 4_000,
        bridge_calls: 1,
        effects: 0,
        attempt: 1,
        cold: false,
        request_id: "req-1"
      },
      extra
    )
  end

  defp log_row(row, level, message),
    do: %{
      env_id: row.env_id,
      inv_id: row.inv_id,
      script: row.script,
      script_id: row.script_id,
      version_id: row.version_id,
      hook: row.hook,
      seq: 0,
      ts: System.os_time(:millisecond),
      level: level,
      message: message,
      attrs: ~s({"order":42})
    }

  defp attr(attrs, key) do
    case Enum.find(attrs, &(&1.key == key)) do
      %{value: %{value: {_, v}}} -> v
      nil -> nil
    end
  end

  defp json_attr(attrs, key) do
    case Enum.find(attrs, &(&1["key"] == key)) do
      %{"value" => v} -> v |> Map.values() |> hd()
      nil -> nil
    end
  end

  test "script invocations export as spans with bridge children and their logs as records on them",
       c do
    install(c, %{})
    assert Export.wanted?(c.env)
    row = inv_row(c, "ok")
    bridge = [%{"op" => "kv.get", "status" => "ok", "start_offset_us" => 100, "dur_us" => 250}]

    Export.script(
      row,
      [log_row(row, "info", "enriched"), log_row(row, "debug", "bridge spans")],
      bridge,
      nil
    )

    :ok = Export.flush()

    assert_received {:otlp, :traces, :proto, true, ["Bearer otlp-token"], traces}
    [%{resource: res, scope_spans: [%{spans: spans}]}] = traces.resource_spans
    assert attr(res.attributes, "service.name") == "ket"
    assert attr(res.attributes, "ket.env_id") == c.env
    main = Enum.find(spans, &(&1.name == "ket.script enrich event.received"))
    child = Enum.find(spans, &(&1.name == "ket.bridge kv.get"))
    assert child.parent_span_id == main.span_id and child.trace_id == main.trace_id
    assert main.end_time_unix_nano - main.start_time_unix_nano == 4_000_000
    assert attr(main.attributes, "ket.invocation.status") == "ok"
    assert attr(main.attributes, "ket.hook.class") == "sync"

    assert_received {:otlp, :logs, :proto, true, _, logs}
    [%{scope_logs: [%{log_records: [rec]}]}] = logs.resource_logs
    assert rec.body.value == {:string_value, "enriched"}
    assert rec.severity_text == "INFO"
    assert rec.trace_id == main.trace_id and rec.span_id == main.span_id
    assert attr(rec.attributes, "ket.log.order") == 42
    assert_received {:telemetry, :sent, 2, %{signal: "traces"}}
  end

  test "an external hook's request is a client span of its invocation, with or without bridge spans",
       c do
    install(c, %{"signals" => ["script_spans"], "bridge_spans" => false})
    row = inv_row(c, "error")

    spans = [
      %{"op" => "kv.get", "status" => "ok", "start_offset_us" => 100, "dur_us" => 250},
      %{
        "kind" => "external",
        "name" => "ket.external_hook",
        "start_offset_us" => 0,
        "dur_us" => 3_900,
        "status" => "status_500",
        "attributes" => %{
          "http.request.method" => "POST",
          "server.address" => "n8n.example.com",
          "http.response.status_code" => 500
        }
      }
    ]

    Export.script(row, [], spans, nil)
    :ok = Export.flush()
    assert_received {:otlp, :traces, :proto, _, _, traces}
    [%{scope_spans: [%{spans: [main, child]}]}] = traces.resource_spans
    assert {child.name, child.kind} == {"ket.external_hook", :SPAN_KIND_CLIENT}
    assert child.parent_span_id == main.span_id
    assert attr(child.attributes, "server.address") == "n8n.example.com"
    assert attr(child.attributes, "http.response.status_code") == 500
    assert attr(child.attributes, "error.type") == "status_500"
    assert child.status.code == :STATUS_CODE_ERROR
    # the traceparent the tool got names the invocation's span (Ket.Scripts.External)
    assert {main.trace_id, main.span_id} ==
             Export.span_ref("script_invocation", row.inv_id, nil)
  end

  test "an invocation inside a traced request joins its trace", c do
    install(c, %{"signals" => ["script_spans"]})
    trace = String.duplicate("ab", 16)
    Export.script(inv_row(c, "ok"), [], [], {trace, "00f067aa0ba902b7"})
    :ok = Export.flush()
    assert_received {:otlp, :traces, :proto, _, _, traces}
    [%{scope_spans: [%{spans: [span]}]}] = traces.resource_spans
    assert Base.encode16(span.trace_id, case: :lower) == trace
    assert Base.encode16(span.parent_span_id, case: :lower) == "00f067aa0ba902b7"
    refute_received {:otlp, :logs, _, _, _, _}
  end

  test "AI requests export GenAI spans over http/json on the inbound trace; content only when asked",
       c do
    install(c, %{"protocol" => "http/json", "compression" => "none", "ai_content" => true})

    row = %{
      env_id: c.env,
      ts: DateTime.utc_now(),
      request_id: Ket.ID.generate("air"),
      trace_id: "4bf92f3577b34da6a3ce929d0e0e4736",
      span_id: "00f067aa0ba902b7",
      status: "ok",
      http_status: 200,
      model_kind: "chat",
      model: "gpt-5-mini",
      upstream_model: "gpt-5-mini-2026-08-07",
      provider_slug: "openai",
      input: 120,
      output: 30,
      cache_read: 0,
      finish_reason: "stop",
      conversation_id: "",
      error: "",
      error_message: "",
      user_id: nil,
      alias: "fast",
      route_reason: "alias",
      stream: false,
      cost_micros: 75,
      latency_ms: 900,
      ttft_ms: 0
    }

    bodies = %{
      request: ~s({"model":"gpt-5-mini","messages":[{"role":"user","content":"hi"}]}),
      response: ~s({"ok":1})
    }

    Export.ai(row, bodies)
    :ok = Export.flush()

    assert_received {:otlp, :traces, :json, false, _, msg}
    [%{"scopeSpans" => [%{"spans" => [span], "schemaUrl" => schema}]}] = msg["resourceSpans"]
    assert schema =~ "opentelemetry.io/schemas/"
    assert span["traceId"] == row.trace_id and span["parentSpanId"] == row.span_id
    assert span["name"] == "chat gpt-5-mini"
    assert span["kind"] == 3
    a = span["attributes"]
    assert json_attr(a, "gen_ai.operation.name") == "chat"
    assert json_attr(a, "gen_ai.provider.name") == "openai"
    assert json_attr(a, "gen_ai.request.model") == "gpt-5-mini"
    assert json_attr(a, "gen_ai.response.model") == "gpt-5-mini-2026-08-07"
    assert json_attr(a, "gen_ai.usage.input_tokens") == "120"
    assert json_attr(a, "gen_ai.usage.output_tokens") == "30"
    assert json_attr(a, "ket.ai.alias") == "fast"
    assert json_attr(a, "gen_ai.input.messages") == ~s([{"content":"hi","role":"user"}])

    # without bodies (logged below `full`) no content goes out
    Export.ai(%{row | request_id: Ket.ID.generate("air")}, nil)
    :ok = Export.flush()
    assert_received {:otlp, :traces, :json, _, _, msg}
    [%{"scopeSpans" => [%{"spans" => [span]}]}] = msg["resourceSpans"]
    refute json_attr(span["attributes"], "gen_ai.input.messages")
  end

  test "sampling keeps errors; crash occurrences become error log records when turned on", c do
    install(c, %{"sample_ratio" => 0, "signals" => ["script_spans", "crash_logs"]})
    Export.script(inv_row(c, "ok"), [], [], nil)
    Export.script(inv_row(c, "timeout"), [], [], nil)

    Export.crash(c.env, %{
      ts: DateTime.utc_now(),
      trace_id: "",
      issue_id: "iss_1",
      crash_id: "crs_1",
      title: "TypeError: x is undefined",
      culprit: "checkout.js in pay",
      exception_type: "TypeError",
      level: "error",
      platform: "javascript",
      release: "1.2.0",
      handled: false
    })

    :ok = Export.flush()
    assert_received {:otlp, :traces, _, _, _, traces}
    [%{scope_spans: [%{spans: [span]}]}] = traces.resource_spans
    assert attr(span.attributes, "ket.invocation.status") == "timeout"
    assert span.status.code in [2, :STATUS_CODE_ERROR]
    assert_received {:otlp, :logs, _, _, _, logs}
    [%{scope_logs: [%{log_records: [rec]}]}] = logs.resource_logs
    assert rec.severity_text == "ERROR"
    assert attr(rec.attributes, "exception.type") == "TypeError"
  end

  test "an otlp integration change reloads at once and drops a removed install's buffer", c do
    install(c, %{"signals" => ["script_spans"]})
    Export.script(inv_row(c, "ok"), [], [], nil)

    {:ok, _} =
      Ops.run("integrations.update", c.admin, %{
        org_id: c.org,
        project_id: c.project,
        id: "collector",
        enabled: false
      })

    # the change message is in the exporter's mailbox before this call
    :ok = Export.flush()
    assert_received {:telemetry, :dropped, 1, %{signal: "traces", reason: :removed}}
    refute_received {:otlp, _, _, _, _, _}
    refute Export.wanted?(c.env)
  end

  test "a malformed record is dropped as invalid; the exporter keeps its buffers", c do
    install(c, %{"signals" => ["script_spans"]})
    Export.script(inv_row(c, "ok"), [], [], nil)
    Export.script(inv_row(c, "ok", %{wall_us: nil}), [], [], nil)
    :ok = Export.flush()
    assert_received {:telemetry, :dropped, 1, %{signal: "all", reason: :invalid}}
    assert_received {:otlp, :traces, _, _, _, traces}
    [%{scope_spans: [%{spans: [_]}]}] = traces.resource_spans
  end

  test "the crash pipeline exports an occurrence as a log record", c do
    install(c, %{"signals" => ["crash_logs"]})
    ts = System.os_time(:millisecond)

    {:ok, event} =
      Normalize.event(
        %{
          "event_id" => "0193f1c2-5a2b-7c3d-8e4f-123456789abc",
          "timestamp" => ts / 1000,
          "platform" => "javascript",
          "exception" => %{"values" => [%{"type" => "TypeError", "value" => "x is undefined"}]}
        },
        "event",
        %{},
        ts
      )

    uuid = event["event_id"] |> String.replace("-", "") |> Base.decode16!(case: :lower)

    Pipeline.process(c.env, %{
      columns: %{
        ts: DateTime.from_unix!(ts, :millisecond),
        uuid: uuid,
        issue_id: <<0::128>>,
        fingerprint: <<0::128>>,
        platform: "javascript",
        level: "error",
        release: "web@1.0",
        handled: 0,
        exception_type: "TypeError",
        priority: 0
      },
      payload: IO.iodata_to_binary(:zstd.compress(Jason.encode!(event))),
      attachments: []
    })

    :ok = Export.flush()
    assert_received {:otlp, :logs, _, _, _, logs}
    [%{scope_logs: [%{log_records: [rec]}]}] = logs.resource_logs
    assert attr(rec.attributes, "ket.crash.id") == Ket.ID.encode("crs", uuid)
    assert "iss_" <> _ = attr(rec.attributes, "ket.crash.issue_id")
    assert attr(rec.attributes, "ket.crash.handled") == false
  end

  test "retries honour Retry-After, then drops are counted", c do
    install(c, %{"signals" => ["script_spans"]})
    Agent.update(:otlp_answers, fn _ -> [{429, "2"}, 503, 200] end)
    Export.script(inv_row(c, "ok"), [], [], nil)
    :ok = Export.flush()
    assert_received {:slept, 2_000}
    # no Retry-After on the second answer: the backoff of the second attempt
    assert_received {:slept, 2_000}
    assert_received {:telemetry, :sent, 1, %{signal: "traces"}}

    Agent.update(:otlp_answers, fn _ -> [{503, "Wed, 21 Oct 2015 07:28:00 GMT"}, 502, 504] end)
    Export.script(inv_row(c, "ok"), [], [], nil)
    :ok = Export.flush()
    assert_received {:slept, 0}
    assert_received {:telemetry, :dropped, 1, %{signal: "traces", reason: :retries_exhausted}}

    Agent.update(:otlp_answers, fn _ -> [400] end)
    Export.script(inv_row(c, "ok"), [], [], nil)
    :ok = Export.flush()
    assert_received {:telemetry, :dropped, 1, %{reason: :rejected}}
  end

  test "integrations.test sends a test span; envs without an install export nothing", c do
    install(c, %{})

    assert {:ok, %{ok: true}} =
             Ops.run("integrations.test", c.admin, %{
               org_id: c.org,
               project_id: c.project,
               id: "collector"
             })

    assert_received {:otlp, :traces, :proto, _, ["Bearer otlp-token"], traces}
    [%{scope_spans: [%{spans: [%{name: "ket.integration.test"}]}]}] = traces.resource_spans

    other = Ket.ID.generate("env")
    :ok = Export.reload(other)
    refute Export.wanted?(other)
  end

  test "kept request traces export with ket.link.* attributes, the dashboard URL and span links",
       c do
    boot = Application.get_env(:ket, :boot, [])
    Application.put_env(:ket, :boot, Keyword.put(boot, :public_url, "https://ket.example.com"))
    Application.put_env(:ket, Store, enabled: true)

    on_exit(fn ->
      Application.put_env(:ket, :boot, boot)
      Application.put_env(:ket, Store, enabled: false)
    end)

    install(c, %{"signals" => ["request_traces"]})
    inv = Ket.ID.generate("inv")
    air = Ket.ID.generate("air")
    t0 = System.os_time(:nanosecond)

    span = fn id, parent, name, attrs ->
      %{
        id: <<id::64>>,
        parent: parent && <<parent::64>>,
        name: name,
        kind: if(parent, do: :internal, else: :server),
        start: id * 1_000,
        end: 900_000,
        status: :ok,
        message: nil,
        attrs: attrs,
        events: []
      }
    end

    trace = %{
      trace_id: <<7::128>>,
      root_span_id: <<1::64>>,
      parent_span_id: nil,
      tracestate: nil,
      request_id: Ket.ID.generate("req"),
      start_unix_ns: t0,
      duration_ns: 1_000_000,
      ttfb_ns: 500_000,
      response_end_ns: 1_000_000,
      recording: :full,
      env_id: c.env,
      span_count: 3,
      error_count: 0,
      spans: [
        span.(1, nil, "POST /ai/v1/chat/completions", %{}),
        span.(2, 1, "ai.upstream", %{"ket.link.kind" => "ai_request", "ket.link.id" => air}),
        span.(3, 1, "script.invoke", %{
          "ket.link.kind" => "script_invocation",
          "ket.link.id" => inv
        })
      ],
      vars: %{"request.type" => "ai", "response.status" => 200}
    }

    :ok = Store.write(trace, %{reason: :forced, ttl_days: 7})
    :ok = Export.flush()

    assert_received {:otlp, :traces, :proto, true, _, traces}
    [%{scope_spans: [%{spans: spans}]}] = traces.resource_spans
    assert length(spans) == 3
    ai = Enum.find(spans, &(&1.name == "ai.upstream"))
    script = Enum.find(spans, &(&1.name == "script.invoke"))
    assert ai.trace_id == <<7::128>>
    assert attr(ai.attributes, "ket.link.kind") == "ai_request"
    assert attr(ai.attributes, "ket.link.id") == air

    assert attr(ai.attributes, "ket.link.url") =~
             ~r{\Ahttps://ket\.example\.com/acme/app/prod/.+#{air}}

    {ai_trace, ai_span} = Export.span_ref("ai_request", air, nil)
    assert [%{trace_id: ^ai_trace, span_id: ^ai_span} = l] = ai.links
    assert attr(l.attributes, "ket.link.kind") == "ai_request"

    {inv_trace, inv_span} = Export.span_ref("script_invocation", inv, nil)
    assert [%{trace_id: ^inv_trace, span_id: ^inv_span}] = script.links
  end

  test "Retry-After parsing" do
    assert Otlp.retry_after([{"retry-after", "7"}]) == 7_000
    assert Otlp.retry_after([{"retry-after", "Wed, 21 Oct 2015 07:28:00 GMT"}]) == 0

    future =
      DateTime.utc_now() |> DateTime.add(60) |> Calendar.strftime("%a, %d %b %Y %H:%M:%S GMT")

    assert Otlp.retry_after([{"retry-after", future}]) in 55_000..60_000
    assert Otlp.retry_after([{"retry-after", "soon"}]) == nil
    assert Otlp.retry_after([]) == nil
  end
end
