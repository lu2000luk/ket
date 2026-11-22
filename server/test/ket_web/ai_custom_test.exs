Code.require_file("../../../bench/mock-provider/lib/ket_mock_provider.ex", __DIR__)

defmodule KetWeb.AICustomTest do
  # The `custom` apiType (04 §4.4, #139) end to end: a real listener, the real dispatcher, Runtime.invoke and bridge,
  # and a stand-in workerd whose conversion "script" (Converter, the Elixir twin of
  # bench/ai_custom_stream/mock_convert.js) maps every chat client format to bench/mock-provider's bespoke
  # `/custom/generate` wire format and back: non-streamed, streamed through convertStream, synthesized streams,
  # fail-closed script errors, convertError verdicts, the inline cap, ai_providers.simulate_convert and the deploy
  # validation. Node-global state (registry, runtime tables, AI snapshot): not async.
  use Ket.RepoCase, async: false

  alias Ket.{Actor, Keys, Ops, Tenancy}
  alias Ket.AI.Adapter.Custom
  alias Ket.AI.Providers
  alias Ket.Scripts.{Bridge, Dispatch, Manifest, Runtime, Store, Version}
  alias Ket.Tenancy.{Member, Membership}

  defmodule Converter do
    @moduledoc false
    # the conversion script: hook name, ctx → result (or {:throw, msg})

    def run("convertRequest", %{"model" => %{"upstreamModel" => "boom"}}), do: {:throw, "boom"}
    def run("convertRequest", %{"model" => %{"upstreamModel" => "bad"}}), do: {:ok, 42}

    def run("convertRequest", ctx) do
      req = ctx["request"]

      {:ok,
       %{
         "url" => "/custom/generate",
         "headers" => %{"authorization" => "Bearer {{apiKey}}", "x-script" => "1"},
         "body" => %{
           "model" => ctx["model"]["upstreamModel"],
           "input" => prompt(ctx["clientFormat"], req["body"]),
           "stream" => req["stream"]
         }
       }}
    end

    def run("convertResponse", ctx) do
      up = ctx["upstream"]["body"]
      t = up["tokens"]

      {:ok,
       %{
         "body" => body(ctx["clientFormat"], ctx["model"]["upstreamModel"], up["text"], t),
         "usage" => %{"inputTokens" => t["in"], "outputTokens" => t["out"]}
       }}
    end

    # an upstream exception mid-stream, turned into the client's error event and reported as `error`
    def run("convertStream", %{"model" => %{"upstreamModel" => "midfail"}}) do
      {:ok,
       %{
         "emit" => [%{"data" => ~s({"error":{"message":"throttled"}})}],
         "usage" => %{"inputTokens" => 3, "outputTokens" => 1},
         "error" => %{"code" => "rate_limited", "message" => "throttled"}
       }}
    end

    def run("convertStream", ctx) do
      fmt = ctx["clientFormat"]
      state = ctx["state"] || %{"started" => false}
      head = if state["started"], do: [], else: start(fmt)

      {emit, usage} =
        Enum.reduce(ctx["events"], {head, nil}, fn
          %{"event" => "token", "data" => d}, {acc, u} ->
            {acc ++ delta(fmt, Jason.decode!(d)["t"]), u}

          %{"event" => "done", "data" => d}, {acc, _} ->
            t = Jason.decode!(d)["tokens"]
            {acc ++ stop(fmt, t), %{"inputTokens" => t["in"], "outputTokens" => t["out"]}}

          _, acc ->
            acc
        end)

      {:ok, %{"emit" => emit, "state" => %{"started" => true}, "usage" => usage}}
    end

    def run("convertError", ctx) do
      fault = get_in(ctx, ["upstream", "body", "fault"]) || %{}

      {:ok,
       %{
         "action" => "fatal",
         "code" => "upstream_error",
         "message" => "fault: #{fault["reason"]}"
       }}
    end

    defp prompt("openai.chat", b), do: Enum.map_join(b["messages"], "\n", & &1["content"])
    defp prompt("anthropic.messages", b), do: Enum.map_join(b["messages"], "\n", & &1["content"])
    defp prompt("openai.responses", b), do: b["input"]

    defp prompt("gemini.generate", b),
      do: b["contents"] |> Enum.flat_map(& &1["parts"]) |> Enum.map_join("\n", & &1["text"])

    defp body("openai.chat", model, text, t),
      do: %{
        "id" => "chatcmpl-c",
        "object" => "chat.completion",
        "model" => model,
        "choices" => [
          %{
            "index" => 0,
            "message" => %{"role" => "assistant", "content" => text},
            "finish_reason" => "stop"
          }
        ],
        "usage" => %{"prompt_tokens" => t["in"], "completion_tokens" => t["out"]}
      }

    defp body("anthropic.messages", model, text, t),
      do: %{
        "id" => "msg_c",
        "type" => "message",
        "role" => "assistant",
        "model" => model,
        "content" => [%{"type" => "text", "text" => text}],
        "stop_reason" => "end_turn",
        "usage" => %{"input_tokens" => t["in"], "output_tokens" => t["out"]}
      }

    defp body("gemini.generate", _model, text, t),
      do: %{
        "candidates" => [
          %{
            "content" => %{"role" => "model", "parts" => [%{"text" => text}]},
            "finishReason" => "STOP",
            "index" => 0
          }
        ],
        "usageMetadata" => %{"promptTokenCount" => t["in"], "candidatesTokenCount" => t["out"]}
      }

    defp body("openai.responses", model, text, t),
      do: %{
        "id" => "resp_c",
        "object" => "response",
        "status" => "completed",
        "model" => model,
        "output" => [
          %{
            "type" => "message",
            "id" => "msg_1",
            "role" => "assistant",
            "content" => [%{"type" => "output_text", "text" => text}]
          }
        ],
        "usage" => %{"input_tokens" => t["in"], "output_tokens" => t["out"]}
      }

    defp ev(name, m), do: %{"event" => name, "data" => Jason.encode!(m)}
    defp data(m), do: %{"data" => Jason.encode!(m)}

    defp start("anthropic.messages"),
      do: [
        ev("message_start", %{
          "type" => "message_start",
          "message" => %{"id" => "msg_c", "content" => []}
        }),
        ev("content_block_start", %{
          "type" => "content_block_start",
          "index" => 0,
          "content_block" => %{"type" => "text", "text" => ""}
        })
      ]

    defp start("openai.responses"),
      do: [
        ev("response.created", %{"type" => "response.created", "response" => %{"id" => "resp_c"}})
      ]

    defp start(_), do: []

    defp delta("openai.chat", t),
      do: [
        data(%{
          "object" => "chat.completion.chunk",
          "choices" => [%{"index" => 0, "delta" => %{"content" => t}}]
        })
      ]

    defp delta("anthropic.messages", t),
      do: [
        ev("content_block_delta", %{
          "type" => "content_block_delta",
          "index" => 0,
          "delta" => %{"type" => "text_delta", "text" => t}
        })
      ]

    defp delta("openai.responses", t),
      do: [
        ev("response.output_text.delta", %{"type" => "response.output_text.delta", "delta" => t})
      ]

    defp delta("gemini.generate", t),
      do: [data(%{"candidates" => [%{"content" => %{"parts" => [%{"text" => t}]}}]})]

    defp stop("openai.chat", t),
      do: [
        data(%{"choices" => [%{"index" => 0, "delta" => %{}, "finish_reason" => "stop"}]}),
        data(%{
          "choices" => [],
          "usage" => %{"prompt_tokens" => t["in"], "completion_tokens" => t["out"]}
        }),
        %{"data" => "[DONE]"}
      ]

    defp stop("anthropic.messages", t),
      do: [
        ev("content_block_stop", %{"type" => "content_block_stop", "index" => 0}),
        ev("message_delta", %{
          "type" => "message_delta",
          "delta" => %{"stop_reason" => "end_turn"},
          "usage" => %{"output_tokens" => t["out"]}
        }),
        ev("message_stop", %{"type" => "message_stop"})
      ]

    defp stop("openai.responses", t),
      do: [
        ev("response.completed", %{
          "type" => "response.completed",
          "response" => %{
            "id" => "resp_c",
            "usage" => %{"input_tokens" => t["in"], "output_tokens" => t["out"]}
          }
        })
      ]

    defp stop("gemini.generate", t),
      do: [data(%{"candidates" => [], "usageMetadata" => %{"promptTokenCount" => t["in"]}})]
  end

  defmodule Standin do
    @moduledoc false
    @behaviour Plug
    import Plug.Conn

    def init(o), do: o

    def call(%{method: "GET"} = conn, _), do: send_resp(conn, 200, ~s({"boot":"boot"}))

    def call(conn, _) do
      {:ok, body, conn} = read_body(conn, length: 4_000_000)
      ctx = Jason.decode!(body)["ctx"]
      [hook] = get_req_header(conn, "ket-hook")
      [_, name] = Regex.run(~r/\Aai\.provider\.(\w+):/, hook)
      send(Application.fetch_env!(:ket, :ai_custom_test_pid), {:hook, name, ctx})

      reply =
        case Converter.run(name, ctx) do
          {:ok, r} -> %{result: r, effects: [], logs: [%{ts: 0, lvl: "info", msg: name}]}
          {:throw, m} -> %{error: %{name: "Error", message: m}, effects: [], logs: []}
        end

      send_resp(conn, 200, Jason.encode!(reply))
    end
  end

  setup do
    previous = Application.get_env(:ket, Ket.AI)
    Application.put_env(:ket, Ket.AI, allow_hosts: ["127.0.0.1"], keepalive_ms: 50)
    test_pid = self()
    handler = "ai-custom-test-#{System.unique_integer([:positive])}"
    :telemetry.attach(handler, [:ket, :ai, :request], &__MODULE__.forward_event/4, test_pid)

    # the scripts runtime: a stand-in workerd on a unix socket for the default and sandbox pools
    start_supervised!(Runtime.Watchdog)
    dir = Path.join(System.tmp_dir!(), "ket-aic-#{System.unique_integer([:positive])}")
    File.mkdir_p!(dir)
    File.chmod!(dir, 0o700)
    start_supervised!({Bridge, sock: Path.join(dir, "bridge.sock")})
    wd = Path.join(dir, "wd.sock")
    start_supervised!({Bandit, plug: Standin, ip: {:local, wd}, port: 0, startup_log: false})
    start_supervised!({Finch, name: Runtime.Finch})
    :persistent_term.put({Runtime, :max_inflight}, 64)
    :ets.insert(:ket_wd_procs, {{:default, 0}, self(), wd, "boot", :ready, 0})
    :ets.insert(:ket_wd_procs, {{:sandbox, 0}, self(), wd, "boot", :ready, 0})
    start_supervised!({Dispatch, workerd_procs: 1, scripts_max_inflight: 8})
    Application.put_env(:ket, :ai_custom_test_pid, test_pid)

    on_exit(fn ->
      :telemetry.detach(handler)
      Application.delete_env(:ket, :ai_custom_test_pid)
      File.rm_rf(dir)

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
        slug: "dev",
        name: "D",
        kind: :development
      })

    {:ok, script} =
      Store.create_script(%{
        project_id: prj.id,
        slug: "conv",
        name: "Conv",
        runtime: :js,
        origin: :dashboard,
        created_by: "t"
      })

    target = %{org_id: org.id, project_id: prj.id}

    providers =
      for {slug, settings} <- [{"cst", %{"supports_stream" => true}}, {"syn", %{}}], into: %{} do
        {:ok, %{row: row}} =
          Providers.create(
            target,
            %{
              slug: slug,
              api_type: :custom,
              script_id: script.id,
              base_url: up,
              settings: settings,
              api_key: "up-key"
            },
            "t"
          )

        {slug, row.id}
      end

    handler = fn ->
      %{
        script: "conv",
        script_id: script.id,
        priority: 0,
        # the family's max: the first invocations over a fresh socket are slow in tests
        timeout_ms: 500,
        stable: %{
          deployment_id: "dpl_conv",
          version_key: "scv_conv:000000000001:00000001",
          scv_id: "scv_conv",
          capabilities: []
        }
      }
    end

    hooks =
      for slug <- ["cst", "syn"],
          name <- ["convertRequest", "convertResponse", "convertError"],
          into: %{"ai.provider.convertStream:cst" => [handler.()]},
          do: {Custom.hook(slug, name), [handler.()]}

    :ok =
      Dispatch.install(env.id, %{version: 1, project_id: prj.id, org_id: org.id, hooks: hooks})

    {:ok, k, _} = Keys.issue(%{kind: :sk, org_id: org.id, env_id: env.id, name: "sk"})

    for slug <- ["cst", "syn"],
        model <- ["m", "boom", "bad", "midfail", "m;status=503", "m;status=400"],
        do: {:ok, _} = Providers.set_direct(env.id, providers[slug], model, true, :cancel)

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

    mem = Repo.insert!(%Member{email: "a@b.c"})
    Repo.insert!(%Membership{org_id: org.id, member_id: mem.id, role: "admin"})

    %{
      org: org,
      prj: prj,
      env: env,
      script: script,
      providers: providers,
      port: port,
      sk: k,
      admin: %Actor{kind: :member, id: mem.id, org_id: org.id, request_id: "req-1"}
    }
  end

  @doc false
  def forward_event(_event, measurements, meta, pid), do: send(pid, {:ai, measurements, meta})

  # --- helpers ------------------------------------------------------------------------------------------------------

  defp request(c, path, headers, body) do
    {:ok, conn} = Mint.HTTP.connect(:http, "127.0.0.1", c.port, mode: :passive)

    {:ok, conn, ref} =
      Mint.HTTP.request(
        conn,
        "POST",
        path,
        [{"content-type", "application/json"} | headers],
        body
      )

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

  defp chat(c, model, extra \\ %{}),
    do:
      request(
        c,
        "/ai/v1/chat/completions",
        [{"authorization", "Bearer " <> c.sk}],
        Jason.encode!(
          Map.merge(%{model: model, messages: [%{role: "user", content: "hi"}]}, extra)
        )
      )

  defp h(resp, name), do: resp.headers |> List.keyfind(name, 0) |> then(&(&1 && elem(&1, 1)))

  defp upstream do
    assert_receive {:mock_request, r}, 5_000
    r
  end

  defp event do
    assert_receive {:ai, m, meta}, 10_000
    Map.merge(m, meta)
  end

  defp sse_data(body),
    do:
      for(
        "data: " <> d <- String.split(body, "\n"),
        d != "[DONE]",
        do: Jason.decode!(d)
      )

  # --- non-streamed -------------------------------------------------------------------------------------------------

  test "non-streamed in every chat client format: request and response converted, usage from the script",
       c do
    cases = [
      {"/ai/v1/chat/completions", [{"authorization", "Bearer " <> c.sk}],
       %{model: "cst/m", messages: [%{role: "user", content: "hello"}]},
       fn b -> get_in(b, ["choices", Access.at(0), "message", "content"]) end},
      {"/ai/v1/messages", [{"x-api-key", c.sk}],
       %{model: "cst/m", max_tokens: 10, messages: [%{role: "user", content: "hello"}]},
       fn b -> get_in(b, ["content", Access.at(0), "text"]) end},
      {"/ai/v1/responses", [{"authorization", "Bearer " <> c.sk}],
       %{model: "cst/m", input: "hello"},
       fn b -> get_in(b, ["output", Access.at(0), "content", Access.at(0), "text"]) end},
      {"/ai/v1beta/models/cst/m:generateContent", [{"x-goog-api-key", c.sk}],
       %{contents: [%{role: "user", parts: [%{text: "hello"}]}]},
       fn b ->
         get_in(b, ["candidates", Access.at(0), "content", "parts", Access.at(0), "text"])
       end}
    ]

    for {path, auth, body, text} <- cases do
      r = request(c, path, auth, Jason.encode!(body))
      assert r.status == 200, "#{path}: #{r.body}"
      assert text.(Jason.decode!(r.body)) == "tok tok tok tok tok "
      assert h(r, "ket-provider") == c.providers["cst"]
      assert h(r, "ket-upstream-model") == "m"

      # the script saw the client's body and none of the caller's Ket credentials
      assert_receive {:hook, "convertRequest", ctx}
      assert ctx["model"] == %{"kind" => "chat", "upstreamModel" => "m"}
      assert ctx["request"]["stream"] == false
      refute Enum.any?(ctx["request"]["headers"], fn {_, v} -> v =~ "ket_sk_" end)
      refute Map.has_key?(ctx["request"]["headers"], "authorization")

      # the provider got the script's request with {{apiKey}} substituted after the hook
      u = upstream()
      assert u.path == "/custom/generate"
      assert {"authorization", "Bearer up-key"} in u.headers
      assert {"x-script", "1"} in u.headers
      assert %{"model" => "m", "input" => "hello", "stream" => false} = Jason.decode!(u.body)

      assert_receive {:hook, "convertResponse", rctx}
      assert rctx["upstream"]["status"] == 200
      assert %{"text" => _, "tokens" => %{"in" => n_in}} = rctx["upstream"]["body"]

      meta = event()

      assert %{
               status: :ok,
               api_type: :custom,
               egress_format: :custom,
               translated: true,
               usage_estimated: false
             } = meta

      assert meta.usage.input == n_in
      assert meta.usage.output == 5
    end
  end

  # --- streamed -----------------------------------------------------------------------------------------------------

  test "streamed through convertStream: batches of upstream events become client events, usage exact",
       c do
    r = chat(c, "cst/m", %{stream: true})
    assert r.status == 200
    assert h(r, "content-type") =~ "text/event-stream"
    assert h(r, "ket-warning") == nil

    chunks = sse_data(r.body)
    text = for %{"choices" => [%{"delta" => %{"content" => t}}]} <- chunks, do: t
    assert Enum.join(text) == "tok tok tok tok tok "
    assert r.body =~ "data: [DONE]\n\n"

    u = upstream()
    assert %{"stream" => true} = Jason.decode!(u.body)
    assert {"accept", "text/event-stream"} in u.headers

    # every convertStream call carries the previous state; the last one is final
    calls = collect_stream_calls([])
    assert hd(calls)["state"] == nil
    assert List.last(calls)["final"] == true
    assert Enum.all?(tl(calls), &(&1["state"] == %{"started" => true}))
    # the client body rides on the first call only
    assert [%{"content" => "hi"}] = hd(calls)["request"]["body"]["messages"]
    assert Enum.all?(tl(calls), &(&1["request"]["body"] == nil))

    assert Enum.flat_map(calls, & &1["events"]) |> Enum.map(& &1["event"]) |> Enum.frequencies() ==
             %{"token" => 5, "done" => 1}

    meta = event()
    assert %{status: :ok, stream: true, usage_estimated: false, egress_format: :custom} = meta
    assert meta.usage.output == 5
    assert is_integer(meta.ttft_us)

    # Anthropic framing from the same upstream stream
    r =
      request(
        c,
        "/ai/v1/messages",
        [{"x-api-key", c.sk}],
        Jason.encode!(%{
          model: "cst/m",
          stream: true,
          max_tokens: 5,
          messages: [%{role: "user", content: "x"}]
        })
      )

    assert r.status == 200
    assert r.body =~ "event: message_start\n"
    assert r.body =~ "event: message_stop\n"

    assert r.body |> String.split("event: content_block_delta\n") |> length() == 6
  end

  test "a convertStream error ends the stream as upstream_error with estimated usage", c do
    r = chat(c, "cst/midfail", %{stream: true})
    assert r.status == 200
    assert r.body =~ ~s(data: {"error":{"message":"throttled"}})
    refute r.body =~ "[DONE]"

    assert %{status: :upstream_error, error: :rate_limited, usage_estimated: true} = event()

    assert {:ok, %{error: %Ket.Error{code: :upstream_error, message: "m"}}} =
             Custom.to_stream(%{"emit" => [], "error" => %{"code" => "nope", "message" => "m"}})

    assert {:ok, %{error: nil}} = Custom.to_stream(%{"emit" => []})
    assert {:error, _} = Custom.to_stream(%{"emit" => [], "error" => "x"})
  end

  defp collect_stream_calls(acc) do
    receive do
      {:hook, "convertStream", ctx} -> collect_stream_calls([ctx | acc])
    after
      200 -> Enum.reverse(acc)
    end
  end

  test "a provider without supports_stream gets one synthesized stream (ket-warning)", c do
    r = chat(c, "syn/m", %{stream: true})
    assert r.status == 200
    assert h(r, "ket-warning") == "stream_synthesized"
    assert h(r, "content-type") =~ "text/event-stream"

    assert [
             %{
               "choices" => [
                 %{"delta" => %{"content" => "tok tok tok tok tok ", "role" => "assistant"}}
               ]
             }
             | rest
           ] =
             sse_data(r.body)

    assert Enum.any?(rest, &match?(%{"choices" => [%{"finish_reason" => "stop"}]}, &1))
    assert Enum.any?(rest, &match?(%{"usage" => %{"completion_tokens" => 5}}, &1))
    assert String.ends_with?(r.body, "data: [DONE]\n\n")

    # the script saw stream: false and asked the provider for a whole response
    assert %{"stream" => false} = Jason.decode!(upstream().body)
    refute_received {:hook, "convertStream", _}

    # every client format can be synthesized
    for {fmt, body} <- [
          {:an_msg,
           ~s({"model":"m","content":[{"type":"text","text":"hi"},{"type":"tool_use","id":"t","name":"f","input":{"a":1}}],"stop_reason":"tool_use","usage":{"input_tokens":3,"output_tokens":2}})},
          {:oa_resp,
           ~s({"id":"r","output":[{"type":"message","id":"m1","content":[{"type":"output_text","text":"hi"}]}]})},
          {:gm_gen, ~s({"candidates":[{"content":{"parts":[{"text":"hi"}]}}]})}
        ] do
      out = IO.iodata_to_binary(Custom.synthesize(fmt, body))
      assert out =~ "hi"

      case fmt do
        :an_msg ->
          assert out =~ "event: message_start\n"
          assert out =~ ~s("partial_json":"{\\"a\\":1}")
          assert out =~ ~s("stop_reason":"tool_use")

        :oa_resp ->
          assert out =~ "event: response.output_text.delta\n"
          assert out =~ "event: response.completed\n"

        :gm_gen ->
          assert [_] = sse_data(out)
      end
    end
  end

  # --- failures -----------------------------------------------------------------------------------------------------

  test "fail closed: a throwing or invalid convertRequest is 502 provider_script_failed, no upstream call",
       c do
    for model <- ["cst/boom", "cst/bad"] do
      r = chat(c, model)
      assert r.status == 502
      assert %{"error" => %{"code" => "provider_script_failed"}} = Jason.decode!(r.body)
      assert %{status: :error, error: :provider_script_failed} = event()
    end

    refute_received {:mock_request, _}
  end

  test "upstream errors go through convertError; the client gets its format's envelope", c do
    r = chat(c, "cst/m;status=503")
    assert r.status == 502

    assert %{"error" => %{"code" => "upstream_error", "message" => "fault: mock error 503"}} =
             Jason.decode!(r.body)

    assert_receive {:hook, "convertError", ctx}
    assert ctx["upstream"]["status"] == 503
    assert %{status: :upstream_error, http_status: 503} = event()

    # a provider 4xx keeps its status
    r = chat(c, "cst/m;status=400")
    assert r.status == 400
  end

  test "bodies over the 1 MB inline cap are 400 unsupported_feature", c do
    r = chat(c, "cst/m", %{pad: String.duplicate("x", 1_100_000)})
    assert r.status == 400
    assert %{"error" => %{"code" => "unsupported_feature"}} = Jason.decode!(r.body)
    refute_received {:hook, _, _}
  end

  test "a format the script cannot take (Gemini Interactions) is 400 unsupported_feature, no script call",
       c do
    r =
      request(
        c,
        "/ai/v1beta/interactions",
        [{"x-goog-api-key", c.sk}],
        Jason.encode!(%{model: "cst/m", input: "hi"})
      )

    assert r.status == 400
    assert r.body =~ "unsupported_feature"
    refute_received {:hook, _, _}
  end

  test "no deployed conversion script in the environment: 503 no_healthy_target", c do
    :ok =
      Dispatch.install(c.env.id, %{version: 2, project_id: c.prj.id, org_id: c.org.id, hooks: %{}})

    r = chat(c, "cst/m")
    assert r.status == 503
    assert %{"error" => %{"code" => "no_healthy_target"}} = Jason.decode!(r.body)
  end

  # --- dry run --------------------------------------------------------------------------------------------------------

  test "ai_providers.simulate_convert runs every direction on the sandbox pool without calling the provider",
       c do
    assert {:ok, out} =
             Ops.run("ai_providers.simulate_convert", c.admin, %{
               "org_id" => c.org.id,
               "project_id" => c.prj.id,
               "env_id" => c.env.id,
               "id" => c.providers["cst"],
               "body" => %{
                 "model" => "cst/m",
                 "messages" => [%{"role" => "user", "content" => "hey"}]
               },
               "upstream" => %{
                 "status" => 200,
                 "body" => %{"text" => "yo", "tokens" => %{"in" => 2, "out" => 1}}
               },
               "upstream_events" => [
                 %{"event" => "token", "data" => ~s({"t":"yo"})},
                 %{"event" => "done", "data" => ~s({"tokens":{"in":2,"out":1}})}
               ]
             })

    assert out.request.method == "POST"
    assert String.ends_with?(out.request.url, "/custom/generate")
    # the key never shows
    assert out.request.headers["authorization"] == "Bearer {{apiKey}}"
    assert out.request.body == %{"model" => "m", "input" => "hey", "stream" => false}

    assert %{status: 200, usage: %{input: 2, output: 1}} = out.response
    assert get_in(out.response.body, ["choices", Access.at(0), "message", "content"]) == "yo"

    assert out.stream.framed =~ ~s("content":"yo")
    assert out.stream.framed =~ "data: [DONE]"
    assert out.stream.usage.output == 1

    assert Enum.map(out.steps, & &1.status) == ["ok", "ok", "ok"]
    assert_receive {:hook, "convertRequest", %{"invocation" => %{"dryRun" => true}}}
    refute_received {:mock_request, _}

    # an upstream error sample goes to convertError
    assert {:ok, %{verdict: v}} =
             Ops.run("ai_providers.simulate_convert", c.admin, %{
               "org_id" => c.org.id,
               "env_id" => c.env.id,
               "id" => c.providers["cst"],
               "body" => %{"model" => "cst/m", "messages" => []},
               "upstream" => %{"status" => 503, "body" => %{"fault" => %{"reason" => "down"}}}
             })

    assert %{action: "fatal", code: "upstream_error", message: "fault: down", status: 502} = v
  end

  # --- deploy validation ----------------------------------------------------------------------------------------------

  test "deploy rejects a missing direction; .background registrations are a manifest error", c do
    v =
      Repo.insert!(%Version{
        script_id: c.script.id,
        project_id: c.prj.id,
        number: 1,
        status: :ready,
        api_version: "2026-11",
        compat_date: "2026-11-01",
        bundle_sha256: :crypto.hash(:sha256, "b"),
        source_sha256: :crypto.hash(:sha256, "s"),
        manifest: %{
          "hooks" => [%{"id" => "ai.provider.convertRequest:cst", "options" => %{}}],
          "capabilities" => %{},
          "schedules" => []
        },
        deps: %{},
        created_by: c.admin.id
      })

    assert {:error, %{code: :invalid_input, details: %{missing_hooks: missing}}} =
             Ops.run("scripts.deploy", c.admin, %{
               env_id: c.env.id,
               script_id: "conv",
               version_id: v.id
             })

    assert Enum.sort(missing) ==
             Enum.sort([
               "ai.provider.convertResponse:cst",
               "ai.provider.convertStream:cst",
               "ai.provider.convertRequest:syn",
               "ai.provider.convertResponse:syn"
             ])

    t = %{project_id: c.prj.id, env_id: c.env.id}

    full =
      for slug <- ["cst", "syn"],
          n <- ["convertRequest", "convertResponse"],
          do: Custom.hook(slug, n)

    assert {:error, _} = Custom.check_deploy(t, c.script.id, full)
    assert :ok = Custom.check_deploy(t, c.script.id, ["ai.provider.convertStream:cst" | full])
    # a script no custom provider uses has nothing to register
    assert :ok = Custom.check_deploy(t, Ket.ID.generate("scr"), [])

    assert {:error, [%{"message" => msg}]} =
             Manifest.check(%{
               "hooks" => [
                 %{"id" => "ai.provider.convertRequest.background:cst", "options" => %{}}
               ]
             })

    assert msg =~ "background"
  end

  test "rollback runs the deploy checks: a version without both directions does not go live", c do
    version = fn number, ids ->
      Repo.insert!(%Version{
        script_id: c.script.id,
        project_id: c.prj.id,
        number: number,
        status: :ready,
        api_version: "2026-11",
        compat_date: "2026-11-01",
        bundle_sha256: :crypto.hash(:sha256, "b#{number}"),
        source_sha256: :crypto.hash(:sha256, "s#{number}"),
        manifest: %{
          "hooks" => for(id <- ids, do: %{"id" => id, "options" => %{}}),
          "capabilities" => %{},
          "schedules" => []
        },
        deps: %{},
        created_by: c.admin.id
      })
    end

    plain = version.(1, [])

    full =
      version.(
        2,
        ["ai.provider.convertStream:cst"] ++
          for(
            slug <- ["cst", "syn"],
            n <- ["convertRequest", "convertResponse"],
            do: Custom.hook(slug, n)
          )
      )

    live =
      Repo.insert!(%Ket.Scripts.Deployment{
        env_id: c.env.id,
        script_id: c.script.id,
        script_version_id: full.id,
        track: :stable,
        status: :active,
        created_by: c.admin.id
      })

    assert {:error, %{code: :invalid_input, details: %{missing_hooks: [_ | _]}}} =
             Ops.run("scripts.rollback", c.admin, %{
               env_id: c.env.id,
               script_id: "conv",
               to_version_id: plain.id
             })

    assert Repo.reload(live).status == :active
  end

  test "upstream stream parsing: SSE split anywhere, CRLF/CR endings, an unterminated tail; raw lines" do
    stream = "event: a\r\ndata: 1\r\n\r\ndata: x\rdata: y\r\rdata: é\n\ndata: {\"usage\":1}"

    # every split point of the bytes gives the same events
    for cut <- 0..byte_size(stream) do
      <<x::binary-size(^cut), y::binary>> = stream
      {e1, t1} = Custom.sse("", x)
      {e2, t2} = Custom.sse(t1, y)

      assert e1 ++ e2 ++ Custom.rest(true, t2) == [
               %{"event" => "a", "data" => "1"},
               %{"data" => "x\ny"},
               %{"data" => "é"},
               %{"data" => ~s({"usage":1})}
             ]
    end

    # a CR at the end of a chunk may be half a CRLF: it is not a blank line yet
    assert {[], t} = Custom.sse("", "data: 1\r")
    assert {[], t} = Custom.sse(t, "\n")
    assert {[%{"data" => "1"}], ""} = Custom.sse(t, "\n")

    text = "{\"t\":\"é\"}\n{\"t\":\"b\"}\npartial"

    for cut <- 0..byte_size(text) do
      <<x::binary-size(^cut), y::binary>> = text
      {e1, t1} = Custom.lines("", x)
      {e2, t2} = Custom.lines(t1, y)
      events = e1 ++ e2 ++ Custom.rest(false, t2)
      # whole lines only: a codepoint split by the chunk boundary never makes an event base64
      assert events == [
               %{"data" => "{\"t\":\"é\"}\n"},
               %{"data" => "{\"t\":\"b\"}\n"},
               %{"data" => "partial"}
             ]
    end

    assert Custom.rest(false, "") == []
  end

  test "emitted data splits on lone CR too; usage reports: all-zero is none, values clamped" do
    assert IO.iodata_to_binary(Custom.sse_frame(nil, "a\revent: x")) ==
             "data: a\ndata: event: x\n\n"

    assert {:ok, nil} = Custom.usage(%{})
    assert {:ok, nil} = Custom.usage(%{"inputTokens" => 0, "outputTokens" => 0})
    assert {:ok, %{input: 0, upstream_cost_micros: 5}} = Custom.usage(%{"costMicros" => 5})

    assert {:ok, %{input: 4_294_967_295, output: 4_294_967_295, upstream_cost_micros: cost}} =
             Custom.usage(%{
               "inputTokens" => 1.0e300,
               "outputTokens" => 2 ** 40,
               "costMicros" => 1.0e300
             })

    assert cost == 9_007_199_254_740_991
  end
end
