Code.require_file("../../../bench/mock-provider/lib/ket_mock_provider.ex", __DIR__)

defmodule KetWeb.AIRealtimeTest do
  # Realtime WebSocket passthrough (04 §25.7, #169) over a real listener: recorded sessions
  # (bench/fixtures/ai/realtime) replay through bench/mock-provider for OpenAI Realtime and Gemini Live, with key auth,
  # the per-minute budget reservation and its settlement, usage in tokens and audio seconds, the `full` log with no
  # audio bytes in stored bodies or logs, upstream failures, idle and setup limits. Uses a throwaway ClickHouse for the
  # ai_requests / ai_bodies writer. Shares the key cache, the AI snapshot and the spend counters: not async.
  use Ket.AnalyticsCase, repo: true

  import ExUnit.CaptureLog

  alias Ket.{Actor, Keys, Ops, Tenancy}
  alias Ket.AI.{Cost, Providers, Realtime, Spend}
  alias Ket.AI.Observe.Writer
  alias Ket.QueryFixture, as: F
  alias Ket.Tenancy.{Member, Membership}

  @moduletag :tmp_dir
  @fixtures Path.expand("../../../bench/fixtures/ai/realtime", __DIR__)
  @reserve 1_000

  setup_all do
    fx = F.setup_db()
    on_exit(fn -> F.drop(fx) end)
    %{fx: fx}
  end

  setup %{fx: fx, tmp_dir: dir} do
    previous = Application.get_env(:ket, Ket.AI)

    Application.put_env(:ket, Ket.AI,
      allow_hosts: ["127.0.0.1"],
      realtime_reserve_micros_per_minute: @reserve
    )

    Application.put_env(:ket, Ket.Storage, root: dir)
    ch = F.db_conn(fx)
    Application.put_env(:ket, Ket.AI.Spend, conn: ch)

    on_exit(fn ->
      Application.delete_env(:ket, Ket.Storage)
      Application.delete_env(:ket, Ket.AI.Spend)

      if previous,
        do: Application.put_env(:ket, Ket.AI, previous),
        else: Application.delete_env(:ket, Ket.AI)
    end)

    if Process.whereis(Spend) == nil, do: start_supervised!(Spend)
    :ok = Spend.reset()
    start_supervised!({Writer, conn: ch, read_conn: ch, flush_ms: 3_600_000})

    test_pid = self()
    handler = "ai-realtime-test-#{System.unique_integer([:positive])}"

    :telemetry.attach(
      handler,
      [:ket, :ai, :observe, :recorded],
      fn _, _, meta, pid -> send(pid, {:recorded, meta}) end,
      test_pid
    )

    on_exit(fn -> :telemetry.detach(handler) end)

    mock = start_supervised!({KetMock.Provider, notify: test_pid})
    up = "http://127.0.0.1:#{KetMock.Provider.port(mock)}"

    {:ok, org} = Tenancy.create_org(%{slug: "acme", name: "Acme"})
    {:ok, prj} = Tenancy.create_project(%{org_id: org.id, slug: "app", name: "App"})

    {:ok, env} =
      Tenancy.create_environment(%{
        project_id: prj.id,
        slug: "dev",
        name: "D",
        kind: :development
      })

    key = fn kind ->
      {:ok, k, _} = Keys.issue(%{kind: kind, org_id: org.id, env_id: env.id, name: "#{kind}"})
      k
    end

    providers =
      for {slug, type, base} <- [
            {"oai", :openai, up <> "/v1"},
            {"gem", :google, up},
            {"ant", :anthropic, up}
          ],
          into: %{} do
        {:ok, %{row: row}} =
          Providers.create(
            %{org_id: org.id, project_id: prj.id},
            %{slug: slug, api_type: type, base_url: base, api_key: "up-#{slug}"},
            "t"
          )

        {slug, row.id}
      end

    bandit =
      start_supervised!(
        {Bandit,
         plug: KetWeb.PathDispatch,
         port: 0,
         ip: :loopback,
         startup_log: false,
         thousand_island_options: [shutdown_timeout: 100]}
      )

    {:ok, {_, port}} = ThousandIsland.listener_info(bandit)

    owner = Repo.insert!(%Member{email: "o@b.c"})
    Repo.insert!(%Membership{org_id: org.id, member_id: owner.id, role: "owner"})

    c = %{
      env: env.id,
      port: port,
      providers: providers,
      sk: key.(:sk),
      pk: key.(:pk),
      owner: %Actor{kind: :member, id: owner.id, org_id: org.id, request_id: "r1"},
      o: [conn: ch]
    }

    for {slug, model} <- [{"oai", "gpt-realtime"}, {"gem", "gemini-live"}, {"ant", "claude"}],
        do: allow(c, slug, model)

    c
  end

  defp allow(c, slug, model),
    do: {:ok, _} = Providers.set_direct(c.env, c.providers[slug], model, true, :cancel)

  defp config(kv),
    do: Application.put_env(:ket, Ket.AI, Keyword.merge(Application.get_env(:ket, Ket.AI), kv))

  defp fixture(name) do
    Path.join(@fixtures, name <> ".jsonl")
    |> File.read!()
    |> String.split("\n", trim: true)
    |> Enum.map(&JSON.decode!/1)
  end

  # a 64-byte slice of every audio payload of a fixture (none may reach a log or a stored body)
  defp audio_slices(lines) do
    for %{"frame" => f} <- lines,
        v <- [f["audio"], f["delta"] | blob_data(f)],
        is_binary(v) and byte_size(v) > 200,
        do: binary_part(v, 100, 64)
  end

  defp blob_data(%{"data" => d} = m) when is_binary(d), do: [d | blob_data(Map.delete(m, "data"))]
  defp blob_data(%{} = m), do: Enum.flat_map(Map.values(m), &blob_data/1)
  defp blob_data(l) when is_list(l), do: Enum.flat_map(l, &blob_data/1)
  defp blob_data(_), do: []

  # --- WebSocket client (Mint, passive) -----------------------------------------------------------------------------

  defp ws(c, path, headers) do
    {:ok, conn} = Mint.HTTP.connect(:http, "127.0.0.1", c.port, mode: :passive)
    {:ok, conn, ref} = Mint.WebSocket.upgrade(:ws, conn, path, headers)
    {conn, r} = head(conn, ref, %{status: nil, headers: [], data: "", done: false})

    case r.status do
      101 ->
        {:ok, conn, websocket} = Mint.WebSocket.new(conn, ref, 101, r.headers, mode: :passive)
        cl = %{conn: conn, ref: ref, ws: websocket, frames: [], headers: r.headers}
        {:ok, decode(cl, r.data)}

      status ->
        Mint.HTTP.close(conn)
        {:http, status, JSON.decode!(r.data)}
    end
  end

  defp head(conn, ref, acc) do
    {:ok, conn, responses} = Mint.HTTP.recv(conn, 0, 10_000)

    acc =
      Enum.reduce(responses, acc, fn
        {:status, ^ref, s}, a -> %{a | status: s}
        {:headers, ^ref, h}, a -> %{a | headers: a.headers ++ h}
        {:data, ^ref, d}, a -> %{a | data: a.data <> d}
        {:done, ^ref}, a -> %{a | done: true}
        _, a -> a
      end)

    if acc.done, do: {conn, acc}, else: head(conn, ref, acc)
  end

  defp decode(cl, ""), do: cl

  defp decode(cl, data) do
    {:ok, websocket, frames} = Mint.WebSocket.decode(cl.ws, data)
    %{cl | ws: websocket, frames: cl.frames ++ frames}
  end

  defp next(%{frames: [f | rest]} = cl), do: {f, %{cl | frames: rest}}

  defp next(cl) do
    {:ok, conn, [{:data, _, data}]} = Mint.WebSocket.recv(cl.conn, 0, 10_000)
    next(decode(%{cl | conn: conn}, data))
  end

  defp put(cl, frame) do
    {:ok, websocket, data} = Mint.WebSocket.encode(cl.ws, frame)
    {:ok, conn} = Mint.WebSocket.stream_request_body(cl.conn, cl.ref, data)
    %{cl | ws: websocket, conn: conn}
  end

  defp bye(cl) do
    cl = put(cl, {:close, 1000, ""})
    {{:close, _, _}, cl} = next(cl)
    Mint.HTTP.close(cl.conn)
  end

  defp header(cl, name) do
    {_, v} = List.keyfind(cl.headers, name, 0)
    v
  end

  # sends the client lines and checks every server line arrives in order, unchanged (opcode and JSON)
  defp replay(cl, lines, client_fun \\ & &1) do
    Enum.reduce(lines, cl, fn
      %{"from" => "client", "frame" => f}, cl ->
        put(cl, {:text, JSON.encode!(client_fun.(f))})

      %{"from" => "server", "frame" => want} = line, cl ->
        {{op, data}, cl} = next(cl)
        assert op == if(line["binary"], do: :binary, else: :text)
        assert JSON.decode!(data) == want
        cl
    end)
  end

  defp recorded(c, rid) do
    assert_receive {:recorded, %{request_id: ^rid}}, 10_000
    :ok = Writer.flush()

    {:ok, row} =
      Ops.run("ai_requests.get", c.owner, %{"env_id" => c.env, "request_id" => rid}, c.o)

    row
  end

  defp stored_body(c, rid) do
    {:ok, b} =
      Ops.run("ai_requests.get_body", c.owner, %{"env_id" => c.env, "request_id" => rid}, c.o)

    b
  end

  # --- tests --------------------------------------------------------------------------------------------------------

  test "an OpenAI Realtime session replays: auth, reservation settled, tokens and audio seconds, no audio in logs",
       c do
    lines = fixture("oa_realtime")

    {rid, log} =
      with_log(fn ->
        {:ok, cl} =
          ws(c, "/ai/v1/realtime?model=oai/gpt-realtime", [
            {"authorization", "Bearer " <> c.sk},
            {"ket-log", "full"},
            {"ket-user-id", "u-1"}
          ])

        rid = header(cl, "ket-request-id")

        # the provider got its own key and the upstream model; Ket's key never leaves
        assert_receive {:mock_request, %{method: "GET", path: path, query: q, headers: hs}}
        assert String.ends_with?(path, "/v1/realtime") and q == "model=gpt-realtime"
        assert {"authorization", "Bearer up-oai"} in hs
        refute Enum.any?(hs, fn {_, v} -> String.contains?(v, c.sk) end)

        cl = replay(cl, lines)

        # one minute reserved while the session is open, nothing counted yet
        assert %{requests: 0, tokens: 0, cost_micros: @reserve} =
                 Spend.current(c.env, :env, nil).day

        {:ok, %{key_id: key_id}} = Keys.authenticate(c.sk)
        assert %{cost_micros: @reserve} = Spend.current(c.env, :key, key_id).day

        bye(cl)
        rid
      end)

    row = recorded(c, rid)

    assert %{
             status: "ok",
             http_status: 101,
             model_kind: "realtime",
             stream: true,
             ingress_format: "oa_realtime",
             upstream_model: "gpt-realtime",
             finish_reason: "client_closed",
             log_level: "full",
             has_body: true,
             usage_estimated: false
           } = row

    assert %{
             input: 58,
             output: 39,
             cache_read: 10,
             audio_seconds_in: 0.2,
             audio_seconds_out: 0.25
           } =
             row.usage

    assert row.user_id == Ket.ID.derive_user(c.env, :app_user, "u-1")

    # settled: the reservation is gone, the session counts once with its tokens (no catalog prices yet: cost 0)
    assert %{requests: 1, tokens: 107, cost_micros: 0} = Spend.current(c.env, :env, nil).day

    b = stored_body(c, rid)
    stored = JSON.encode!(b)
    assert b.response_kind == "sse"

    assert [
             %{"type" => "session.update"},
             %{"type" => "input_audio_buffer.append", "audio" => audio} | _
           ] = b.request

    assert %{"$media" => %{"bytes" => 4800}} = audio
    assert b.response =~ ~s("delta":{"$media")
    assert b.response =~ "[EMAIL_1]"
    refute stored =~ "ana@example.com"

    for slice <- audio_slices(lines) do
      refute stored =~ slice
      refute log =~ slice
    end
  end

  test "a Gemini Live session replays on the Google SDK path with the model from setup", c do
    lines = fixture("gm_live")

    {:ok, cl} =
      ws(
        c,
        "/ai/ws/google.ai.generativelanguage.v1beta.GenerativeService.BidiGenerateContent",
        [{"x-goog-api-key", c.sk}]
      )

    rid = header(cl, "ket-request-id")
    cl = replay(cl, lines)

    # the upstream got its key at the Live path and the setup with the upstream model
    assert_receive {:mock_request,
                    %{path: "/ws/google.ai.generativelanguage.v1beta." <> _, headers: hs}}

    assert {"x-goog-api-key", "up-gem"} in hs
    assert_receive {:mock_realtime_in, :text, %{"setup" => %{"model" => "models/gemini-live"}}}
    assert_receive {:mock_realtime_in, :text, %{"realtimeInput" => %{"audio" => _}}}

    bye(cl)
    row = recorded(c, rid)

    assert %{
             status: "ok",
             model_kind: "realtime",
             ingress_format: "gm_live",
             log_level: "metadata"
           } = row

    assert %{input: 40, output: 25, audio_seconds_in: 0.1, audio_seconds_out: 0.1} = row.usage
    refute row.has_body
  end

  test "/ai/v1/realtime picks Gemini Live for a google target; the subprotocol key works for OpenAI",
       c do
    {:ok, cl} = ws(c, "/ai/v1/realtime?model=gem/gemini-live&key=" <> c.sk, [])

    cl =
      replay(cl, fixture("gm_live"), fn
        %{"setup" => _} = f -> put_in(f, ["setup", "model"], "anything")
        f -> f
      end)

    assert_receive {:mock_realtime_in, :text, %{"setup" => %{"model" => "models/gemini-live"}}}
    bye(cl)

    {:ok, cl} =
      ws(c, "/ai/v1/realtime?model=oai/gpt-realtime", [
        {"sec-websocket-protocol",
         "realtime, openai-insecure-api-key.#{c.sk}, openai-beta.realtime-v1"}
      ])

    assert header(cl, "sec-websocket-protocol") == "realtime"
    assert_receive {:mock_request, %{path: "/v1/realtime", headers: hs}}, 5_000
    assert {"openai-beta", "realtime=v1"} in hs
    refute Enum.any?(hs, fn {_, v} -> String.contains?(v, c.sk) end)
    {{:text, created}, cl} = next(cl)
    assert %{"type" => "session.created"} = JSON.decode!(created)
    bye(cl)
  end

  test "auth and routing errors are HTTP answers before the upgrade", c do
    path = "/ai/v1/realtime?model=oai/gpt-realtime"

    assert {:http, 401, %{"error" => %{"code" => "unauthenticated"}}} = ws(c, path, [])

    assert {:http, 403, %{"error" => %{"code" => "forbidden"}}} =
             ws(c, path, [{"authorization", "Bearer " <> c.pk}])

    auth = [{"authorization", "Bearer " <> c.sk}]

    assert {:http, 400, %{"error" => %{"code" => "unsupported_feature"}}} =
             ws(c, "/ai/v1/realtime?model=ant/claude", auth)

    assert {:http, 403, %{"error" => %{"code" => "model_not_allowed"}}} =
             ws(c, "/ai/v1/realtime?model=oai/other", auth)

    assert {:http, 404, _} = ws(c, "/ai/v1/realtime", auth)

    # the Gemini path refuses an OpenAI target, in Gemini's envelope
    assert {:http, 400, %{"error" => %{"status" => _}}} =
             ws(
               c,
               "/ai/ws/google.ai.generativelanguage.v1beta.GenerativeService.BidiGenerateContent?model=oai/gpt-realtime",
               auth
             )

    refute_received {:mock_request, _}
  end

  test "upstream refusal and failure close the session with the format's error and are recorded",
       c do
    auth = [{"authorization", "Bearer " <> c.sk}]
    model = "gpt-realtime;status=401"
    allow(c, "oai", model)

    {:ok, cl} = ws(c, "/ai/v1/realtime?" <> URI.encode_query(%{"model" => "oai/" <> model}), auth)
    rid = header(cl, "ket-request-id")
    {{:text, err}, cl} = next(cl)

    assert %{"type" => "error", "error" => %{"code" => "provider_auth_failed"}} =
             JSON.decode!(err)

    assert {{:close, 1011, _}, _} = next(cl)
    assert %{status: "error", error_code: "provider_auth_failed"} = recorded(c, rid)
    # nothing stays reserved after a failed connect
    assert %{requests: 1, cost_micros: 0} = Spend.current(c.env, :env, nil).day

    model = "gpt-realtime;close_after=1"
    allow(c, "oai", model)

    {:ok, cl} = ws(c, "/ai/v1/realtime?" <> URI.encode_query(%{"model" => "oai/" <> model}), auth)
    rid = header(cl, "ket-request-id")
    {{:text, created}, cl} = next(cl)
    assert %{"type" => "session.created"} = JSON.decode!(created)
    assert {{:close, 1011, _}, _} = next(cl)

    assert %{status: "upstream_error", finish_reason: "upstream_closed", http_status: 101} =
             recorded(c, rid)
  end

  test "idle sessions close; the Gemini path needs a setup frame first", c do
    # longer than the provider needs for its first frame on a busy machine
    config(realtime_idle_ms: 1_500)

    {:ok, cl} =
      ws(c, "/ai/v1/realtime?model=oai/gpt-realtime", [{"authorization", "Bearer " <> c.sk}])

    rid = header(cl, "ket-request-id")
    {{:text, _created}, cl} = next(cl)
    {{:text, err}, cl} = next(cl)
    assert %{"type" => "error", "error" => %{"code" => "idle_timeout"}} = JSON.decode!(err)
    assert {{:close, 1000, "idle_timeout"}, _} = next(cl)
    assert_receive {:mock_realtime_closed, _}, 5_000
    assert %{status: "ok", finish_reason: "idle_timeout"} = recorded(c, rid)

    config(realtime_idle_ms: 300_000)

    {:ok, cl} =
      ws(c, "/ai/ws/google.ai.generativelanguage.v1alpha.GenerativeService.BidiGenerateContent", [
        {"x-goog-api-key", c.sk}
      ])

    cl = put(cl, {:text, JSON.encode!(%{realtimeInput: %{audioStreamEnd: true}})})
    assert {{:close, 1008, "the first frame must be a setup" <> _}, _} = next(cl)
  end

  test "a session closes when its key is revoked mid-session", c do
    config(realtime_recheck_ms: 50)
    {:ok, %{key_id: key_id}} = Keys.authenticate(c.sk)

    {:ok, cl} =
      ws(c, "/ai/v1/realtime?model=oai/gpt-realtime", [{"authorization", "Bearer " <> c.sk}])

    rid = header(cl, "ket-request-id")
    {{:text, _created}, cl} = next(cl)
    :ok = Keys.revoke(key_id)

    {{:text, err}, cl} = next(cl)
    assert %{"type" => "error", "error" => %{"code" => "unauthenticated"}} = JSON.decode!(err)
    assert {{:close, 1008, "the key was revoked" <> _}, _} = next(cl)
    assert %{error_code: "unauthenticated"} = recorded(c, rid)
  end

  test "a Gemini close reason stays valid UTF-8 when the message is cut", c do
    {:ok, cl} =
      ws(c, "/ai/ws/google.ai.generativelanguage.v1alpha.GenerativeService.BidiGenerateContent", [
        {"x-goog-api-key", c.sk}
      ])

    model = "models/gem/x" <> String.duplicate("é", 60)
    cl = put(cl, {:text, JSON.encode!(%{setup: %{model: model}})})
    assert {{:close, 1008, reason}, _} = next(cl)
    assert byte_size(reason) <= 123 and String.valid?(reason)
    assert String.starts_with?(reason, "direct access to gem/x")
  end

  test "the meter: audio formats, usage sums and the log copy" do
    b64 = Base.encode64(:binary.copy(<<1, 2>>, 4_000))

    m =
      Realtime.new(:oa_realtime)
      |> server(%{type: "session.updated", session: %{input_audio_format: "g711_ulaw"}})
      |> client(%{type: "input_audio_buffer.append", audio: b64})
      |> client(%{
        type: "conversation.item.create",
        item: %{content: [%{type: "input_audio", audio: b64}]}
      })
      |> server(%{type: "response.audio.delta", delta: b64})
      |> server(%{
        type: "response.done",
        response: %{usage: %{input_tokens: 5, output_tokens: 2}}
      })

    assert {%{audio_seconds_in: 2.0, audio_seconds_out: 0.167, input: 5, output: 2}, true} =
             Realtime.usage(m)

    # audio seconds are priced per second once the catalog (#75) has prices
    assert %{cost_micros: 202} =
             Cost.compute(
               elem(Realtime.usage(m), 0),
               %{"price_input" => 0, "price_audio_second_in" => 100, "price_output" => 1_000_000},
               :oa_realtime
             )

    assert Realtime.b64_bytes(Base.encode64("abcd")) == 4
    assert Realtime.b64_bytes(Base.encode64("abcde")) == 5

    assert %{"delta" => %{"$media" => %{"bytes" => 8_000}}, "type" => "response.audio.delta"} =
             Realtime.strip(%{"type" => "response.audio.delta", "delta" => b64}, :oa_realtime)

    assert %{"type" => "response.text.delta", "delta" => "hi"} =
             Realtime.strip(%{"type" => "response.text.delta", "delta" => "hi"}, :oa_realtime)

    # a client session.update (the provider may reject it) and absurd rates never change the meter
    bogus =
      Realtime.new(:oa_realtime)
      |> client(%{
        type: "session.update",
        session: %{audio: %{input: %{format: %{type: "audio/pcm", rate: 2_000_000_000}}}}
      })
      |> server(%{
        type: "session.updated",
        session: %{audio: %{input: %{format: %{type: "audio/pcm", rate: 10 ** 400}}}}
      })
      |> client(%{type: "input_audio_buffer.append", audio: b64})

    assert {%{audio_seconds_in: 0.167}, false} = Realtime.usage(bogus)

    g =
      Realtime.new(:gm_live)
      |> client(%{realtimeInput: %{mediaChunks: [%{mimeType: "audio/pcm;rate=8000", data: b64}]}})
      |> client(%{
        realtimeInput: %{mediaChunks: [%{mimeType: "audio/pcm;rate=999999", data: b64}]}
      })
      |> client(%{realtimeInput: %{video: %{mimeType: "image/jpeg", data: b64}}})
      # running totals within a turn: the last one counts
      |> server(%{usageMetadata: %{promptTokenCount: 5, responseTokenCount: 1}})
      |> server(%{
        usageMetadata: %{promptTokenCount: 9, cachedContentTokenCount: 4, responseTokenCount: 3}
      })
      |> server(%{serverContent: %{turnComplete: true}})
      # the next turn, still open at the end
      |> server(%{usageMetadata: %{promptTokenCount: 1, thoughtsTokenCount: 2}})

    assert {%{
              audio_seconds_in: 0.75,
              audio_seconds_out: +0.0,
              input: 6,
              cache_read: 4,
              output: 3,
              reasoning: 2
            }, true} = Realtime.usage(g)

    # close reasons are cut on a codepoint boundary
    assert KetWeb.AI.Realtime.cut("ab" <> String.duplicate("é", 3), 5) == "abé"
    assert KetWeb.AI.Realtime.cut("abc", 5) == "abc"

    assert Realtime.setup_model(%{"setup" => %{"model" => "models/gem/x"}}) == "gem/x"

    assert Realtime.put_model(%{"setup" => %{"model" => "gem/x"}}, "x")["setup"]["model"] ==
             "models/x"
  end

  defp client(m, f), do: m |> Realtime.client(JSON.encode!(f)) |> elem(0)
  defp server(m, f), do: m |> Realtime.server(JSON.encode!(f)) |> elem(0)
end
