Code.require_file("../../../bench/mock-provider/lib/ket_mock_provider.ex", __DIR__)

defmodule KetWeb.AIParamHealTest do
  # Unsupported params (04 §5.3, as built): OpenAI's max_completion_tokens shape, the one-shot self-heal of a 400
  # unsupported_parameter / unsupported_value and the learned shape, through the proxy and the agent's AgentCall;
  # the provider's own error message in Ket errors and ai_requests.error_message; a row the ClickHouse writer cannot
  # encode is dropped alone (the dev-server crash on route_reason :alias). Shares the AI snapshot, the health table
  # and the spend counters: not async.
  use Ket.RepoCase, async: false

  import ExUnit.CaptureLog

  alias Ket.{Actor, Keys, Ops, Tenancy}

  alias Ket.AI.{
    Adapter,
    AgentCall,
    Attempt,
    Catalog,
    ParamCorrections,
    Provider,
    ProviderRow,
    Providers,
    Spend
  }

  alias Ket.AI.Adapter.OpenAI
  alias Ket.AI.Observe.Writer
  alias Ket.AI.Router.Health
  alias Ket.Audit.Entry
  alias Ket.QueryFixture, as: F
  alias Ket.Tenancy.{Member, Membership}

  @openai_400 ~s({"error":{"message":"Unsupported parameter: 'max_tokens' is not supported with this model. ) <>
                ~s(Use 'max_completion_tokens' instead.","type":"invalid_request_error","param":"max_tokens",) <>
                ~s("code":"unsupported_parameter"}})

  setup_all do
    fx = F.setup_db()
    on_exit(fn -> F.drop(fx) end)
    %{fx: fx}
  end

  setup %{fx: fx} do
    previous = Application.get_env(:ket, Ket.AI)
    Application.put_env(:ket, Ket.AI, allow_hosts: ["127.0.0.1"])
    {:ok, ch} = Ch.start_link(F.conn() ++ [database: fx.db])
    Application.put_env(:ket, Ket.AI.Spend, conn: ch)

    on_exit(fn ->
      Application.delete_env(:ket, Ket.AI.Spend)

      if previous,
        do: Application.put_env(:ket, Ket.AI, previous),
        else: Application.delete_env(:ket, Ket.AI)
    end)

    if Process.whereis(Spend) == nil, do: start_supervised!(Spend)
    :ok = Spend.reset()
    start_supervised!({Writer, conn: ch, read_conn: ch, flush_ms: 3_600_000})

    mock = start_supervised!({KetMock.Provider, notify: self()})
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

    {:ok, sk, _} = Keys.issue(%{kind: :sk, org_id: org.id, env_id: env.id, name: "sk"})

    {:ok, %{row: p}} =
      Providers.create(
        %{org_id: org.id, project_id: prj.id},
        %{slug: "oai", name: "OpenAI", api_type: :openai, base_url: up <> "/v1", api_key: "up"},
        "t"
      )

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

    %{
      ch: ch,
      org: org.id,
      env: env.id,
      provider: p.id,
      prj: prj.id,
      up: up,
      port: port,
      sk: sk,
      owner: %Actor{kind: :member, id: owner.id, org_id: org.id, request_id: "r1"}
    }
  end

  # --- the adapter --------------------------------------------------------------------------------------------------

  defp provider(base_url),
    do: %Provider{
      id: Ket.ID.generate("prv"),
      org_id: Ket.ID.generate("org"),
      owner: :org,
      slug: "openai",
      api_type: :openai,
      base_url: base_url
    }

  defp sent(p, body, opts \\ []) do
    a = struct(%Attempt{format: :oa_chat, upstream_model: "gpt-6-luna", body: body}, opts)
    {:ok, req} = OpenAI.build(p, a, "")
    :json.decode(IO.iodata_to_binary(req.body))
  end

  test "api.openai.com gets max_completion_tokens; other servers keep the client's field unless the catalog says" do
    official = provider("https://api.openai.com/v1")
    assert %{"max_completion_tokens" => 50} = b = sent(official, %{"max_tokens" => 50})
    refute Map.has_key?(b, "max_tokens")
    assert sent(official, %{"max_completion_tokens" => 7})["max_completion_tokens"] == 7
    refute Map.has_key?(sent(official, %{"messages" => []}), "max_completion_tokens")

    generic = provider("http://vllm.local:8000/v1")
    assert %{"max_tokens" => 50} = b = sent(generic, %{"max_tokens" => 50})
    refute Map.has_key?(b, "max_completion_tokens")

    flag = %{"max_tokens_param" => "max_completion_tokens"}
    assert sent(generic, %{"max_tokens" => 50}, catalog: flag)["max_completion_tokens"] == 50

    assert sent(official, %{"max_tokens" => 5}, catalog: %{"max_tokens_param" => "max_tokens"})[
             "max_tokens"
           ] == 5
  end

  test "heal/4 maps or drops a rejected param once and the shape is learned" do
    p = provider("https://api.openai.com/v1")
    a = %Attempt{format: :oa_chat, upstream_model: "m1", body: %{"max_completion_tokens" => 9}}
    body = String.replace(@openai_400, "max_tokens", "max_completion_tokens")

    assert {:ok, %{body: %{"max_tokens" => 9} = b},
            "params: max_completion_tokens sent as max_tokens" <> _} =
             Adapter.heal(p, a, 400, body)

    refute Map.has_key?(b, "max_completion_tokens")
    # learned: the next request goes out as max_tokens first
    assert sent(p, %{"max_completion_tokens" => 3}, upstream_model: "m1")["max_tokens"] == 3

    temp =
      ~s({"error":{"message":"Unsupported value: 'temperature' does not support 0 with this model.",) <>
        ~s("type":"invalid_request_error","param":"temperature","code":"unsupported_value"}})

    a = %Attempt{
      format: :oa_chat,
      upstream_model: "m2",
      body: %{"temperature" => 0, "messages" => []}
    }

    assert :error = Adapter.heal(p, %{a | strict_params: true}, 400, temp)
    assert {:ok, %{body: b}, "params: temperature dropped" <> _} = Adapter.heal(p, a, 400, temp)
    refute Map.has_key?(b, "temperature")
    refute Map.has_key?(sent(p, %{"temperature" => 0}, upstream_model: "m2"), "temperature")

    assert sent(p, %{"temperature" => 0}, upstream_model: "m2", strict_params: true)[
             "temperature"
           ] == 0

    # anything else is not healed: another status, code or param, another apiType, a param the body lacks
    assert :error = Adapter.heal(p, a, 422, temp)
    assert :error = Adapter.heal(p, a, 400, String.replace(temp, "temperature", "seed"))
    assert :error = Adapter.heal(%{p | api_type: :openrouter}, a, 400, temp)
    assert :error = Adapter.heal(p, %{a | body: %{}}, 400, @openai_400)
    assert :error = Adapter.heal(p, a, 400, "<html>bad gateway</html>")
  end

  test "upstream_failure/4 carries the provider's message, code and param, secrets scrubbed" do
    p = %{provider("https://api.openai.com/v1") | name: "OpenAI"}
    e = Adapter.upstream_failure(p, 400, @openai_400, "the model answered 400")
    assert e.code == :upstream_error
    assert e.message =~ "OpenAI: Unsupported parameter: 'max_tokens' is not supported"

    assert %{
             upstream_status: 400,
             upstream_code: "unsupported_parameter",
             upstream_param: "max_tokens"
           } =
             e.details

    key =
      ~s({"error":{"message":"bad key sk-proj-abcdefghijklmnop1234567890","code":"invalid_api_key"}})

    refute Adapter.upstream_failure(p, 401, key, "x").message =~ "abcdefghijklmnop"
    # Anthropic and Gemini envelopes; a body without one keeps the fallback
    an =
      ~s({"type":"error","error":{"type":"invalid_request_error","message":"max_tokens: too big"}})

    assert Adapter.upstream_failure(p, 400, an, "x").details.upstream_type ==
             "invalid_request_error"

    gm = ~s({"error":{"code":400,"message":"Invalid value","status":"INVALID_ARGUMENT"}})
    assert Adapter.upstream_failure(p, 400, gm, "x").details.upstream_code == "400"

    assert Adapter.upstream_failure(p, 502, "<html/>", "the model answered 502").message ==
             "the model answered 502"
  end

  # --- the proxy ----------------------------------------------------------------------------------------------------

  defp post(c, body, headers) do
    {:ok, conn} = Mint.HTTP.connect(:http, "127.0.0.1", c.port, mode: :passive)
    hs = [{"content-type", "application/json"}, {"authorization", "Bearer " <> c.sk} | headers]

    {:ok, conn, ref} =
      Mint.HTTP.request(conn, "POST", "/ai/v1/chat/completions", hs, JSON.encode!(body))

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

  defp h(resp, name), do: for({^name, v} <- resp.headers, do: v)

  defp upstream_bodies do
    receive do
      {:mock_request, %{body: b}} -> [:json.decode(b) | upstream_bodies()]
    after
      0 -> []
    end
  end

  defp chat(c, model, extra, headers \\ []) do
    {:ok, _} = Providers.set_direct(c.env, c.provider, model, true, :cancel)
    body = Map.merge(%{model: "oai/" <> model, messages: [%{role: "user", content: "hi"}]}, extra)
    post(c, body, headers)
  end

  test "the proxy heals max_tokens once with a warning, then sends the learned shape first", c do
    r = chat(c, "gpt-6-luna;reject=max_tokens", %{max_tokens: 50})
    assert r.status == 200, r.body
    assert ["params: max_tokens sent as max_completion_tokens" <> _] = h(r, "ket-warning")
    assert h(r, "ket-attempts") == ["2"]
    assert [%{"max_tokens" => 50}, %{"max_completion_tokens" => 50} = healed] = upstream_bodies()
    refute Map.has_key?(healed, "max_tokens")

    r = chat(c, "gpt-6-luna;reject=max_tokens", %{max_tokens: 60})
    assert r.status == 200 and h(r, "ket-warning") == []
    assert [%{"max_completion_tokens" => 60}] = upstream_bodies()
  end

  test "strict-params keeps a rejected sampling param and the provider's 400 is logged with its message",
       c do
    test_pid = self()
    handler = "param-heal-#{System.unique_integer([:positive])}"

    :telemetry.attach(
      handler,
      [:ket, :ai, :observe, :recorded],
      fn _, _, meta, pid -> send(pid, {:recorded, meta}) end,
      test_pid
    )

    on_exit(fn -> :telemetry.detach(handler) end)

    r =
      chat(c, "o9;reject=temperature", %{temperature: 0}, [{"ket-translation", "strict-params"}])

    assert r.status == 400
    assert r.body =~ "unsupported_value"
    assert [%{"temperature" => 0}] = upstream_bodies()

    rid = r |> h("ket-request-id") |> hd()
    assert_receive {:recorded, %{request_id: ^rid}}, 10_000
    :ok = Writer.flush()

    {:ok, row} =
      Ops.run("ai_requests.get", c.owner, %{"env_id" => c.env, "request_id" => rid}, conn: c.ch)

    assert row.error_message =~ "OpenAI: Unsupported value: 'temperature' does not support 0"

    # without strict-params the same request is healed by dropping it
    r = chat(c, "o9;reject=temperature", %{temperature: 0})
    assert r.status == 200
    assert ["params: temperature dropped" <> _] = h(r, "ket-warning")
  end

  # --- reasoning effort levels (04 §5.3) ---------------------------------------------------------------------------

  test "a passthrough effort is clamped to the target's levels and noted; strict-params refuses it",
       c do
    test_pid = self()
    handler = "effort-#{System.unique_integer([:positive])}"

    :telemetry.attach(
      handler,
      [:ket, :ai, :request],
      fn _, _, meta, pid -> send(pid, {:ai_request, meta}) end,
      test_pid
    )

    on_exit(fn -> :telemetry.detach(handler) end)

    r = chat(c, "gpt-5.2", %{reasoning_effort: "max"})
    assert r.status == 200, r.body
    assert h(r, "x-ket-clamped-params") == ["reasoning_effort=xhigh"]
    assert [%{"reasoning_effort" => "xhigh"}] = upstream_bodies()
    assert_receive {:ai_request, %{clamped_params: ["reasoning_effort=xhigh"]}}, 5_000

    r = chat(c, "gpt-5.2", %{reasoning_effort: "max"}, [{"ket-translation", "strict-params"}])
    assert r.status == 400 and r.body =~ "invalid_input" and r.body =~ "xhigh"
    assert upstream_bodies() == []

    # a listed effort and an unknown model pass unchanged
    r = chat(c, "gpt-5.2", %{reasoning_effort: "none"}, [{"ket-translation", "strict-params"}])
    assert r.status == 200 and h(r, "x-ket-clamped-params") == []
    r = chat(c, "my-local-model", %{reasoning_effort: "max"})
    assert r.status == 200 and h(r, "x-ket-clamped-params") == []
    assert [%{"reasoning_effort" => "none"}, %{"reasoning_effort" => "max"}] = upstream_bodies()

    # the catalog row's levels win over the param matrix
    {:ok, _} =
      Catalog.override(c.prj, c.provider, "my-local-model", %{"effort_levels" => ["low", "high"]})

    r = chat(c, "my-local-model", %{reasoning_effort: "max"})
    assert r.status == 200 and h(r, "x-ket-clamped-params") == ["reasoning_effort=high"]
    assert [%{"reasoning_effort" => "high"}] = upstream_bodies()
  end

  test "an alias's default effort is checked against each target model", c do
    {:ok, _} =
      Ket.AI.Aliases.create(c.prj, %{
        slug: "think",
        default_params: %{"reasoning_effort" => "none"}
      })

    {:ok, _} =
      Ket.AI.Aliases.set_targets(c.env, "think", %{
        targets: [%{provider_id: c.provider, upstream_model: "gpt-5"}],
        retry: %{max_attempts: 1}
      })

    r = post(c, %{model: "think", messages: [%{role: "user", content: "hi"}]}, [])
    assert r.status == 200, r.body
    # gpt-5 has no none: the nearest level it takes
    assert [%{"model" => "gpt-5", "reasoning_effort" => "minimal"}] = upstream_bodies()
    assert h(r, "x-ket-clamped-params") == ["reasoning_effort=minimal"]
  end

  # --- the agent ----------------------------------------------------------------------------------------------------

  test "the agent's model call heals, and an unhealable 400 names the provider's message", c do
    model = "gpt-6-luna;reject=max_completion_tokens"
    {:ok, _} = Providers.set_direct(c.env, c.provider, model, true, :cancel)
    body = %{"messages" => [%{"role" => "user", "content" => "hi"}], "max_tokens" => 100}

    assert {:ok, %{message: %{}}} =
             AgentCall.chat(c.env, "oai/" <> model, body, %{purpose: "fast"})

    assert [%{"max_completion_tokens" => 100}, %{"max_tokens" => 100}] = upstream_bodies()

    model = "gpt-6-luna;reject=max_tokens,max_completion_tokens"
    {:ok, _} = Providers.set_direct(c.env, c.provider, model, true, :cancel)

    assert {:error, e} = AgentCall.chat(c.env, "oai/" <> model, body, %{purpose: "fast"})
    assert e.code == :upstream_error
    assert e.message =~ "OpenAI: Unsupported parameter: 'max_tokens' is not supported"

    assert %{upstream_status: 400, upstream_code: "unsupported_parameter", provider: "oai"} =
             e.details

    assert length(upstream_bodies()) == 2
  end

  # --- tools with reasoning: Responses or the heal (owner bug: ket.agent.fast on gpt-6-luna) ----------------------

  @tools [
    %{
      "type" => "function",
      "function" => %{
        "name" => "get_weather",
        "parameters" => %{"type" => "object", "properties" => %{"city" => %{"type" => "string"}}}
      }
    }
  ]

  test "request_formats/4: api.openai.com takes tools with reasoning as Responses; upstream_api overrides" do
    official = provider("https://api.openai.com/v1")
    generic = provider("http://vllm.local:8000/v1")
    both = %{"tools" => @tools, "reasoning_effort" => "low"}
    fs = OpenAI.formats(official, :chat, "m")

    assert fs == [:oa_chat, :oa_resp]
    assert Adapter.request_formats(official, :oa_chat, both, fs) == [:oa_resp]
    # either alone, `none`, or an oa_resp client: unchanged
    assert Adapter.request_formats(official, :oa_chat, Map.delete(both, "tools"), fs) == fs

    assert Adapter.request_formats(official, :oa_chat, %{both | "reasoning_effort" => "none"}, fs) ==
             fs

    assert Adapter.request_formats(official, :oa_resp, both, fs) == fs
    # other OpenAI-compatible servers keep chat completions
    assert OpenAI.formats(generic, :chat, "m") == [:oa_chat]
    chat = %{official | settings: %{"upstream_api" => "chat"}}
    assert OpenAI.formats(chat, :chat, "m") == [:oa_chat]
    resp = %{generic | settings: %{"upstream_api" => "responses"}}
    assert OpenAI.formats(resp, :chat, "m") == [:oa_resp]
  end

  test "heal/4 sends reasoning_effort as none when OpenAI refuses it with tools, and learns it" do
    p = provider("https://api.openai.com/v1")

    err =
      ~s({"error":{"message":"Function tools with reasoning_effort are not supported for gpt-6-luna in ) <>
        ~s(/v1/chat/completions. To use function tools, use /v1/responses or set reasoning_effort to 'none'.",) <>
        ~s("type":"invalid_request_error","param":"reasoning_effort","code":null}})

    a = %Attempt{
      format: :oa_chat,
      upstream_model: "m3",
      body: %{"tools" => @tools, "reasoning_effort" => "low"}
    }

    assert :error = Adapter.heal(p, %{a | strict_params: true}, 400, err)

    assert {:ok, %{body: %{"reasoning_effort" => "none"}},
            "params: reasoning_effort sent as none" <> _} =
             Adapter.heal(p, a, 400, err)

    assert sent(p, %{"tools" => @tools, "reasoning_effort" => "high"}, upstream_model: "m3")[
             "reasoning_effort"
           ] == "none"

    # another message: dropped
    other = String.replace(err, "set reasoning_effort to 'none'", "remove it")

    assert {:ok, %{body: b}, "params: reasoning_effort dropped" <> _} =
             Adapter.heal(p, %{a | upstream_model: "m4"}, 400, other)

    refute Map.has_key?(b, "reasoning_effort")
  end

  test "the agent's tools + reasoning call heals on chat completions", c do
    # a gpt-5 id: the param matrix gives it reasoning efforts (gpt-* before 5 has none)
    model = "gpt-5-luna;reject=reasoning_effort"
    {:ok, _} = Providers.set_direct(c.env, c.provider, model, true, :cancel)

    body = %{
      "messages" => [%{"role" => "user", "content" => "weather?"}],
      "tools" => @tools,
      "reasoning_effort" => "low"
    }

    assert {:ok, %{message: %{}}} =
             AgentCall.chat(c.env, "oai/" <> model, body, %{purpose: "fast"})

    assert [%{"reasoning_effort" => "low"}, %{"reasoning_effort" => "none"}] = upstream_bodies()
  end

  test "heal/4 also sends none when the body has no reasoning_effort (the model's default is refused)" do
    p = provider("https://api.openai.com/v1")

    err =
      ~s({"error":{"message":"Function tools with reasoning_effort are not supported for gpt-6-luna in ) <>
        ~s(/v1/chat/completions. To use function tools, use /v1/responses or set reasoning_effort to 'none'.",) <>
        ~s("type":"invalid_request_error","param":"reasoning_effort","code":null}})

    a = %Attempt{format: :oa_chat, upstream_model: "m5", body: %{"tools" => @tools}}

    assert {:ok, %{body: %{"reasoning_effort" => "none"}},
            "params: reasoning_effort sent as none (the model refuses its default effort here)"} =
             Adapter.heal(p, a, 400, err)

    # learned: a tools body without an effort goes out with none first; a body without tools stays as sent
    assert sent(p, %{"tools" => @tools}, upstream_model: "m5")["reasoning_effort"] == "none"
    refute Map.has_key?(sent(p, %{"messages" => []}, upstream_model: "m5"), "reasoning_effort")
    # nothing to drop and no 'none' asked: unhealable
    other = String.replace(err, "set reasoning_effort to 'none'", "remove it")
    assert :error = Adapter.heal(p, %{a | upstream_model: "m6"}, 400, other)
  end

  test "the fast agent (tools, no reasoning_effort) heals, saves it, and the saved shape goes out first",
       c do
    model = "gpt-6-luna;reject=reasoning_effort"
    {:ok, _} = Providers.set_direct(c.env, c.provider, model, true, :cancel)
    body = %{"messages" => [%{"role" => "user", "content" => "weather?"}], "tools" => @tools}

    assert {:ok, %{message: %{}}} =
             AgentCall.chat(c.env, "oai/" <> model, body, %{purpose: "fast"})

    assert [first, %{"reasoning_effort" => "none"}] = upstream_bodies()
    refute Map.has_key?(first, "reasoning_effort")

    assert %{^model => %{"force_reasoning_effort" => "none"}} = prow(c).param_corrections

    # a restarted node (no L1) sends the saved correction first
    Health.forget_param_shape(c.provider, model)

    assert {:ok, %{message: %{}}} =
             AgentCall.chat(c.env, "oai/" <> model, body, %{purpose: "fast"})

    assert [%{"reasoning_effort" => "none"}] = upstream_bodies()
  end

  defp responses_provider(c) do
    {:ok, %{row: p}} =
      Providers.create(
        %{org_id: c.org, project_id: c.prj},
        %{
          slug: "oair",
          name: "OpenAI R",
          api_type: :openai,
          base_url: c.up <> "/v1",
          api_key: "up",
          settings: %{"upstream_api" => "responses"}
        },
        "t"
      )

    p.id
  end

  test "upstream_api responses: tool calls round-trip through /responses for the agent and a streamed client",
       c do
    pid = responses_provider(c)
    model = "gpt-5-luna;reject=reasoning_effort;tools=1"
    {:ok, _} = Providers.set_direct(c.env, pid, model, true, :cancel)

    body = %{
      "messages" => [%{"role" => "user", "content" => "weather?"}],
      "tools" => @tools,
      "reasoning_effort" => "low"
    }

    assert {:ok, %{message: %{"tool_calls" => [%{"function" => %{"name" => "get_weather"}}]}}} =
             AgentCall.chat(c.env, "oair/" <> model, body, %{purpose: "fast"})

    assert [%{"input" => [_ | _], "reasoning" => %{"effort" => "low"}, "tools" => [t]}] =
             upstream_bodies()

    assert t["name"] == "get_weather"

    r =
      post(
        c,
        %{
          model: "oair/" <> model,
          messages: [%{role: "user", content: "weather?"}],
          tools: @tools,
          reasoning_effort: "low",
          stream: true
        },
        []
      )

    assert r.status == 200, r.body
    assert r.body =~ ~s("tool_calls")
    assert r.body =~ "get_weather"
    assert r.body =~ ~s("finish_reason":"tool_calls")
    assert r.body =~ "data: [DONE]"
    assert [%{"stream" => true, "reasoning" => %{"effort" => "low"}}] = upstream_bodies()
  end

  # --- the writer ---------------------------------------------------------------------------------------------------

  defp row(c, fields) do
    Map.merge(
      %{
        env_id: c.env,
        ts: DateTime.utc_now(),
        request_id: Ket.ID.generate("air"),
        conversation_id: "",
        message_id: "",
        user_id: nil,
        app_user_id: "",
        key_id: nil,
        key_kind: "",
        provider_slug: "oai",
        provider_id: c.provider,
        model: "ket.agent.fast",
        alias: "ket.agent.fast",
        alias_id: nil,
        upstream_model: "gpt-6-luna",
        route_reason: "alias",
        status: "error",
        http_status: 400,
        error: "upstream_error",
        error_message: "OpenAI: Unsupported parameter: 'max_tokens'",
        stream: false,
        input: 0,
        output: 0,
        cache_read: 0,
        cache_write_5m: 0,
        cache_write_1h: 0,
        reasoning: 0,
        cost_micros: 0,
        upstream_cost_micros: nil,
        usage_estimated: true,
        latency_ms: 120,
        ttft_ms: 0,
        upstream_ms: 0,
        overhead_us: 0,
        retention_days: 30,
        api_type: "openai",
        ingress_format: "oa_chat",
        egress_format: "oa_chat",
        translated: false,
        attempts: 1,
        abort_action: "",
        finish_reason: "",
        client: "",
        trace_id: "",
        properties: %{"agr_id" => ""},
        log_level: "metadata",
        log_level_source: "env",
        body_key: "",
        model_kind: "chat",
        audio_s_in: 0.0,
        audio_s_out: 0.0,
        origin: "ket_agent",
        purpose: "fast"
      },
      fields
    )
  end

  test "a row that does not encode (route_reason :alias) is dropped alone, never the batch", c do
    bad = row(c, %{route_reason: :alias})
    good = row(c, %{})

    log =
      capture_log(fn ->
        Writer.push(bad, nil)
        Writer.push(good, nil)
        assert :ok = Writer.flush()
      end)

    assert log =~ "ai_requests row \"#{bad.request_id}\" dropped: column route_reason"
    assert log =~ ":alias"
    assert Process.alive?(Process.whereis(Writer))

    {:ok, env_bin} = Ket.ID.decode(c.env, "env")

    ids =
      Ch.query!(
        c.ch,
        "SELECT toString(uuid), route_reason, error_message FROM ai_requests WHERE env_id = {e:UUID}",
        %{"e" => Ecto.UUID.cast!(env_bin)}
      ).rows

    {:ok, good_bin} = Ket.ID.decode(good.request_id, "air")
    assert [[uuid, "alias", "OpenAI: Unsupported parameter: 'max_tokens'"]] = ids
    assert {:ok, ^good_bin} = Ecto.UUID.dump(uuid)
  end

  # --- request parameters: settings, catalog, saved corrections (owner item 3b) --------------------------------------

  test "provider settings and the catalog set the max-tokens field, drops and the effort; learned wins" do
    generic = provider("http://vllm.local:8000/v1")

    s = %{
      "max_tokens_param" => "max_completion_tokens",
      "drop_params" => ["temperature", "seed"]
    }

    p = %{generic | settings: s}
    b = sent(p, %{"max_tokens" => 5, "temperature" => 1, "seed" => 3, "top_p" => 1})
    assert b["max_completion_tokens"] == 5 and b["top_p"] == 1
    refute Enum.any?(["max_tokens", "temperature", "seed"], &Map.has_key?(b, &1))
    # strict-params keeps every param, renames only
    assert sent(p, %{"temperature" => 1}, strict_params: true)["temperature"] == 1
    # `auto` is the default rule
    auto = %{generic | settings: %{"max_tokens_param" => "auto"}}
    assert sent(auto, %{"max_tokens" => 5})["max_tokens"] == 5

    # the catalog row replaces the provider's list (an empty one too) and its field; it forces the effort
    cat = %{
      "max_tokens_param" => "max_tokens",
      "drop_params" => [],
      "force_reasoning_effort" => "low"
    }

    b =
      sent(p, %{"max_completion_tokens" => 5, "temperature" => 1, "reasoning_effort" => "high"},
        catalog: cat
      )

    assert %{"max_tokens" => 5, "temperature" => 1, "reasoning_effort" => "low"} = b
    # the effort is replaced only when the client sent one
    refute Map.has_key?(sent(p, %{}, catalog: cat), "reasoning_effort")

    # saved corrections beat the catalog; learned drops add up
    saved = %{
      p
      | param_corrections: %{
          "gpt-6-luna" => %{
            "max_tokens_param" => "max_completion_tokens",
            "drop_params" => ["top_p"]
          }
        }
    }

    b = sent(saved, %{"max_tokens" => 5, "top_p" => 1, "temperature" => 1}, catalog: cat)
    assert b["max_completion_tokens"] == 5
    refute Map.has_key?(b, "top_p")
    assert b["temperature"] == 1
  end

  test "auto_correct_params false: no heal, the provider's 400 goes back" do
    p = %{provider("https://api.openai.com/v1") | settings: %{"auto_correct_params" => false}}
    a = %Attempt{format: :oa_chat, upstream_model: "m9", body: %{"max_tokens" => 9}}
    assert :error = Adapter.heal(p, a, 400, @openai_400)
    assert ParamCorrections.shape(p, "m9", nil).max == nil
  end

  defp prow(c), do: Repo.get!(ProviderRow, c.provider)

  test "a successful heal is saved on the provider, audited, survives the node cache, and undo removes it",
       c do
    model = "gpt-6-luna;reject=max_tokens"
    r = chat(c, model, %{max_tokens: 50})
    assert r.status == 200
    assert [_, _] = upstream_bodies()

    assert %{
             ^model => %{"max_tokens_param" => "max_completion_tokens", "at" => _, "warning" => w}
           } =
             prow(c).param_corrections

    assert w =~ "max_tokens sent as max_completion_tokens"

    assert [
             %{actor_kind: "system", actor_id: "auto-corrected", op: "ai_providers.auto_correct"} =
               a
           ] =
             Repo.all(from(e in Entry, where: e.resource_id == ^c.provider))

    assert a.changes["param_corrections/#{model}"] == [
             nil,
             %{"max_tokens_param" => "max_completion_tokens"}
           ]

    # a restarted node (no L1) still sends the saved shape first; a second heal writes nothing
    Health.forget_param_shape(c.provider, model)
    r = chat(c, model, %{max_tokens: 60})
    assert r.status == 200 and h(r, "ket-warning") == []
    assert [%{"max_completion_tokens" => 60}] = upstream_bodies()

    # the provider view shows it; undo (one field, then the model) clears it everywhere
    {:ok, view} =
      Ops.run("ai_providers.get", c.owner, %{
        "org_id" => c.org,
        "project_id" => c.prj,
        "id" => c.provider
      })

    assert Map.has_key?(view.param_corrections, model)

    input = %{
      "org_id" => c.org,
      "project_id" => c.prj,
      "id" => c.provider,
      "upstream_model" => model
    }

    assert {:error, %{code: :not_found}} =
             Ops.run(
               "ai_providers.undo_correction",
               c.owner,
               Map.put(input, "field", "drop_params")
             )

    {:ok, view} = Ops.run("ai_providers.undo_correction", c.owner, input)
    assert view.param_corrections == %{}
    assert prow(c).param_corrections == %{}
    assert ParamCorrections.shape(row_provider(c), model, nil).max == nil
    assert {:error, %{code: :not_found}} = Ops.run("ai_providers.undo_correction", c.owner, input)

    # the upstream still rejects it: healed (and saved) again
    r = chat(c, model, %{max_tokens: 70})
    assert ["params: max_tokens sent as max_completion_tokens" <> _] = h(r, "ket-warning")
    assert [_, _] = upstream_bodies()
    assert Map.has_key?(prow(c).param_corrections, model)
  end

  test "an org provider's correction is undone at org scope only", c do
    {:ok, %{row: org_p}} =
      Providers.create(
        %{org_id: c.org, project_id: nil},
        %{slug: "orgoai", api_type: :openai, base_url: c.up <> "/v1", api_key: "up"},
        "t"
      )

    saved = %{"m1" => %{"max_tokens_param" => "max_tokens"}}
    org_p |> Ecto.Changeset.change(param_corrections: saved) |> Repo.update!()
    input = %{"org_id" => c.org, "id" => org_p.id, "upstream_model" => "m1"}

    assert {:error, %{code: :invalid_input}} =
             Ops.run("ai_providers.undo_correction", c.owner, Map.put(input, "project_id", c.prj))

    assert Repo.get!(ProviderRow, org_p.id).param_corrections == saved

    assert {:ok, %{param_corrections: pc}} =
             Ops.run("ai_providers.undo_correction", c.owner, input)

    assert pc == %{}
  end

  test "a failed save leaves the healed response alone" do
    # settings that make the save raise stand in for a DB error
    p = Map.put(provider("https://api.openai.com/v1"), :settings, ["bad"])

    a = %Attempt{
      format: :oa_chat,
      correction: {%{"drop_params" => ["top_p"]}, "w"},
      upstream_model: "m1"
    }

    assert capture_log(fn -> assert :ok = Adapter.healed(p, a) end) =~ "auto-correction failed"
  end

  defp row_provider(c),
    do: %{id: c.provider, settings: %{}, param_corrections: prow(c).param_corrections}

  test "save_auto_corrections false heals on this node only; the agent's heal saves too", c do
    {:ok, _, _} =
      Providers.update(
        %{org_id: c.org, project_id: c.prj},
        c.provider,
        %{settings: %{"save_auto_corrections" => false}},
        "t"
      )

    r = chat(c, "o9;reject=temperature", %{temperature: 0})
    assert r.status == 200
    assert ["params: temperature dropped" <> _] = h(r, "ket-warning")
    assert prow(c).param_corrections == %{}

    {:ok, _, _} =
      Providers.update(%{org_id: c.org, project_id: c.prj}, c.provider, %{settings: %{}}, "t")

    model = "gpt-6-luna;reject=max_completion_tokens"
    {:ok, _} = Providers.set_direct(c.env, c.provider, model, true, :cancel)
    body = %{"messages" => [%{"role" => "user", "content" => "hi"}], "max_tokens" => 100}
    assert {:ok, _} = AgentCall.chat(c.env, "oai/" <> model, body, %{purpose: "fast"})
    assert %{^model => %{"max_tokens_param" => "max_tokens"}} = prow(c).param_corrections
  end

  test "settings and catalog fields are validated" do
    assert {:error, %{details: %{errors: %{"drop_params" => [_]}}}} =
             Catalog.validate(%{"drop_params" => ["stream"]})

    assert {:ok, _} =
             Catalog.validate(%{
               "drop_params" => ["top_p"],
               "force_reasoning_effort" => "none"
             })

    cs =
      ProviderRow.changeset(%ProviderRow{}, %{
        settings: %{"drop_params" => ["model"], "max_tokens_param" => "x"}
      })

    errors = for {:settings, {m, _}} <- cs.errors, do: m
    assert Enum.any?(errors, &(&1 =~ "drop_params lists"))
    assert Enum.any?(errors, &(&1 =~ "max_tokens_param is auto"))
  end
end
