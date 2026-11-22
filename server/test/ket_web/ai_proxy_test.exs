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
      mock_port: KetMock.Provider.port(mock),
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
    # sk callers always get the usage event of 04 §25.4 after the upstream's own events
    [relayed, _usage] = String.split(r.body, "event: ket.usage\n")
    assert String.ends_with?(relayed, "event: message_stop\ndata: " <> last_data(relayed))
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
    assert meta.usage.output == 40

    # the request header wins over the model's drain
    abort_midway(c, "oai/gpt;chunks=40;chunk_ms=20", [{"ket-on-client-abort", "cancel"}])
    {_, meta} = event()
    assert %{abort_action: :cancel, usage_estimated: true} = meta
  end

  test "client abort: a KEX when policy is decided at abort time with its variables", c do
    model = "gpt;chunks=40;chunk_ms=20"

    allow(c, "oai", model, %{
      when: ~s(request.properties.resumable == "1" || stream.output_tokens_est > 100000)
    })

    # false → cancel, usage estimated from the content seen
    abort_midway(c, "oai/" <> model, [])
    {_, meta} = event()
    assert %{status: :client_aborted, abort_action: :cancel, usage_estimated: true} = meta
    assert meta.usage.output < 40

    # true via ket-properties → drain to the end, exact usage
    abort_midway(c, "oai/" <> model, [{"ket-properties", ~s({"resumable":"1"})}])
    {_, meta} = event()
    assert %{status: :client_aborted, abort_action: :drain, usage_estimated: false} = meta
    assert meta.usage.output == 40

    # stream progress and target variables
    allow(c, "oai", model, %{
      when:
        ~s(stream.elapsed_ms >= 0 && provider.slug == "oai" && key.kind == "sk" && request.stream)
    })

    abort_midway(c, "oai/" <> model, [])
    {_, meta} = event()
    assert meta.abort_action == :drain
  end

  test "client abort: the env's drain_max_ms cuts a drain (drain_cut, usage estimated)", c do
    env = Ket.Tenancy.get_environment(c.env)
    {:ok, _} = Ket.Tenancy.update_environment(env, %{settings: %{"ai" => %{"drain_max_ms" => 1}}})
    Ket.AI.Snapshot.flush(c.env, nil)

    allow(c, "oai", "gpt;chunks=40;chunk_ms=20", :drain)
    abort_midway(c, "oai/gpt;chunks=40;chunk_ms=20", [])
    {_, meta} = event()
    assert %{status: :client_aborted, abort_action: :drain_cut, usage_estimated: true} = meta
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

    # a lossy translation (an Anthropic server tool to an OpenAI target) is refused before any upstream call
    r =
      post(
        c,
        "/ai/v1/messages",
        %{
          model: "oai/gpt",
          max_tokens: 10,
          tools: [%{type: "web_search_20250305", name: "web_search"}],
          messages: [%{role: "user", content: "x"}]
        },
        [{"x-api-key", c.sk}]
      )

    assert r.status == 400
    assert %{"ket" => %{"code" => "unsupported_feature"}} = json(r)
    refute_receive {:mock_request, _}, 50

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
    # count calls are free: no usage to cost or budget
    assert {_, %{status: :ok, usage: nil}} = event()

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

  # --- aliases (#75) ------------------------------------------------------------------------------------------------

  test "an alias routes to its target with default params, overrides and Ket headers", c do
    {:ok, _} =
      Ket.AI.Aliases.create(c.target.project_id, %{
        slug: "smart",
        default_params: %{"temperature" => 0.5, "max_tokens" => 10}
      })

    {:ok, _} =
      Ket.AI.Aliases.set_targets(c.env, "smart", %{
        targets: [
          %{
            provider_id: c.providers["oai"],
            upstream_model: "gpt",
            params_override: %{"max_tokens" => 99}
          }
        ],
        retry: %{max_attempts: 1}
      })

    r = chat(c, "smart", %{temperature: 0.9})
    assert r.status == 200
    assert h(r, "ket-model") == "smart"
    assert h(r, "ket-route-reason") == "alias"
    assert h(r, "ket-upstream-model") == "gpt"

    assert %{"model" => "gpt", "temperature" => 0.9, "max_tokens" => 99} =
             JSON.decode!(upstream().body)

    {_m, meta} = event()
    assert meta.model == "smart"
    assert "mdl_" <> _ = meta.alias_id

    # the alias is listed first, for every key kind
    ids =
      for m <- json(request(c, "GET", "/ai/v1/models", bearer(c.sk), nil))["data"], do: m["id"]

    assert hd(ids) == "smart"

    # a vk key lists the aliases it may use (#82)
    {:ok, vk, _, _} =
      Ket.AI.Budgets.create_virtual_key(
        %{id: c.env},
        c.target.org_id,
        %{name: "vk smart", allowed_aliases: ["smart"]},
        nil
      )

    assert %{"data" => [%{"id" => "smart"}]} =
             json(request(c, "GET", "/ai/v1/models", bearer(vk), nil))
  end

  test "count_tokens through an alias does not get its generation params", c do
    {:ok, _} =
      Ket.AI.Aliases.create(c.target.project_id, %{
        slug: "smart",
        default_params: %{"temperature" => 0.5, "max_tokens" => 10}
      })

    {:ok, _} =
      Ket.AI.Aliases.set_targets(c.env, "smart", %{
        targets: [%{provider_id: c.providers["ant"], upstream_model: "claude"}]
      })

    r =
      post(c, "/ai/v1/messages/count_tokens", %{model: "smart", messages: []}, [
        {"x-api-key", c.sk}
      ])

    assert r.status == 200
    body = JSON.decode!(upstream().body)
    assert body["model"] == "claude"
    refute Map.has_key?(body, "temperature") or Map.has_key?(body, "max_tokens")
  end

  test "an alias of another kind is refused on a chat endpoint; no model needs alias default",
       c do
    {:ok, _} = Ket.AI.Aliases.create(c.target.project_id, %{slug: "emb", kind: "embedding"})

    {:ok, _} =
      Ket.AI.Aliases.set_targets(c.env, "emb", %{
        targets: [%{provider_id: c.providers["oai"], upstream_model: "text-embedding-3-small"}]
      })

    r = chat(c, "emb")
    assert r.status == 400
    assert %{"error" => %{"code" => "invalid_input", "message" => m}} = json(r)
    assert m =~ "embedding"

    r = chat(c, nil)
    assert r.status == 404
    assert %{"error" => %{"code" => "unknown_model"}} = json(r)

    {:ok, _} =
      Ket.AI.Aliases.set_targets(c.env, "default", %{
        targets: [%{provider_id: c.providers["ant"], upstream_model: "claude"}]
      })

    r =
      post(c, "/ai/v1/messages", %{max_tokens: 5, messages: [%{role: "user", content: "hi"}]}, [
        {"x-api-key", c.sk}
      ])

    assert r.status == 200
    assert h(r, "ket-model") == "default"
    assert upstream().path == "/v1/messages"
  end

  test "an over-cap body is 413 and a preflight is answered", c do
    Application.put_env(:ket, Ket.AI, allow_hosts: ["127.0.0.1"], max_body_bytes: 64)
    r = chat(c, "oai/gpt", %{padding: String.duplicate("x", 200)})
    assert r.status == 413

    r = request(c, "OPTIONS", "/ai/v1/chat/completions", [], nil)
    assert r.status == 204
    assert h(r, "access-control-allow-headers") =~ "x-api-key"
  end

  # --- translation (#74, 04 §5) --------------------------------------------------------------------------------------

  # every ingress format against every built-in target that does not serve it natively (§5.1)
  @cells [
    {:oa_chat, "ant", "claude", "/v1/messages"},
    {:oa_chat, "gem", "gemini", "/v1beta/models/gemini;tools=1;think=1:generateContent"},
    {:oa_resp, "ant", "claude", "/v1/messages"},
    {:oa_resp, "gem", "gemini", "/v1beta/models/gemini;tools=1;think=1:generateContent"},
    {:an_msg, "oai", "gpt", "/v1/chat/completions"},
    {:an_msg, "gem", "gemini", "/v1beta/models/gemini;tools=1;think=1:generateContent"},
    {:gm_gen, "oai", "gpt", "/v1/chat/completions"},
    {:gm_gen, "or", "m", "/api/v1/chat/completions"},
    {:gm_gen, "ant", "claude", "/v1/messages"}
  ]

  defp ingress(c, :oa_chat, model, extra),
    do:
      post(
        c,
        "/ai/v1/chat/completions",
        Map.merge(%{model: model, messages: [%{role: "user", content: "weather?"}]}, extra),
        bearer(c.sk)
      )

  defp ingress(c, :oa_resp, model, extra),
    do:
      post(
        c,
        "/ai/v1/responses",
        Map.merge(%{model: model, input: "weather?"}, extra),
        bearer(c.sk)
      )

  defp ingress(c, :an_msg, model, extra),
    do:
      post(
        c,
        "/ai/v1/messages",
        Map.merge(
          %{model: model, max_tokens: 100, messages: [%{role: "user", content: "weather?"}]},
          extra
        ),
        [{"x-api-key", c.sk}]
      )

  defp ingress(c, :gm_gen, model, extra) do
    {stream, extra} = Map.pop(extra, :stream, false)
    action = if stream, do: "streamGenerateContent?alt=sse", else: "generateContent"
    body = Map.merge(%{contents: [%{role: "user", parts: [%{text: "weather?"}]}]}, extra)
    post(c, "/ai/v1beta/models/#{model}:#{action}", body, [{"x-goog-api-key", c.sk}])
  end

  # the tool call and the reasoning of the mock (tools=1, think=1), read back in the client's format
  defp tool_call(:oa_chat, %{"choices" => [%{"message" => m, "finish_reason" => f}]}) do
    [%{"function" => %{"name" => name, "arguments" => args}}] = m["tool_calls"]
    {name, JSON.decode!(args), f, m["content"], m["reasoning"]}
  end

  defp tool_call(:oa_resp, %{"output" => out, "status" => status}) do
    %{"name" => name, "arguments" => args} = Enum.find(out, &(&1["type"] == "function_call"))
    text = for %{"type" => "message", "content" => [%{"text" => t}]} <- out, do: t
    rs = for %{"type" => "reasoning", "summary" => [%{"text" => t}]} <- out, do: t
    {name, JSON.decode!(args), status, Enum.join(text), Enum.join(rs)}
  end

  defp tool_call(:an_msg, %{"content" => content, "stop_reason" => stop}) do
    %{"name" => name, "input" => input} = Enum.find(content, &(&1["type"] == "tool_use"))
    text = for %{"type" => "text", "text" => t} <- content, do: t
    thinking = for %{"type" => "thinking", "thinking" => t} <- content, do: t
    {name, input, stop, Enum.join(text), Enum.join(thinking)}
  end

  defp tool_call(:gm_gen, %{
         "candidates" => [%{"content" => %{"parts" => parts}, "finishReason" => f}]
       }) do
    %{"functionCall" => %{"name" => name, "args" => args}} =
      Enum.find(parts, & &1["functionCall"])

    text = for %{"text" => t} = p <- parts, p["thought"] != true, do: t
    thought = for %{"text" => t, "thought" => true} <- parts, do: t
    {name, args, f, Enum.join(text), Enum.join(thought)}
  end

  @tool_stop %{oa_chat: "tool_calls", oa_resp: "completed", an_msg: "tool_use", gm_gen: "STOP"}

  test "translation: every ingress format to every target that does not serve it, with tools and reasoning",
       c do
    for {from, slug, model, path} <- @cells do
      upstream_model = model <> ";tools=1;think=1"
      allow(c, slug, upstream_model)
      r = ingress(c, from, "#{slug}/#{upstream_model}", %{})
      assert r.status == 200, "#{from} → #{slug}: #{r.body}"
      assert h(r, "content-type") =~ "application/json"

      {name, args, stop, text, thought} = tool_call(from, json(r))
      assert name == "get_weather" and args == %{"city" => "Paris"}, "#{from} → #{slug}"
      assert stop == @tool_stop[from], "#{from} → #{slug}"
      assert text =~ "tok"
      assert thought == "mock thought", "#{from} → #{slug}"

      u = upstream()
      assert u.path == path, "#{from} → #{slug}"
      {_, meta} = event()

      assert %{status: :ok, translated: true, ingress_format: ^from, usage_estimated: false} =
               meta

      assert meta.egress_format != from
      assert meta.usage.output == 5
    end
  end

  # the client's stream rebuilt from its SSE: {text, tool name, tool args, stop}
  defp stream_summary(:oa_chat, events) do
    deltas = for %{"choices" => [%{"delta" => d} | _]} <- events, do: d
    calls = for d <- deltas, tc <- d["tool_calls"] || [], do: tc

    stop =
      Enum.find_value(events, fn
        %{"choices" => [%{"finish_reason" => f} | _]} when is_binary(f) -> f
        _ -> nil
      end)

    name = Enum.find_value(calls, & &1["function"]["name"])
    args = Enum.map_join(calls, &(&1["function"]["arguments"] || ""))
    {Enum.map_join(deltas, &(&1["content"] || "")), name, args, stop}
  end

  defp stream_summary(:oa_resp, events) do
    text = for %{"type" => "response.output_text.delta", "delta" => d} <- events, do: d

    args =
      for %{"type" => "response.function_call_arguments.delta", "delta" => d} <- events, do: d

    name =
      Enum.find_value(events, fn
        %{"type" => "response.output_item.added", "item" => %{"name" => n}} -> n
        _ -> nil
      end)

    # the ket.usage event (04 §25.4, sk callers) follows response.completed
    %{"response" => %{"status" => status}} =
      events |> Enum.reject(&(&1["type"] == "ket.usage")) |> List.last()

    {Enum.join(text), name, Enum.join(args), status}
  end

  defp stream_summary(:an_msg, events) do
    text = for %{"delta" => %{"type" => "text_delta", "text" => t}} <- events, do: t
    args = for %{"delta" => %{"type" => "input_json_delta", "partial_json" => a}} <- events, do: a

    name =
      Enum.find_value(events, fn
        %{"content_block" => %{"type" => "tool_use", "name" => n}} -> n
        _ -> nil
      end)

    stop =
      Enum.find_value(events, fn
        %{"type" => "message_delta", "delta" => %{"stop_reason" => s}} -> s
        _ -> nil
      end)

    {Enum.join(text), name, Enum.join(args), stop}
  end

  defp stream_summary(:gm_gen, events) do
    parts =
      for %{"candidates" => [%{"content" => %{"parts" => ps}} | _]} <- events, p <- ps, do: p

    text = for %{"text" => t} = p <- parts, p["thought"] != true, do: t
    call = Enum.find_value(parts, & &1["functionCall"])

    stop =
      Enum.find_value(events, fn
        %{"candidates" => [%{"finishReason" => f} | _]} -> f
        _ -> nil
      end)

    {Enum.join(text), call["name"], JSON.encode!(call["args"]), stop}
  end

  defp sse_events(body) do
    body
    |> String.replace("\r\n", "\n")
    |> String.split("\n\n", trim: true)
    |> Enum.flat_map(fn frame ->
      for "data: " <> d <- String.split(frame, "\n"), d != "[DONE]", do: JSON.decode!(d)
    end)
  end

  test "translation: streams in every cell keep text, tool calls, stop reasons and exact usage",
       c do
    for {from, slug, model, path} <- @cells do
      upstream_model = model <> ";tools=1;think=1"
      allow(c, slug, upstream_model)
      r = ingress(c, from, "#{slug}/#{upstream_model}", %{stream: true})
      assert r.status == 200, "#{from} → #{slug}: #{r.body}"
      assert h(r, "content-type") =~ "text/event-stream"

      {text, name, args, stop} = stream_summary(from, sse_events(r.body))
      assert text == "tok tok tok tok tok ", "#{from} → #{slug}"

      assert name == "get_weather" and JSON.decode!(args) == %{"city" => "Paris"},
             "#{from} → #{slug}"

      assert stop == @tool_stop[from], "#{from} → #{slug}"
      if from == :oa_chat, do: assert(String.ends_with?(r.body, "data: [DONE]\n\n"))

      u = upstream()
      assert String.replace(u.path, "streamGenerateContent", "generateContent") == path
      {_, meta} = event()
      assert %{status: :ok, translated: true, stream: true, usage_estimated: false} = meta
      assert meta.usage.output == 5
    end
  end

  test "translation headers: dropped sampling params, clamped efforts, warnings", c do
    allow(c, "ant", "claude-opus-5-5")

    r =
      ingress(c, :oa_chat, "ant/claude-opus-5-5", %{
        temperature: 0.2,
        top_p: 0.5,
        reasoning_effort: "minimal",
        messages: [
          %{
            role: "user",
            content: [
              %{type: "image_url", image_url: %{url: "data:image/png;base64,AAAA", detail: "low"}}
            ]
          }
        ]
      })

    assert r.status == 200
    assert h(r, "x-ket-dropped-params") == "temperature,top_p"
    assert h(r, "x-ket-clamped-params") == "reasoning_effort=low"
    assert h(r, "access-control-expose-headers") =~ "x-ket-dropped-params"
    body = JSON.decode!(upstream().body)
    refute Map.has_key?(body, "temperature")

    assert %{
             "thinking" => %{"type" => "adaptive"},
             "output_config" => %{"effort" => "low"},
             "max_tokens" => 16_000
           } = body

    {_, meta} = event()
    assert meta.dropped_params == ["temperature", "top_p"]

    # Gemini has no mid-conversation system messages and no parallel-tool control: both warned about
    r =
      ingress(c, :oa_chat, "gem/gemini", %{
        parallel_tool_calls: false,
        messages: [%{role: "user", content: "a"}, %{role: "system", content: "be brief"}]
      })

    assert r.status == 200
    warnings = for {"ket-warning", w} <- r.headers, do: w
    assert warnings == ["parallel_tool_calls_ignored", "system_merged"]

    assert %{"systemInstruction" => %{"parts" => [%{"text" => "be brief"}]}} =
             JSON.decode!(upstream().body)

    event()

    # strict-params refuses instead of dropping
    r =
      post(
        c,
        "/ai/v1/chat/completions",
        %{
          model: "ant/claude-opus-5-5",
          temperature: 0.2,
          messages: [%{role: "user", content: "x"}]
        },
        [
          {"ket-translation", "strict-params"} | bearer(c.sk)
        ]
      )

    assert r.status == 400
    assert %{"error" => %{"code" => "unsupported_feature"}} = json(r)
  end

  test "translation modes: a forced tool_choice Opus rejects is 400 strict, auto in lenient", c do
    allow(c, "ant", "claude-opus-5-5")
    tools = [%{type: "function", function: %{name: "get_weather", parameters: %{type: "object"}}}]
    extra = %{tools: tools, tool_choice: "required"}

    r = ingress(c, :oa_chat, "ant/claude-opus-5-5", extra)
    assert r.status == 400

    assert %{"error" => %{"code" => "unsupported_feature", "type" => "invalid_request_error"}} =
             json(r)

    event()

    r =
      post(
        c,
        "/ai/v1/chat/completions",
        Map.merge(
          %{model: "ant/claude-opus-5-5", messages: [%{role: "user", content: "x"}]},
          extra
        ),
        [
          {"ket-translation", "lenient"} | bearer(c.sk)
        ]
      )

    assert r.status == 200
    assert h(r, "x-ket-clamped-params") == "tool_choice=auto"

    assert %{"tool_choice" => %{"type" => "auto"}, "tools" => [%{"strict" => true}]} =
             JSON.decode!(upstream().body)
  end

  test "translation: upstream errors come back in the ingress envelope with the provider's status",
       c do
    allow(c, "ant", "claude;status=400")
    r = ingress(c, :oa_chat, "ant/claude;status=400", %{})
    assert r.status == 400

    assert %{
             "error" => %{
               "message" => "provider (an_msg): mock error 400",
               "type" => "invalid_request_error"
             }
           } = json(r)

    allow(c, "oai", "gpt;status=404")
    r = ingress(c, :gm_gen, "oai/gpt;status=404", %{})
    assert r.status == 404

    assert %{"error" => %{"status" => "NOT_FOUND", "details" => [%{"code" => "upstream_error"}]}} =
             json(r)
  end

  test "translation: image and document URLs are fetched and inlined for Gemini (SSRF-guarded egress)",
       c do
    url = "http://127.0.0.1:#{c.mock_port}/media/dot.png"

    Application.put_env(:ket, Ket.AI,
      allow_hosts: ["127.0.0.1"],
      media_allow_hosts: ["127.0.0.1"]
    )

    r =
      ingress(c, :oa_chat, "gem/gemini", %{
        messages: [
          %{
            role: "user",
            content: [
              %{type: "text", text: "what?"},
              %{type: "image_url", image_url: %{url: url}}
            ]
          }
        ]
      })

    assert r.status == 200
    _media = upstream()

    %{"contents" => [%{"parts" => [_, %{"inlineData" => inline}]}]} =
      JSON.decode!(upstream().body)

    assert inline == %{
             "mimeType" => "image/png",
             "data" => Base.encode64(<<137, 80, 78, 71, 13, 10, 26, 10, "mock">>)
           }

    # the provider allowlist does not open loopback to caller-chosen media URLs (review D #74)
    Application.put_env(:ket, Ket.AI, allow_hosts: ["127.0.0.1"])

    r =
      ingress(c, :oa_chat, "gem/gemini", %{
        messages: [%{role: "user", content: [%{type: "image_url", image_url: %{url: url}}]}]
      })

    assert r.status == 400
    assert %{"error" => %{"code" => "invalid_input"}} = json(r)
  end

  test "translation: count_tokens goes to the target's own endpoint", c do
    r =
      post(
        c,
        "/ai/v1/messages/count_tokens",
        %{model: "gem/gemini", messages: [%{role: "user", content: "hi"}]},
        [{"x-api-key", c.sk}]
      )

    assert %{"input_tokens" => n} = json(r)
    assert n > 0
    u = upstream()
    assert u.path == "/v1beta/models/gemini:countTokens"
    assert %{"generateContentRequest" => %{"model" => "models/gemini"}} = JSON.decode!(u.body)

    r =
      request(
        c,
        "POST",
        "/ai/v1beta/models/ant/claude:countTokens",
        [{"x-goog-api-key", c.sk}],
        ~s({"contents":[{"parts":[{"text":"hi"}]}]})
      )

    assert %{"totalTokens" => _} = json(r)
    assert upstream().path == "/v1/messages/count_tokens"
  end

  test "translation: a provider response Ket cannot translate is a 502 that keeps the usage", c do
    allow(c, "gem", "gemini;code=1")
    r = ingress(c, :oa_chat, "gem/gemini;code=1", %{})
    assert r.status == 502
    assert %{"error" => %{"code" => "upstream_error"}} = json(r)
    _ = upstream()
    {_, meta} = event()
    assert %{status: :upstream_error, usage_estimated: false, usage: %{output: 5}} = meta
  end

  test "translation: count_tokens translated to the target's endpoint records no usage", c do
    post(
      c,
      "/ai/v1/messages/count_tokens",
      %{model: "gem/gemini", messages: [%{role: "user", content: "hi"}]},
      [{"x-api-key", c.sk}]
    )

    _ = upstream()
    assert {_, %{status: :ok, usage: nil, usage_estimated: false}} = event()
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

    # the last usage chunk is Ket's own (usage included for sk callers, 04 §25.4)
    usage_chunk =
      List.last(
        for "data: {" <> _ = l <- String.split(r.body, "
"),
            l =~ ~s("usage":{),
            do: JSON.decode!(binary_part(l, 6, byte_size(l) - 6))
      )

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
    refute Map.has_key?(json(r)["usage"], "prompt_tokens")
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
