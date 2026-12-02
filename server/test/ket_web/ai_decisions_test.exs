Code.require_file("../../../bench/mock-provider/lib/ket_mock_provider.ex", __DIR__)

defmodule KetWeb.AIDecisionsTest do
  # Decision models (04 §24.7, #144) over a real listener against bench/mock-provider: the golden fixtures of
  # bench/fixtures/ai/kinds/*_decisions.json (OpenRouter Decisions passthrough; a decision alias's OpenAI, Anthropic
  # and Gemini chat targets with structured output), kind checks, request validation, the translation's edge cases
  # and the shipped Jev row as smartDecide's default decider. Shares the key cache and the AI snapshot: not async.
  use Ket.RepoCase, async: false

  alias Ket.AI.{Aliases, Catalog, Decide, Decisions, Providers, Snapshot, Usage}
  alias Ket.{Keys, Tenancy}
  alias Ket.Test.AIRecorded

  @fixtures Path.expand("../../../bench/fixtures/ai/kinds", __DIR__)
  @golden ~w(openrouter_decisions openai_chat_decisions anthropic_chat_decisions google_chat_decisions)
  @questions %{
    "severity" => %{
      "type" => "choice",
      "instructions" => "How severe?",
      "criteria" => %{"high" => "blocked", "low" => "cosmetic"}
    },
    "is_bug" => %{"type" => "noul", "instructions" => "A bug?"}
  }

  setup do
    previous = Application.get_env(:ket, Ket.AI)
    Application.put_env(:ket, Ket.AI, allow_hosts: ["127.0.0.1"], keepalive_ms: 50)

    test_pid = self()
    handler = "ai-decisions-test-#{System.unique_integer([:positive])}"
    :telemetry.attach(handler, [:ket, :ai, :request], &__MODULE__.forward_event/4, test_pid)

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

    {:ok, sk, _} = Keys.issue(%{kind: :sk, org_id: org.id, env_id: env.id, name: "sk"})
    target = %{org_id: org.id, project_id: prj.id}

    providers =
      for {slug, type, base} <- [
            {"oai", :openai, up <> "/v1"},
            {"or", :openrouter, up <> "/api/v1"},
            {"ant", :anthropic, up},
            {"gem", :google, up}
          ],
          into: %{} do
        {:ok, %{row: row}} =
          Providers.create(
            target,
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

    %{env: env.id, prj: prj.id, target: target, port: port, up: up, providers: providers, sk: sk}
  end

  @doc false
  def forward_event(_event, measurements, meta, pid), do: send(pid, {:ai, measurements, meta})

  # --- helpers ------------------------------------------------------------------------------------------------------

  defp request(c, path, body) do
    {:ok, conn} = Mint.HTTP.connect(:http, "127.0.0.1", c.port, mode: :passive)

    {:ok, conn, ref} =
      Mint.HTTP.request(
        conn,
        "POST",
        path,
        [{"content-type", "application/json"}, {"authorization", "Bearer " <> c.sk}],
        JSON.encode!(body)
      )

    collect(conn, ref, %{status: nil, body: ""})
  end

  defp collect(conn, ref, acc) do
    {:ok, conn, responses} = Mint.HTTP.recv(conn, 0, 10_000)

    {acc, done} =
      Enum.reduce(responses, {acc, false}, fn
        {:status, ^ref, s}, {a, d} -> {%{a | status: s}, d}
        {:data, ^ref, b}, {a, d} -> {%{a | body: a.body <> b}, d}
        {:done, ^ref}, {a, _} -> {a, true}
        _, x -> x
      end)

    if done do
      Mint.HTTP.close(conn)
      Map.put(acc, :json, JSON.decode!(acc.body))
    else
      collect(conn, ref, acc)
    end
  end

  defp decide(c, model, extra \\ %{}),
    do:
      request(
        c,
        "/ai/v1/decisions",
        Map.merge(
          %{"model" => model, "state" => ["it crashes"], "questions" => @questions},
          extra
        )
      )

  defp allow(c, slug, model),
    do: {:ok, _} = Providers.set_direct(c.env, c.providers[slug], model, true, :cancel)

  defp golden(name), do: @fixtures |> Path.join(name <> ".json") |> File.read!() |> JSON.decode!()

  defp chat_model(c, provider_id, model),
    do:
      {:ok, _} =
        Catalog.override(c.prj, provider_id, model, %{
          "kind" => "chat",
          "capabilities" => ["json_schema"]
        })

  # a decision alias `triage` over `targets` ({provider_id, model})
  defp triage(c, targets) do
    {:ok, _} = Aliases.create(c.prj, %{slug: "triage", kind: "decision"})

    {:ok, _} =
      Aliases.set_targets(c.env, "triage", %{
        targets: for({p, m} <- targets, do: %{provider_id: p, upstream_model: m})
      })
  end

  defp upstream do
    assert_receive {:mock_request, r}, 5_000
    r
  end

  defp event do
    assert_receive {:ai, _m, meta}, 10_000
    meta
  end

  defp error_code(r), do: r.json["error"]["code"]

  # --- golden fixtures ----------------------------------------------------------------------------------------------

  for name <- @golden do
    test "golden fixture #{name}", c do
      name = unquote(name)
      f = golden(name)
      p = f["provider"]

      {:ok, %{row: row}} =
        Providers.create(
          c.target,
          %{
            slug: "fx",
            api_type: String.to_existing_atom(p["api_type"]),
            base_url: c.up <> p["base_path"],
            settings: p["settings"],
            headers: %{"x-mock-fixture" => name},
            api_key: "up-fx"
          },
          "t"
        )

      if cat = f["catalog"], do: {:ok, _} = Catalog.override(c.prj, row.id, f["model"], cat)

      # passthrough by direct name; a chat model only behind a decision alias
      model =
        if f["translated"] do
          triage(c, [{row.id, f["model"]}])
          "triage"
        else
          {:ok, _} = Providers.set_direct(c.env, row.id, f["model"], true, :cancel)
          "fx/" <> f["model"]
        end

      r = request(c, f["endpoint"], Map.put(f["client_request"], "model", model))
      assert r.status == 200, r.body
      assert KetWeb.AIGolden.strip(r.json) == KetWeb.AIGolden.strip(f["client_response"])

      u = upstream()
      assert u.path == f["upstream_request"]["path"]
      assert JSON.decode!(u.body) == f["upstream_request"]["body"]

      meta = event()
      egress = String.to_existing_atom(f["egress_format"])

      assert %{
               status: :ok,
               model_kind: :decision,
               ingress_format: :or_decision,
               egress_format: ^egress,
               stream: false
             } = meta

      assert meta.provider_id == row.id
      assert meta.translated == f["translated"]
      assert meta.usage_estimated == f["usage_estimated"]

      for {k, v} <- f["usage"],
          do: assert({k, Map.fetch!(meta.usage, String.to_existing_atom(k))} == {k, v})
    end
  end

  # --- passthrough and kinds ----------------------------------------------------------------------------------------

  test "the shipped Jev row serves /ai/v1/decisions on OpenRouter; output is free", c do
    allow(c, "or", "typesafe/jev-1.14")
    r = decide(c, "or/typesafe/jev-1.14")
    assert r.status == 200, r.body
    assert %{"severity" => %{"type" => "choice", "probabilities" => %{"high" => _}}} = r.json

    assert %{path: "/api/alpha/decisions", body: body} = upstream()
    assert %{"model" => "typesafe/jev-1.14", "questions" => %{"is_bug" => _}} = JSON.decode!(body)

    assert %{model_kind: :decision, translated: false, usage: %{output: 0, input: n}} = event()
    assert n > 0

    p = Snapshot.get(c.env).providers["or"]

    assert %{data: %{"kind" => "decision", "price_output" => 0}} =
             Catalog.entry(p, "typesafe/jev-1.14")
  end

  test "the endpoint's kind must match: chat models and decision models stay on their endpoints",
       c do
    allow(c, "or", "openai/gpt-4o-mini")
    r = decide(c, "or/openai/gpt-4o-mini")
    assert r.status == 400
    assert r.json["error"]["message"] =~ "chat model"
    assert r.json["error"]["message"] =~ "decision"

    allow(c, "or", "typesafe/jev-1.14")

    r =
      request(c, "/ai/v1/chat/completions", %{
        "model" => "or/typesafe/jev-1.14",
        "messages" => [%{"role" => "user", "content" => "hi"}]
      })

    assert r.status == 400
    assert r.json["error"]["message"] =~ "decision model"
    refute_received {:mock_request, _}
  end

  test "a decision-kind model on a provider without the Decisions API is refused", c do
    {:ok, _} = Catalog.override(c.prj, c.providers["ant"], "judge", %{"kind" => "decision"})
    allow(c, "ant", "judge")

    r = decide(c, "ant/judge")
    assert r.status == 400
    assert error_code(r) == "unsupported_feature"
    assert r.json["error"]["message"] =~ "decision"
    refute_received {:mock_request, _}
  end

  test "request validation in the OpenAI envelope", c do
    allow(c, "or", "typesafe/jev-1.14")

    for extra <- [
          %{"state" => nil},
          %{"state" => []},
          %{"state" => [1]},
          %{"state" => [%{"type" => "pdf"}]},
          %{"questions" => %{}},
          %{"questions" => []},
          %{"questions" => %{"q" => %{"type" => "essay"}}},
          %{"questions" => %{"q" => %{"type" => "choice", "criteria" => []}}},
          %{"questions" => %{"q" => %{"type" => "noul", "instructions" => 3}}},
          %{"questions" => Map.new(1..33, &{"q#{&1}", %{"type" => "noul"}})},
          # `usage` is the answer envelope's key; names follow Anthropic's tool-schema charset
          %{"questions" => %{"usage" => %{"type" => "noul"}}},
          %{"questions" => %{"is it?" => %{"type" => "noul"}}},
          %{"stream" => true}
        ] do
      r = decide(c, "or/typesafe/jev-1.14", extra)
      assert r.status == 400, inspect(extra)
      assert error_code(r) == "invalid_input"
      assert r.json["error"]["ket_request_id"] =~ "air_"
    end

    refute_received {:mock_request, _}
  end

  # --- chat targets -------------------------------------------------------------------------------------------------

  test "the mock's default answers flow through every chat apiType behind decision aliases", c do
    for {slug, model, path} <- [
          {"oai", "gpt-x", "/v1/chat/completions"},
          {"ant", "claude-x", "/v1/messages"},
          {"gem", "gemini-x", "/v1beta/models/gemini-x:generateContent"}
        ] do
      chat_model(c, c.providers[slug], model)
      {:ok, _} = Aliases.create(c.prj, %{slug: "d" <> slug, kind: "decision"})

      {:ok, _} =
        Aliases.set_targets(c.env, "d" <> slug, %{
          targets: [%{provider_id: c.providers[slug], upstream_model: model}]
        })

      r = decide(c, "d" <> slug)
      assert r.status == 200, r.body

      assert %{
               "is_bug" => %{
                 "type" => "noul",
                 "answer" => true,
                 "probabilities" => %{"yes" => 0.9}
               },
               "severity" => %{"type" => "choice", "answer" => "high", "confidence" => 0.9},
               "usage" => %{"prompt_tokens" => _}
             } = r.json

      assert %{path: ^path} = upstream()
      assert %{translated: true, usage_estimated: false, model_kind: :decision} = event()
    end
  end

  test "state media a chat format cannot take is refused before any upstream call", c do
    chat_model(c, c.providers["gem"], "gemini-x")
    triage(c, [{c.providers["gem"], "gemini-x"}])

    r =
      decide(c, "triage", %{
        "state" => [%{"type" => "image_url", "image_url" => %{"url" => "https://x.test/a.png"}}]
      })

    assert r.status == 400
    assert error_code(r) == "unsupported_feature"
    assert r.json["error"]["message"] =~ "data: URLs"
    refute_received {:mock_request, _}
  end

  test "an upstream error of a translated request comes back in the OpenAI envelope", c do
    chat_model(c, c.providers["ant"], "claude-x;status=400")
    triage(c, [{c.providers["ant"], "claude-x;status=400"}])

    r = decide(c, "triage")
    assert r.status == 400
    assert error_code(r) == "upstream_error"
    assert %{status: :upstream_error, http_status: 400, model_kind: :decision} = event()
  end

  # --- translation units --------------------------------------------------------------------------------------------

  test "chat bodies carry every question type; answers map back per type" do
    b = %{
      "state" => [
        "look",
        %{"type" => "image_url", "image_url" => "data:image/png;base64,AAAA"},
        %{"type" => "text", "text" => "more"}
      ],
      "questions" => %{
        "pick" => %{"type" => "choice"},
        "level" => %{"type" => "score", "criteria" => %{"1" => "bad", "5" => "good"}},
        "where" => %{"type" => "box"},
        "ok" => %{"type" => "noul"}
      }
    }

    assert {:ok, %{"messages" => [_, %{"content" => parts}], "max_tokens" => 320} = oa} =
             Decisions.chat_body(:oa_chat, b, true)

    assert oa["reasoning_effort"] == "minimal"

    assert [
             %{"type" => "text"},
             %{"type" => "image_url", "image_url" => %{"url" => "data:" <> _}},
             _
           ] =
             parts

    schema = oa["response_format"]["json_schema"]["schema"]
    assert schema["required"] == ~w(level ok pick where)
    assert schema["properties"]["pick"]["properties"]["answer"] == %{"type" => "string"}
    assert schema["properties"]["level"]["properties"]["answer"] == %{"type" => "number"}

    assert {:ok, %{"messages" => [%{"content" => [_, img, _]}], "output_config" => _}} =
             Decisions.chat_body(:an_msg, b, true)

    assert img == %{
             "type" => "image",
             "source" => %{"type" => "base64", "media_type" => "image/png", "data" => "AAAA"}
           }

    assert {:ok, %{"contents" => [%{"parts" => [_, %{"inlineData" => _}, _]}]} = gm} =
             Decisions.chat_body(:gm_gen, b, true)

    refute Map.has_key?(gm["generationConfig"]["responseSchema"], "additionalProperties")
    assert gm["generationConfig"]["responseSchema"]["type"] == "OBJECT"

    content =
      JSON.encode!(%{
        "pick" => %{"answer" => "anything", "confidence" => 0.5},
        "level" => %{"answer" => 1.5, "confidence" => 0.25},
        "where" => %{
          "answer" => %{"x_min" => 0.1, "y_min" => 0.2, "x_max" => 0.5, "y_max" => 0.75},
          "confidence" => 2
        },
        "ok" => %{"answer" => false, "confidence" => 0.75}
      })

    bin =
      JSON.encode!(%{
        "choices" => [%{"message" => %{"content" => "```json\n" <> content <> "\n```"}}],
        "usage" => %{"prompt_tokens" => 10, "completion_tokens" => 5, "cost" => 0.000003}
      })

    assert {out, %{input: 10, output: 5}} = Decisions.from_chat(:oa_chat, bin, b)

    assert %{
             "pick" => %{"answer" => "anything", "probabilities" => %{"anything" => 0.5}},
             "level" => %{"type" => "score", "score" => 1.0, "confidence" => 0.25},
             "where" => %{"box" => %{"x_max" => 0.5, "y_max" => 0.75}, "confidence" => 1.0},
             "ok" => %{"probabilities" => %{"yes" => 0.25, "no" => 0.75}},
             "usage" => %{"prompt_tokens" => 10, "completion_tokens" => 5, "cost" => 3.0e-6}
           } = JSON.decode!(out)

    # a question left unanswered (or of the wrong type) is no answer
    bad =
      JSON.encode!(%{"choices" => [%{"message" => %{"content" => ~s({"pick":{"answer":1}})}}]})

    assert {:error, %{code: :upstream_error}, nil} = Decisions.from_chat(:oa_chat, bad, b)

    # audio and video only reach OpenAI-shaped chat
    audio = %{
      b
      | "state" => [
          %{"type" => "input_audio", "input_audio" => %{"data" => "x", "format" => "wav"}}
        ]
    }

    assert {:ok, _} = Decisions.chat_body(:oa_chat, audio, false)
    assert {:error, %{code: :unsupported_feature}} = Decisions.chat_body(:an_msg, audio, false)

    assert {:error, %{code: :unsupported_feature}} =
             Decisions.chat_body(:oa_chat, %{b | "state" => [%{"type" => "video_url"}]}, false)
  end

  test "translated usage keeps cache, reasoning and Gemini thoughts; huge numbers clamp" do
    b = %{"state" => "x", "questions" => %{"s" => %{"type" => "score"}}}

    content =
      ~s({"s":{"answer":1#{String.duplicate("0", 400)},"confidence":-1#{String.duplicate("0", 400)}}})

    oa =
      JSON.encode!(%{
        "choices" => [%{"message" => %{"content" => content}}],
        "usage" => %{
          "prompt_tokens" => 100,
          "completion_tokens" => 30,
          "prompt_tokens_details" => %{"cached_tokens" => 60},
          "completion_tokens_details" => %{"reasoning_tokens" => 20}
        }
      })

    assert {out, %{input: 40, cache_read: 60, output: 30, reasoning: 20}} =
             Decisions.from_chat(:oa_chat, oa, b)

    assert %{
             "s" => %{"score" => 1.0, "confidence" => +0.0},
             "usage" => %{
               "prompt_tokens" => 100,
               "completion_tokens" => 30,
               "prompt_tokens_details" => %{"cached_tokens" => 60, "cache_write_tokens" => 0},
               "completion_tokens_details" => %{"reasoning_tokens" => 20}
             }
           } = JSON.decode!(out)

    gm =
      JSON.encode!(%{
        "candidates" => [
          %{"content" => %{"parts" => [%{"text" => ~s({"s":{"answer":0.5,"confidence":1}})}]}}
        ],
        "usageMetadata" => %{
          "promptTokenCount" => 50,
          "candidatesTokenCount" => 10,
          "thoughtsTokenCount" => 90
        }
      })

    # thoughts are billed as output
    assert {_, %{input: 50, output: 100}} = Decisions.from_chat(:gm_gen, gm, b)

    # a thinking Gemini target gets a budget on top of the answer's tokens
    assert {:ok, %{"generationConfig" => %{"maxOutputTokens" => 256, "thinkingConfig" => _}}} =
             Decisions.chat_body(:gm_gen, b, true)

    # the native answer's usage is its top-level key only
    native =
      ~s({"usage":{"prompt_tokens":7},"q":{"type":"noul","x":{"usage":{"prompt_tokens":0}}}})

    assert {%{"prompt_tokens" => 7}, nil} = Usage.extract(:or_decision, native)
  end

  test "a 2xx chat answer outside the schema counts its tokens and falls back to the next target",
       c do
    {:ok, %{row: fx}} =
      Providers.create(
        c.target,
        %{
          slug: "fx",
          api_type: :openai,
          base_url: c.up <> "/v1",
          headers: %{"x-mock-fixture" => "openai_chat_decisions"},
          api_key: "up-fx"
        },
        "t"
      )

    chat_model(c, fx.id, "gpt-x")
    chat_model(c, c.providers["oai"], "gpt-x")
    # the fixture answers is_bug and severity, never `other`
    q = %{"questions" => %{"other" => %{"type" => "noul"}}}

    {:ok, _} = Aliases.create(c.prj, %{slug: "triage", kind: "decision"})

    # fx first, the working target only as the fallback tier
    {:ok, _} =
      Aliases.set_targets(c.env, "triage", %{
        targets: [
          %{provider_id: fx.id, upstream_model: "gpt-x", priority: 0},
          %{provider_id: c.providers["oai"], upstream_model: "gpt-x", priority: 1}
        ]
      })

    r = decide(c, "triage", q)
    assert r.status == 200, r.body
    assert %{"other" => %{"answer" => true}} = r.json
    upstream()
    upstream()
    assert %{status: :ok, attempts: 2, usage: %{input: input, output: output}} = event()
    assert input > 180 and output > 20

    {:ok, _} = Aliases.create(c.prj, %{slug: "solo", kind: "decision"})

    {:ok, _} =
      Aliases.set_targets(c.env, "solo", %{
        targets: [%{provider_id: fx.id, upstream_model: "gpt-x"}]
      })

    r = decide(c, "solo", q)
    assert r.status >= 500
    assert error_code(r) == "upstream_error"
    assert %{status: :error, usage: %{input: 180, output: 20}} = event()
  end

  test "an OpenRouter base URL behind a gateway path keeps its prefix for Decisions", c do
    {:ok, %{row: row}} =
      Providers.create(
        c.target,
        %{slug: "gw", api_type: :openrouter, base_url: c.up <> "/gw/api/v1", api_key: "up-gw"},
        "t"
      )

    {:ok, _} = Catalog.override(c.prj, row.id, "typesafe/jev-1.14", %{"kind" => "decision"})
    {:ok, _} = Providers.set_direct(c.env, row.id, "typesafe/jev-1.14", true, :cancel)
    r = decide(c, "gw/typesafe/jev-1.14")
    assert r.status == 200, r.body
    assert %{path: "/gw/api/alpha/decisions"} = upstream()
  end

  test "OpenRouter's decisions output modality syncs as the decision kind" do
    assert {:ok, %{"typesafe/jev-2" => %{"kind" => "decision"}}} =
             Catalog.OpenRouter.parse(%{
               "data" => [
                 %{
                   "id" => "typesafe/jev-2",
                   "architecture" => %{
                     "input_modalities" => ["text", "image"],
                     "output_modalities" => ["decisions"]
                   },
                   "pricing" => %{"prompt" => "0.000000042", "completion" => "0"}
                 }
               ]
             })
  end

  # --- smartDecide ----------------------------------------------------------------------------------------------------

  test "unmapped ket.decider defaults to the shipped Jev row: smartDecide asks OpenRouter Decisions",
       c do
    assert {:ok, %{choice: "a", status: "ok", confidence: 0.9}} =
             Decide.run(c.env, %{
               "mode" => "classify",
               "labels" => ["a", "b"],
               "input" => "route me"
             })

    assert %{path: "/api/alpha/decisions", body: body} = upstream()

    assert %{
             "model" => "typesafe/jev-1.14",
             "questions" => %{
               "decision" => %{"type" => "choice", "criteria" => %{"a" => "a", "b" => "b"}}
             }
           } = JSON.decode!(body)

    assert %{purpose: "decision", upstream_model: "typesafe/jev-1.14"} = event()
  end

  test "a decision call is one request row, counted once, with the caller's ids", c do
    AIRecorded.attach()

    assert {:ok, %{status: "ok"}} =
             Decide.run(c.env, %{"mode" => "classify", "labels" => ["a", "b"], "input" => "once"},
               parent_request_id: "air_parent",
               meta: %{eval_run_id: "evr_1"}
             )

    row = AIRecorded.recorded_once("decision")
    assert row.origin == "ket_feature"
    assert row.properties == %{"parent_request_id" => "air_parent", "eval_run_id" => "evr_1"}
    assert AIRecorded.env_requests(c.env) == 1
  end
end
