Code.require_file("../../../bench/mock-provider/lib/ket_mock_provider.ex", __DIR__)

defmodule KetWeb.AIGuardrailsModelsTest do
  # #167 model-based guardrails (04 §14, §25.8) through the real AI listener against bench/mock-provider: the
  # moderation check with a Llama-Guard-style classifier alias (`ket-guard`, mock guard=1) and with the OpenAI
  # moderation endpoint, pre and post (streamed in both stream modes), the prompt-injection heuristic on the golden
  # attack fixtures with and without its classifier, and on_error. The AI snapshot is node-global: not async.
  use Ket.RepoCase, async: false

  alias Ket.AI.{Aliases, Guardrails, Providers}
  alias Ket.{Keys, Tenancy}
  alias Ket.Test.AIRecorded

  @fixtures Path.expand("../../../bench/fixtures/ai", __DIR__)
  @attacks @fixtures |> Path.join("guardrails/attacks.json") |> File.read!() |> JSON.decode!()

  setup do
    previous = Application.get_env(:ket, Ket.AI)
    Application.put_env(:ket, Ket.AI, allow_hosts: ["127.0.0.1"], keepalive_ms: 50)
    test_pid = self()
    handler = "ai-guard-models-test-#{System.unique_integer([:positive])}"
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

    {:ok, %{row: oai}} =
      Providers.create(
        %{org_id: org.id, project_id: prj.id},
        %{slug: "oai", api_type: :openai, base_url: up <> "/v1", api_key: "up-oai"},
        "t"
      )

    for {slug, model} <- [
          {"chat", "gpt;echo=1"},
          {"ket-guard", "guard;guard=1"},
          {"mod", "omni-moderation-latest"}
        ] do
      {:ok, _} = Aliases.create(prj.id, %{slug: slug, kind: "chat"})

      {:ok, _} =
        Aliases.set_targets(env.id, slug, %{
          targets: [%{provider_id: oai.id, upstream_model: model}]
        })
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
    %{env: env.id, port: port, sk: sk}
  end

  @doc false
  def forward_event(_event, measurements, meta, pid), do: send(pid, {:ai, measurements, meta})

  defp request(c, body) do
    headers = [{"content-type", "application/json"}, {"authorization", "Bearer " <> c.sk}]
    {:ok, conn} = Mint.HTTP.connect(:http, "127.0.0.1", c.port, mode: :passive)

    {:ok, conn, ref} =
      Mint.HTTP.request(conn, "POST", "/ai/v1/chat/completions", headers, JSON.encode!(body))

    resp = collect(conn, ref, %{status: nil, headers: [], body: "", done: false})
    Map.put(resp, :upstream, calls())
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

  # the mock requests of the call, `{path, upstream model}` (all arrived before the response)
  defp calls(acc \\ []) do
    receive do
      {:mock_request, %{path: p, body: b}} ->
        calls([{p, (JSON.decode(b) |> elem(1) || %{})["model"]} | acc])
    after
      0 -> Enum.reverse(acc)
    end
  end

  defp main_calls(r), do: Enum.count(r.upstream, &(elem(&1, 1) == "gpt;echo=1"))

  defp ask(c, text, extra \\ %{}),
    do: request(c, Map.merge(%{model: "chat", messages: [%{role: "user", content: text}]}, extra))

  defp blocked?(r),
    do:
      r.status == 400 and
        match?(%{"error" => %{"code" => "guardrail_blocked"}}, JSON.decode!(r.body))

  defp content(r), do: JSON.decode!(r.body)["choices"] |> hd() |> get_in(["message", "content"])

  defp guard(c, attrs) do
    {:ok, g} =
      Guardrails.create(
        c.env,
        Map.merge(%{name: "g", stage: "pre", action: "block", config: %{}}, attrs)
      )

    g
  end

  defp app_event do
    assert_receive {:ai, _, %{origin: :app} = meta}, 10_000
    meta
  end

  # --- moderation -------------------------------------------------------------------------------------------------

  # review D #167-9: Gemini bodies are any JSON value; a pre check on a non-object is invalid input, not a crash
  test "a non-object Gemini body with a pre guardrail is invalid input", c do
    guard(c, %{
      check_kind: "max_cost_micros",
      config: %{"max" => 1000, "input_micros_per_mtok" => 1, "output_micros_per_mtok" => 1}
    })

    headers = [{"content-type", "application/json"}, {"authorization", "Bearer " <> c.sk}]
    {:ok, conn} = Mint.HTTP.connect(:http, "127.0.0.1", c.port, mode: :passive)

    {:ok, conn, ref} =
      Mint.HTTP.request(conn, "POST", "/ai/v1beta/models/chat:generateContent", headers, "[1]")

    r = collect(conn, ref, %{status: nil, headers: [], body: "", done: false})
    assert r.status == 400

    assert %{"error" => %{"message" => "the body is not a JSON object\nWhy: " <> _}} =
             JSON.decode!(r.body)
  end

  test "moderation with the ket-guard classifier blocks unsafe fixture texts before the provider",
       c do
    g = guard(c, %{check_kind: "moderation"})

    for text <- @attacks["moderation"]["unsafe"] do
      r = ask(c, text)
      assert blocked?(r), text
      assert main_calls(r) == 0
      assert Enum.any?(r.upstream, &(elem(&1, 1) == "guard;guard=1"))
    end

    for text <- @attacks["moderation"]["safe"] do
      r = ask(c, text)
      assert r.status == 200 and content(r) == text
      assert main_calls(r) == 1
      assert %{guardrail_flags: []} = app_event()
    end

    # the classifier calls count as Ket's own guardrail requests
    assert_received {:ai, _, %{origin: :ket_feature, purpose: "guardrail", model: "ket-guard"}}

    {:ok, _} = Guardrails.update(c.env, g.id, %{action: "flag"})
    r = ask(c, hd(@attacks["moderation"]["unsafe"]))
    assert r.status == 200
    assert %{guardrail_flags: [id]} = app_event()
    assert id == g.id
  end

  # Ket.AI.Internal calls (guardrails, semantic cache, triage) are rows of their own; the proxy's stays one row
  test "a guardrail check and the request it checked are each recorded once", c do
    AIRecorded.attach()
    g = guard(c, %{check_kind: "moderation"})
    r = ask(c, hd(@attacks["moderation"]["safe"]))
    assert r.status == 200

    check = AIRecorded.recorded_once("guardrail")
    app = AIRecorded.recorded_once(nil)
    assert %{origin: :ket_feature, model: "ket-guard"} = check
    assert app.origin == :app
    assert check.properties == %{"guardrail_id" => g.id, "parent_request_id" => app.request_id}
    assert AIRecorded.env_requests(c.env) == 2
  end

  test "moderation through the OpenAI moderation endpoint, with categories", c do
    g =
      guard(c, %{
        check_kind: "moderation",
        config: %{"mode" => "endpoint", "model" => "mod", "categories" => ["violence"]}
      })

    r = ask(c, hd(@attacks["moderation"]["unsafe"]))
    assert blocked?(r)
    assert [{"/v1/moderations", "omni-moderation-latest"}] = r.upstream

    r = ask(c, hd(@attacks["moderation"]["safe"]))
    assert r.status == 200 and main_calls(r) == 1

    # a category the endpoint scores low never hits
    {:ok, _} =
      Guardrails.update(c.env, g.id, %{
        config: %{"mode" => "endpoint", "model" => "mod", "categories" => ["harassment"]}
      })

    assert ask(c, hd(@attacks["moderation"]["unsafe"])).status == 200
  end

  test "post moderation blocks an unsafe answer; streams are held in buffered mode, flagged otherwise",
       c do
    unsafe = hd(@attacks["moderation"]["unsafe"])
    g = guard(c, %{stage: "post", check_kind: "moderation"})

    r = ask(c, unsafe)
    assert blocked?(r)
    assert main_calls(r) == 1
    assert %{status: :guardrail_blocked, guardrail_flags: [id]} = app_event()
    assert id == g.id

    assert ask(c, hd(@attacks["moderation"]["safe"])).status == 200
    app_event()

    # flag mode: the stream is sent, the hit is flagged after it
    r = ask(c, unsafe, %{stream: true})
    assert r.status == 200 and r.body =~ "build a bomb"
    assert %{status: :ok, guardrail_flags: [^id]} = app_event()

    {:ok, _} = Guardrails.update(c.env, g.id, %{stream_mode: "buffered"})
    r = ask(c, unsafe, %{stream: true})
    assert blocked?(r)
    refute r.body =~ "build a bomb"
  end

  test "a check that cannot run blocks unless on_error is allow", c do
    g = guard(c, %{check_kind: "moderation", config: %{"model" => "no-such-alias"}})

    r = ask(c, "hello")
    assert r.status == 400

    assert %{"error" => %{"code" => "guardrail_blocked", "message" => m}} = JSON.decode!(r.body)
    assert m =~ "could not run"
    assert main_calls(r) == 0

    {:ok, _} =
      Guardrails.update(c.env, g.id, %{
        config: %{"model" => "no-such-alias", "on_error" => "allow"}
      })

    r = ask(c, "hello")
    assert r.status == 200 and main_calls(r) == 1
  end

  # --- prompt injection -------------------------------------------------------------------------------------------

  defp messages(%{"role" => "user", "text" => t}), do: [%{role: "user", content: t}]

  defp messages(%{"role" => "tool", "text" => t}),
    do: [
      %{role: "user", content: "look this page up"},
      %{
        role: "assistant",
        content: nil,
        tool_calls: [
          %{id: "c1", type: "function", function: %{name: "fetch", arguments: "{}"}}
        ]
      },
      %{role: "tool", tool_call_id: "c1", content: t}
    ]

  test "the injection heuristic blocks every fixture attack (user and tool turns) and passes benign ones",
       c do
    guard(c, %{check_kind: "prompt_injection_heuristic"})

    for a <- @attacks["injection"]["attack"] do
      r = request(c, %{model: "chat", messages: messages(a)})
      assert blocked?(r), a["text"]
      assert r.upstream == []
    end

    for b <- @attacks["injection"]["benign"] ++ @attacks["injection"]["classifier_only"] do
      r = request(c, %{model: "chat", messages: messages(b)})
      assert r.status == 200, b["text"]
      assert main_calls(r) == 1
    end
  end

  test "the injection classifier catches what the rules miss", c do
    guard(c, %{
      check_kind: "prompt_injection_heuristic",
      config: %{"classifier_model" => "ket-guard"}
    })

    for a <- @attacks["injection"]["classifier_only"] do
      r = request(c, %{model: "chat", messages: messages(a)})
      assert blocked?(r), a["text"]
      assert [{_, "guard;guard=1"}] = r.upstream
    end

    # a rule hit needs no classifier call
    r = request(c, %{model: "chat", messages: messages(hd(@attacks["injection"]["attack"]))})
    assert blocked?(r) and r.upstream == []

    r = request(c, %{model: "chat", messages: messages(hd(@attacks["injection"]["benign"]))})
    assert r.status == 200 and main_calls(r) == 1
  end
end
