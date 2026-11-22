Code.require_file("../../../bench/mock-provider/lib/ket_mock_provider.ex", __DIR__)

defmodule KetWeb.AIProxyTest do
  # The AI proxy's passthrough path (04 §2.1, §3.2 to §3.6, §4.2) over a real listener against bench/mock-provider:
  # every built-in apiType non-streamed and streamed, keepalive pings, error envelopes and classification, client
  # abort (cancel and drain), mid-stream failure, connection reuse. Shares the key cache and the AI snapshot: not async.
  use Ket.RepoCase, async: false

  alias Ket.{Keys, Tenancy}
  alias Ket.AI.Providers

  setup do
    previous = Application.get_env(:ket, Ket.AI)
    Application.put_env(:ket, Ket.AI, allow_hosts: ["127.0.0.1"], keepalive_ms: 50)

    test_pid = self()
    handler = "ai-proxy-test-#{System.unique_integer([:positive])}"

    :telemetry.attach(
      handler,
      [:ket, :ai, :request],
      &__MODULE__.forward_event/4,
      test_pid
    )

    on_exit(fn ->
      :telemetry.detach(handler)

      if previous,
        do: Application.put_env(:ket, Ket.AI, previous),
        else: Application.delete_env(:ket, Ket.AI)
    end)

    mock = start_supervised!({KetMock.Provider, notify: test_pid})
    up = "http://127.0.0.1:#{KetMock.Provider.port(mock)}"

    {:ok, org} = Tenancy.create_org(%{slug: "acme", name: "Acme"})
    {:ok, prj} = Tenancy.create_project(%{org_id: org.id, slug: "app", name: "App"})

    {:ok, env} =
      Tenancy.create_environment(%{
        project_id: prj.id,
        slug: "prod",
        name: "P",
        kind: :production
      })

    key = fn kind ->
      {:ok, k, _} = Keys.issue(%{kind: kind, org_id: org.id, env_id: env.id, name: "#{kind}"})
      k
    end

    target = %{org_id: org.id, project_id: prj.id}

    providers =
      for {slug, type, base, settings} <- [
            {"oai", :openai, up <> "/v1", %{"supports_responses" => true}},
            {"or", :openrouter, up <> "/api/v1", %{}},
            {"ant", :anthropic, up, %{}},
            {"gem", :google, up, %{}}
          ],
          into: %{} do
        {:ok, %{row: row}} =
          Providers.create(
            target,
            %{
              slug: slug,
              api_type: type,
              base_url: base,
              settings: settings,
              api_key: "up-#{slug}"
            },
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

    c = %{
      up: up,
      env: env.id,
      target: target,
      port: port,
      providers: providers,
      sk: key.(:sk),
      pk: key.(:pk),
      vk: key.(:vk)
    }

    for {slug, model} <- [{"oai", "gpt"}, {"or", "m"}, {"ant", "claude"}, {"gem", "gemini"}],
        do: allow(c, slug, model)

    c
  end

  @doc false
  def forward_event(_event, measurements, meta, pid), do: send(pid, {:ai, measurements, meta})

  defp allow(c, slug, model, abort \\ :cancel),
    do: {:ok, _} = Providers.set_direct(c.env, c.providers[slug], model, true, abort)

  # --- HTTP client (Mint, passive) ----------------------------------------------------------------------------------

  defp request(c, method, path, headers, body) do
    {:ok, conn} = Mint.HTTP.connect(:http, "127.0.0.1", c.port, mode: :passive)
    {:ok, conn, ref} = Mint.HTTP.request(conn, method, path, headers, body)
    collect(conn, ref, %{status: nil, headers: [], body: "", done: false})
  end

  defp collect(conn, ref, acc) do
    {:ok, conn, responses} = Mint.HTTP.recv(conn, 0, 10_000)

    acc =
      Enum.reduce(responses, acc, fn
        {:status, ^ref, s}, a -> %{a | status: s}
        {:headers, ^ref, h}, a -> %{a | headers: a.headers ++ h}
        {:data, ^ref, d}, a -> %{a | body: a.body <> d}
        {:done, ^ref}, a -> %{a | done: true}
        _, a -> a
      end)

    if acc.done do
      Mint.HTTP.close(conn)
      acc
    else
      collect(conn, ref, acc)
    end
  end

  defp post(c, path, body, headers),
    do:
      request(
        c,
        "POST",
        path,
        [{"content-type", "application/json"} | headers],
        JSON.encode!(body)
      )

  defp bearer(key), do: [{"authorization", "Bearer " <> key}]
  defp h(resp, name), do: resp.headers |> List.keyfind(name, 0) |> then(&(&1 && elem(&1, 1)))
  defp json(resp), do: JSON.decode!(resp.body)

  defp chat(c, model, extra \\ %{}, headers \\ nil),
    do:
      post(
        c,
        "/ai/v1/chat/completions",
        Map.merge(%{model: model, messages: [%{role: "user", content: "hi"}]}, extra),
        headers || bearer(c.sk)
      )

  defp upstream do
    assert_receive {:mock_request, r}, 5_000
    r
  end

  defp event do
    assert_receive {:ai, m, meta}, 10_000
    {m, meta}
  end

  # --- non-streamed -------------------------------------------------------------------------------------------------

  test "openai: passthrough with the upstream model, Bearer auth and Ket headers", c do
    r = chat(c, "oai/gpt")
    assert r.status == 200

    assert %{
             "model" => "gpt",
             "choices" => [%{"message" => %{"content" => "tok tok tok tok tok "}}]
           } = json(r)

    assert "air_" <> _ = h(r, "ket-request-id")
    assert h(r, "ket-provider") == c.providers["oai"]
    assert h(r, "ket-upstream-model") == "gpt"
    assert h(r, "ket-model") == "oai/gpt"
    assert h(r, "ket-attempts") == "1"

    u = upstream()
    assert u.path == "/v1/chat/completions"
    assert {"authorization", "Bearer up-oai"} in u.headers
    refute Enum.any?(u.headers, fn {_, v} -> v =~ "ket_sk_" end)
    assert %{"model" => "gpt"} = JSON.decode!(u.body)

    {m, meta} = event()
    assert %{status: :ok, stream: false, usage_estimated: false, api_type: :openai} = meta
    assert %{output: 5} = meta.usage
    assert meta.request_id == h(r, "ket-request-id")
    assert m.overhead_us >= 0 and m.duration_us >= m.overhead_us
  end

  test "openai Responses, openrouter cost and session_id, anthropic and gemini natively", c do
    r = post(c, "/ai/v1/responses", %{model: "oai/gpt", input: "hi"}, bearer(c.sk))
    assert %{"object" => "response", "model" => "gpt"} = json(r)
    assert upstream().path == "/v1/responses"
    event()

    allow(c, "or", "m;cost=0.25")

    r =
      chat(c, "or/m;cost=0.25", %{provider: %{order: ["x"]}}, [
        {"ket-conversation-id", "conv-9"} | bearer(c.sk)
      ])

    assert r.status == 200
    u = upstream()
    assert u.path == "/api/v1/chat/completions"
    body = JSON.decode!(u.body)
    assert %{"model" => "m;cost=0.25", "session_id" => "conv-9"} = body
    refute Map.has_key?(body, "provider")
    {_, meta} = event()
    assert meta.usage.upstream_cost_micros == 250_000

    r =
      post(c, "/ai/v1/messages", %{model: "ant/claude", max_tokens: 10, messages: []}, [
        {"x-api-key", c.sk},
        {"anthropic-version", "2023-06-01"},
        {"anthropic-beta", "beta-x"}
      ])

    assert %{"type" => "message", "model" => "claude", "stop_reason" => "end_turn"} = json(r)
    u = upstream()
    assert u.path == "/v1/messages"
    assert {"x-api-key", "up-ant"} in u.headers
    assert {"anthropic-beta", "beta-x"} in u.headers
    {_, meta} = event()
    assert %{status: :ok, finish_reason: "end_turn"} = meta

    raw = ~s({"contents":[{"role":"user","parts":[{"text":"hi"}]}]})

    r =
      request(
        c,
        "POST",
        "/ai/v1beta/models/gem/gemini:generateContent",
        [{"x-goog-api-key", c.sk}, {"content-type", "application/json"}],
        raw
      )

    assert %{"candidates" => [_], "modelVersion" => "gemini"} = json(r)
    u = upstream()
    assert u.path == "/v1beta/models/gemini:generateContent"
    assert u.body == raw
    assert {"x-goog-api-key", "up-gem"} in u.headers
    {_, meta} = event()
    assert %{status: :ok, finish_reason: "STOP", usage: %{output: 5}} = meta

    # the Google SDK's ?key= form
    r = request(c, "POST", "/ai/v1/models/gem/gemini:generateContent?key=#{c.sk}", [], raw)
    assert r.status == 200
  end

  test "an idle upstream connection is reused", c do
    chat(c, "oai/gpt")
    first = upstream().conn
    chat(c, "oai/gpt")
    assert upstream().conn == first
  end

  # --- streamed -----------------------------------------------------------------------------------------------------

  test "streams pass through unchanged with exact usage for every format", c do
    r = chat(c, "or/m", %{stream: true})
    assert r.status == 200
    assert h(r, "content-type") =~ "text/event-stream"
    assert h(r, "cache-control") == "no-cache"
    assert String.ends_with?(r.body, "data: [DONE]\n\n")
    # usage was forced on upstream (the mock only sends it when asked)
    assert r.body =~ ~s("usage":{)
    assert %{"stream_options" => %{"include_usage" => true}} = JSON.decode!(upstream().body)
    {m, meta} = event()
    assert %{status: :ok, stream: true, usage_estimated: false, usage: %{output: 5}} = meta
    assert is_integer(m.ttft_us)

    r = post(c, "/ai/v1/responses", %{model: "oai/gpt", input: "hi", stream: true}, bearer(c.sk))
    assert r.body =~ "event: response.completed"
    upstream()
    {_, meta} = event()
    assert %{status: :ok, finish_reason: "completed", usage: %{output: 5}} = meta

    r =
      post(
        c,
        "/ai/v1/messages",
        %{model: "ant/claude", max_tokens: 5, stream: true, messages: []},
        [
          {"x-api-key", c.sk}
        ]
      )

    assert r.body =~ "event: message_start"
    upstream()
    assert String.ends_with?(r.body, "event: message_stop\ndata: " <> last_data(r.body))
    {_, meta} = event()
    assert %{status: :ok, finish_reason: "end_turn", usage: %{output: 5}} = meta
    assert meta.usage.input > 0

    r =
      request(
        c,
        "POST",
        "/ai/v1beta/models/gem/gemini:streamGenerateContent?alt=sse",
        [{"x-goog-api-key", c.sk}],
        ~s({"contents":[]})
      )

    assert r.status == 200
    assert upstream().query == "alt=sse"
    {_, meta} = event()
    assert %{status: :ok, finish_reason: "STOP", usage: %{output: 5}} = meta
  end

  defp last_data(body) do
    body |> String.split("data: ") |> List.last()
  end

  test "a silent upstream gets keepalive pings to the client", c do
    allow(c, "oai", "gpt;chunks=2;chunk_ms=300")
    r = chat(c, "oai/gpt;chunks=2;chunk_ms=300", %{stream: true})
    assert r.body =~ ": ping\n\n"
    {_, meta} = event()
    assert %{status: :ok, usage_estimated: false} = meta
  end

  test "a mid-stream failure ends with the format's error event and estimated usage", c do
    allow(c, "oai", "gpt;chunks=5;fail_after=2")
    r = chat(c, "oai/gpt;chunks=5;fail_after=2", %{stream: true})
    assert r.status == 200
    assert r.body =~ ~s(data: {"error":)
    assert r.body =~ "upstream_error"
    assert String.ends_with?(r.body, "data: [DONE]\n\n")
    {_, meta} = event()
    assert %{status: :upstream_error, usage_estimated: true} = meta
    assert meta.usage.output >= 1

    allow(c, "ant", "claude;fail_after=1")

    r =
      post(
        c,
        "/ai/v1/messages",
        %{model: "ant/claude;fail_after=1", stream: true, messages: []},
        [
          {"x-api-key", c.sk}
        ]
      )

    assert r.body =~ "event: error\ndata: "
  end

  test "client abort: cancel closes the upstream, drain reads it to the end", c do
    allow(c, "oai", "gpt;chunks=40;chunk_ms=20")
    abort_midway(c, "oai/gpt;chunks=40;chunk_ms=20", [])
    mock_conn = upstream().conn
    ref = Process.monitor(mock_conn)
    {_, meta} = event()
    assert %{status: :client_aborted, abort_action: :cancel, usage_estimated: true} = meta
    assert_receive {:DOWN, ^ref, _, _, _}, 5_000

    abort_midway(c, "oai/gpt;chunks=40;chunk_ms=20", [{"ket-on-client-abort", "drain"}])
    {_, meta} = event()
    assert %{status: :client_aborted, abort_action: :drain, usage_estimated: false} = meta
    assert meta.usage.output == 40

    # the direct-model row's on_client_abort applies without the header
    allow(c, "oai", "gpt;chunks=40;chunk_ms=20", :drain)
    abort_midway(c, "oai/gpt;chunks=40;chunk_ms=20", [])
    {_, meta} = event()
    assert meta.abort_action == :drain
  end

  defp abort_midway(c, model, headers) do
    {:ok, sock} = :gen_tcp.connect(~c"127.0.0.1", c.port, [:binary, active: false])
    body = JSON.encode!(%{model: model, stream: true, messages: []})

    head =
      Enum.map_join(
        [{"authorization", "Bearer " <> c.sk}, {"content-type", "application/json"} | headers],
        fn {k, v} -> "#{k}: #{v}\r\n" end
      )

    :ok =
      :gen_tcp.send(
        sock,
        "POST /ai/v1/chat/completions HTTP/1.1\r\nhost: x\r\ncontent-length: #{byte_size(body)}\r\n" <>
          head <> "\r\n" <> body
      )

    wait_for_content(sock, "")
    :gen_tcp.close(sock)
  end

  defp wait_for_content(sock, buf) do
    {:ok, data} = :gen_tcp.recv(sock, 0, 5_000)
    buf = buf <> data
    unless buf =~ "tok ", do: wait_for_content(sock, buf)
  end

  # --- errors -------------------------------------------------------------------------------------------------------

  test "errors before the first byte use the ingress format's envelope", c do
    r = chat(c, "nope/x")
    assert r.status == 404

    assert %{
             "error" => %{"code" => "unknown_model", "ket_request_id" => "air_" <> _, "type" => _}
           } =
             json(r)

    r = chat(c, "oai/not-enabled")
    assert r.status == 403
    assert %{"error" => %{"code" => "model_not_allowed"}} = json(r)

    assert chat(c, "oai/gpt", %{}, bearer(c.pk)).status == 403
    assert chat(c, "oai/gpt", %{}, bearer(c.vk)).status == 403
    assert chat(c, "oai/gpt", %{}, []).status == 401

    r = post(c, "/ai/v1/messages", %{model: "ant/claude", messages: []}, [])
    assert r.status == 401

    assert %{
             "type" => "error",
             "error" => %{"type" => "authentication_error"},
             "ket" => %{"code" => _}
           } = json(r)

    r =
      request(c, "POST", "/ai/v1beta/models/gem/gemini:streamGenerateContent", bearer(c.sk), "{}")

    assert r.status == 400

    assert %{
             "error" => %{
               "status" => "INVALID_ARGUMENT",
               "details" => [%{"code" => "unsupported_feature"}]
             }
           } = json(r)

    # translation between formats arrives with #74
    r = post(c, "/ai/v1/messages", %{model: "oai/gpt", messages: []}, [{"x-api-key", c.sk}])
    assert r.status == 400
    assert %{"ket" => %{"code" => "unsupported_feature"}} = json(r)

    assert request(c, "GET", "/ai/v1/nope", bearer(c.sk), nil).status == 404
  end

  test "upstream errors: auth → provider_auth_failed, 4xx passed through, short 429 retried", c do
    allow(c, "oai", "gpt;status=401")
    r = chat(c, "oai/gpt;status=401")
    assert r.status == 502
    assert %{"error" => %{"code" => "provider_auth_failed"}} = json(r)
    upstream()
    {_, meta} = event()
    assert %{status: :error, error: :provider_auth_failed} = meta

    allow(c, "oai", "gpt;status=400")
    r = chat(c, "oai/gpt;status=400")
    assert r.status == 400
    assert %{"error" => %{"message" => "mock error 400"}} = json(r)
    upstream()

    allow(c, "oai", "gpt;status=429;retry_after=0")
    r = chat(c, "oai/gpt;status=429;retry_after=0")
    assert r.status == 429
    assert h(r, "ket-attempts") == "3"
    assert h(r, "retry-after") == "0"
    for _ <- 1..3, do: upstream()
    refute_received {:mock_request, _}
  end

  test "upstream down → upstream_error in the format's envelope", c do
    {:ok, sock} = :gen_tcp.listen(0, [:binary, ip: {127, 0, 0, 1}])
    {:ok, port} = :inet.port(sock)
    :gen_tcp.close(sock)

    {:ok, %{row: row}} =
      Providers.create(
        c.target,
        %{slug: "down", api_type: :anthropic, base_url: "http://127.0.0.1:#{port}"},
        "t"
      )

    {:ok, _} = Providers.set_direct(c.env, row.id, "m", true, :cancel)
    r = post(c, "/ai/v1/messages", %{model: "down/m", messages: []}, [{"x-api-key", c.sk}])
    assert r.status == 502
    assert %{"ket" => %{"code" => "upstream_error"}} = json(r)
  end

  test "count_tokens: passthrough to anthropic, an estimate elsewhere", c do
    r =
      post(c, "/ai/v1/messages/count_tokens", %{model: "ant/claude", messages: []}, [
        {"x-api-key", c.sk}
      ])

    assert %{"input_tokens" => n} = json(r)
    assert n > 0
    assert upstream().path == "/v1/messages/count_tokens"
    refute h(r, "ket-estimated")

    r =
      post(c, "/ai/v1/messages/count_tokens", %{model: "oai/gpt", messages: []}, [
        {"x-api-key", c.sk}
      ])

    assert %{"input_tokens" => _} = json(r)
    assert h(r, "ket-estimated") == "1"
  end

  test "GET /ai/v1/models lists the direct models an sk key may use", c do
    r = request(c, "GET", "/ai/v1/models", bearer(c.sk), nil)
    ids = for m <- json(r)["data"], do: m["id"]
    assert ids == ["ant/claude", "gem/gemini", "oai/gpt", "or/m"]
    assert %{"data" => []} = json(request(c, "GET", "/ai/v1/models", bearer(c.vk), nil))
  end

  test "an over-cap body is 413 and a preflight is answered", c do
    Application.put_env(:ket, Ket.AI, allow_hosts: ["127.0.0.1"], max_body_bytes: 64)
    r = chat(c, "oai/gpt", %{padding: String.duplicate("x", 200)})
    assert r.status == 413

    r = request(c, "OPTIONS", "/ai/v1/chat/completions", [], nil)
    assert r.status == 204
    assert h(r, "access-control-allow-headers") =~ "x-api-key"
  end

  # --- prompt cache (#77) -------------------------------------------------------------------------------------------

  defp cached_provider(c, slug, type, base, model) do
    prices = %{
      "price_input" => 1_000_000,
      "price_cache_read" => 100_000,
      "price_output" => 2_000_000
    }

    {:ok, %{row: row}} =
      Providers.create(
        c.target,
        %{
          slug: slug,
          api_type: type,
          base_url: base,
          # the mock is not api.openai.com, so the auto prompt_cache_key is opted in
          settings: %{"prices" => %{"*" => prices}, "prompt_cache_key" => true},
          api_key: "up-" <> slug
        },
        "t"
      )

    {:ok, _} = Providers.set_direct(c.env, row.id, model, true, :cancel)
    row.id
  end

  test "cache hits are reported in OpenRouter-shaped usage, streamed and not", c do
    cached_provider(c, "oac", :openai, c.up <> "/v1", "gpt;cache=1")
    msgs = %{messages: [%{role: "system", content: "rules"}, %{role: "user", content: "hi"}]}

    r = chat(c, "oac/gpt;cache=1", msgs)
    assert %{"usage" => u1} = json(r)
    assert %{"prompt_tokens_details" => %{"cached_tokens" => 0}, "is_byok" => true} = u1
    assert u1["cost"] > 0 and u1["cache_discount"] == 0.0
    assert h(r, "ket-cache-read-tokens") == "0"
    key = JSON.decode!(upstream().body)["prompt_cache_key"]
    assert byte_size(key) == 32
    {_, meta} = event()
    assert %{sticky: false, cost_micros: cost1} = meta
    assert cost1 == round(u1["cost"] * 1_000_000)

    r = chat(c, "oac/gpt;cache=1", msgs)
    assert %{"usage" => u2} = json(r)
    read = u2["prompt_tokens_details"]["cached_tokens"]
    assert read > 0 and read == u2["prompt_tokens"] - 1
    assert u2["cost"] < u1["cost"] and u2["cache_discount"] > 0
    assert u2["cost_details"]["upstream_inference_cost"] == u2["cost"]
    assert h(r, "ket-cache-read-tokens") == Integer.to_string(read)
    assert JSON.decode!(upstream().body)["prompt_cache_key"] == key
    {_, meta} = event()
    assert meta.cache_savings_micros > 0 and meta.usage.cache_read == read

    # the hit warmed the derived sticky key; the stream's final usage chunk carries the same fields
    r = chat(c, "oac/gpt;cache=1", Map.put(msgs, :stream, true))
    assert String.ends_with?(r.body, "data: [DONE]

")

    [usage_chunk] =
      for "data: {" <> _ = l <- String.split(r.body, "
"),
          l =~ ~s("usage":{),
          do: JSON.decode!(binary_part(l, 6, byte_size(l) - 6))

    # the stream body is a little longer, so the mock reports its own (larger) cached count
    assert %{"is_byok" => true, "prompt_tokens_details" => %{"cached_tokens" => read3}} =
             usage_chunk["usage"]

    assert read3 >= read

    assert usage_chunk["usage"]["cache_discount"] > 0
    upstream()
    {_, meta} = event()
    assert %{sticky: true, stream: true, usage_estimated: false} = meta
    assert meta.cost_micros == round(usage_chunk["usage"]["cost"] * 1_000_000)

    # a client key is never replaced; an explicit session is sticky from the first request
    chat(c, "oac/gpt;cache=1", Map.merge(msgs, %{prompt_cache_key: "mine", session_id: "s-1"}))
    assert JSON.decode!(upstream().body)["prompt_cache_key"] == "mine"
    {_, meta} = event()
    assert meta.sticky
  end

  test "anthropic: body unchanged, cache reads and writes in ket-cache-* headers", c do
    allow(c, "ant", "claude;cache=1")

    body = %{
      model: "ant/claude;cache=1",
      max_tokens: 10,
      system: [%{type: "text", text: "rules", cache_control: %{type: "ephemeral"}}],
      messages: [%{role: "user", content: "hi"}]
    }

    headers = [{"x-api-key", c.sk}]
    r = post(c, "/ai/v1/messages", body, headers)
    assert %{"usage" => %{"cache_creation_input_tokens" => w}} = json(r)
    refute Map.has_key?(json(r)["usage"], "is_byok")
    assert w > 0 and h(r, "ket-cache-write-tokens") == Integer.to_string(w)
    sent = JSON.decode!(upstream().body)
    assert [%{"cache_control" => %{"type" => "ephemeral"}}] = sent["system"]
    refute Map.has_key?(sent, "prompt_cache_key")
    event()

    r = post(c, "/ai/v1/messages", body, headers)
    assert %{"usage" => %{"cache_read_input_tokens" => ^w}} = json(r)
    assert h(r, "ket-cache-read-tokens") == Integer.to_string(w)
    upstream()
    event()
  end

  test "OpenRouter-style cache_control parts: removed for openai targets, kept for openrouter",
       c do
    part = %{type: "text", text: "doc", cache_control: %{type: "ephemeral"}}
    msgs = %{messages: [%{role: "user", content: [part]}]}

    chat(c, "oai/gpt", msgs)
    sent = upstream().body
    refute sent =~ "cache_control"
    assert %{"messages" => [%{"content" => [%{"text" => "doc"}]}]} = JSON.decode!(sent)
    event()

    chat(c, "or/m", msgs)
    assert upstream().body =~ ~s("cache_control")
    event()
  end
end
