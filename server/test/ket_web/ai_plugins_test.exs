Code.require_file("../../../bench/mock-provider/lib/ket_mock_provider.ex", __DIR__)

defmodule KetWeb.AIPluginsTest do
  # Request plugins (04 §25.2, #163) over a real listener against bench/mock-provider: web search (native per target,
  # external through the mock's search routes, citations in every client shape, egress policy), file-parser
  # (pdf-text on a fixture PDF with its cache, native passthrough, ocr through a vision model) and
  # response-healing (local repair, re-ask, stream event), plus the ai_search_providers.* Ops. Shares the key cache
  # and the AI snapshot: not async.
  use Ket.RepoCase, async: false

  import Ecto.Query

  alias Ket.{Actor, Keys, Ops, Repo, Secrets, Tenancy}
  alias Ket.AI.{FileParse, Providers, Redacted, Search, SearchProvider}

  @pdf Path.expand("../fixtures/ai/plugins/hello.pdf", __DIR__)
  @link "[ket.example](https://ket.example/docs)"

  setup do
    previous = Application.get_env(:ket, Ket.AI)
    Application.put_env(:ket, Ket.AI, allow_hosts: ["127.0.0.1"], keepalive_ms: 50)

    test_pid = self()
    handler = "ai-plugins-test-#{System.unique_integer([:positive])}"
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

    %{
      org: org,
      prj: prj,
      env: env.id,
      target: %{org_id: org.id, project_id: prj.id},
      port: port,
      up: up,
      sk: sk,
      system: %Actor{kind: :system, id: "system", org_id: org.id}
    }
  end

  @doc false
  def forward_event(_event, measurements, meta, pid), do: send(pid, {:ai, measurements, meta})

  # --- helpers ------------------------------------------------------------------------------------------------------

  # a provider whose `model` may be named directly (`<slug>/<model>`)
  defp provider(c, slug, type, path, model, opts \\ []) do
    {:ok, %{row: row}} =
      Providers.create(
        c.target,
        %{
          slug: slug,
          api_type: type,
          base_url: c.up <> path,
          settings: Keyword.get(opts, :settings, %{}),
          headers: Keyword.get(opts, :headers, %{}),
          api_key: "up-#{slug}"
        },
        "t"
      )

    {:ok, _} = Providers.set_direct(c.env, row.id, model, true, :cancel)
    "#{slug}/#{model}"
  end

  defp exa(c, extra \\ %{}) do
    {:ok, _} =
      Search.create(
        c.prj.id,
        Map.merge(
          %{slug: "exa", kind: :exa, base_url: c.up, api_key: "exa-key", price_micros: 5_000},
          extra
        ),
        "t"
      )
  end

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

    collect(conn, ref, %{status: nil, headers: [], body: ""})
  end

  defp collect(conn, ref, acc) do
    {:ok, conn, responses} = Mint.HTTP.recv(conn, 0, 10_000)

    {acc, done} =
      Enum.reduce(responses, {acc, false}, fn
        {:status, ^ref, s}, {a, d} -> {%{a | status: s}, d}
        {:headers, ^ref, h}, {a, d} -> {%{a | headers: a.headers ++ h}, d}
        {:data, ^ref, b}, {a, d} -> {%{a | body: a.body <> b}, d}
        {:done, ^ref}, {a, _} -> {a, true}
        _, x -> x
      end)

    if done do
      Mint.HTTP.close(conn)
      Map.put(acc, :json, if(String.starts_with?(acc.body, "{"), do: JSON.decode!(acc.body)))
    else
      collect(conn, ref, acc)
    end
  end

  defp chat(c, model, extra) do
    request(
      c,
      "/ai/v1/chat/completions",
      Map.merge(
        %{"model" => model, "messages" => [%{"role" => "user", "content" => "ket analytics"}]},
        extra
      )
    )
  end

  defp header(r, name), do: Enum.find_value(r.headers, fn {k, v} -> if k == name, do: v end)

  defp upstream do
    assert_receive {:mock_request, r}, 5_000
    r
  end

  defp event do
    assert_receive {:ai, _m, meta}, 10_000
    meta
  end

  # the `data:` JSON of the named SSE event
  defp sse_event(body, name) do
    body
    |> String.split("\n\n", trim: true)
    |> Enum.find_value(fn frame ->
      case String.split(frame, "\n") do
        ["event: " <> ^name, "data: " <> d] -> JSON.decode!(d)
        _ -> nil
      end
    end)
  end

  defp pdf_part do
    %{
      "type" => "file",
      "file" => %{
        "filename" => "hello.pdf",
        "file_data" => "data:application/pdf;base64," <> Base.encode64(File.read!(@pdf))
      }
    }
  end

  @schema %{
    "type" => "json_schema",
    "json_schema" => %{
      "name" => "repo",
      "schema" => %{
        "type" => "object",
        "properties" => %{"name" => %{"type" => "string"}, "stars" => %{"type" => "integer"}},
        "required" => ["name", "stars"]
      }
    }
  }

  # --- web ----------------------------------------------------------------------------------------------------------

  test "web: an external search on a target without native search, cited in OpenAI Chat", c do
    model =
      provider(c, "oai", :openai, "/v1", "gpt-mock",
        headers: %{"x-mock-content" => "See #{@link} for details."}
      )

    exa(c)

    r = chat(c, model, %{"plugins" => [%{"id" => "web", "max_results" => 2}]})
    assert r.status == 200, r.body

    s = upstream()
    assert s.method == "POST" and s.path == "/search"
    assert {"x-api-key", "exa-key"} in s.headers
    assert %{"query" => "ket analytics", "numResults" => 2} = JSON.decode!(s.body)

    u = upstream()
    assert u.path == "/v1/chat/completions"
    assert u.body =~ "[1] Result for ket analytics"
    assert u.body =~ "URL: https://mock.example/two"
    refute Map.has_key?(JSON.decode!(u.body), "plugins")

    assert [%{"message" => %{"content" => content, "annotations" => [a, b]}}] = r.json["choices"]
    assert content == "See #{@link} for details."

    assert a == %{
             "type" => "url_citation",
             "url_citation" => %{
               "url" => "https://ket.example/docs",
               "title" => "Result for ket analytics",
               "start_index" => 4,
               "end_index" => 4 + String.length(@link)
             }
           }

    assert %{"url_citation" => %{"url" => "https://mock.example/two", "start_index" => 0}} = b

    meta = event()
    assert meta.plugins == ["web"]
    assert meta.web_engine == "exa:exa"
    assert {meta.search_requests, meta.search_cost_micros} == {1, 5_000}
  end

  test "web: a streamed answer ends with the ket.citations event", c do
    model =
      provider(c, "oai", :openai, "/v1", "gpt-mock",
        headers: %{"x-mock-content" => "Read #{@link} now."}
      )

    exa(c)

    r = chat(c, model, %{"stream" => true, "plugins" => [%{"id" => "web"}]})
    assert r.status == 200, r.body
    assert r.body =~ "data: [DONE]"

    assert %{"annotations" => [first | _] = anns} = sse_event(r.body, "ket.citations")
    assert length(anns) == 3

    assert first == %{
             "type" => "url_citation",
             "url" => "https://ket.example/docs",
             "title" => "Result for ket analytics",
             "start_index" => 5,
             "end_index" => 5 + String.length(@link)
           }

    assert event().search_requests == 1
  end

  test "web: Anthropic searches natively; its citations reach an OpenAI Chat client as annotations",
       c do
    model =
      provider(c, "ant", :anthropic, "", "claude-mock",
        headers: %{"x-mock-fixture" => "plugin_web_anthropic"}
      )

    r = chat(c, model, %{"plugins" => [%{"id" => "web", "max_results" => 3}]})
    assert r.status == 200, r.body

    u = upstream()
    assert u.path == "/v1/messages"

    assert %{"type" => "web_search_20250305", "name" => "web_search", "max_uses" => 3} in JSON.decode!(
             u.body
           )[
             "tools"
           ]

    assert [
             %{
               "message" => %{
                 "content" => "Ket is self-hosted. It ships analytics.",
                 "annotations" => anns
               }
             }
           ] =
             r.json["choices"]

    assert anns == [
             %{
               "type" => "url_citation",
               "url_citation" => %{
                 "url" => "https://ket.example/docs",
                 "title" => "Ket docs",
                 "start_index" => 20,
                 "end_index" => 39
               }
             }
           ]

    meta = event()
    assert {meta.web_engine, meta.search_requests, meta.translated} == {"native", 0, true}
  end

  test "web: Gemini grounding reaches an Anthropic client as text block citations", c do
    model =
      provider(c, "gem", :google, "", "gemini-mock",
        headers: %{"x-mock-fixture" => "plugin_web_gemini"}
      )

    r =
      request(c, "/ai/v1/messages", %{
        "model" => model,
        "max_tokens" => 100,
        "messages" => [%{"role" => "user", "content" => "ket analytics"}],
        "plugins" => [%{"id" => "web"}]
      })

    assert r.status == 200, r.body
    u = upstream()
    assert u.path =~ "gemini-mock:generateContent"
    assert %{"google_search" => %{}} in JSON.decode!(u.body)["tools"]

    assert [%{"type" => "text", "citations" => [cite]}] = r.json["content"]

    assert %{
             "type" => "web_search_result_location",
             "url" => "https://ket.example/docs",
             "title" => "ket.example",
             "cited_text" => "It ships analytics."
           } = cite
  end

  test "web: OpenAI Responses gets the web_search tool; OpenRouter gets the plugin itself", c do
    resp =
      provider(c, "oair", :openai, "/v1", "gpt-mock", settings: %{"supports_responses" => true})

    r =
      request(c, "/ai/v1/responses", %{
        "model" => resp,
        "input" => "ket analytics",
        "plugins" => [
          %{"id" => "web", "web_search_options" => %{"search_context_size" => "high"}}
        ]
      })

    assert r.status == 200, r.body
    body = JSON.decode!(upstream().body)
    assert body["tools"] == [%{"type" => "web_search", "search_context_size" => "high"}]
    refute Map.has_key?(body, "plugins")
    event()

    orm = provider(c, "or", :openrouter, "/api/v1", "openai/gpt-mock")
    plugin = %{"id" => "web", "engine" => "native", "max_results" => 2}

    r = chat(c, orm, %{"plugins" => [plugin, %{"id" => "response-healing"}]})
    assert r.status == 200, r.body
    assert JSON.decode!(upstream().body)["plugins"] == [plugin]
  end

  test "web: no native search and no search provider, an unknown engine, an egress block", c do
    model = provider(c, "oai", :openai, "/v1", "gpt-mock")

    r = chat(c, model, %{"plugins" => [%{"id" => "web"}]})
    assert r.status == 400
    assert %{"code" => "unsupported_feature"} = r.json["error"]

    exa(c)
    r = chat(c, model, %{"plugins" => [%{"id" => "web", "engine" => "brave"}]})
    assert {r.status, r.json["error"]["code"]} == {400, "invalid_input"}

    r = chat(c, model, %{"plugins" => [%{"id" => "nope"}]})
    assert {r.status, r.json["error"]["code"]} == {400, "invalid_input"}

    {:ok, _} =
      Ops.run("script_egress.update", c.system, %{
        "project_id" => c.prj.id,
        "deny_hosts" => ["127.0.0.1"]
      })

    r = chat(c, model, %{"plugins" => [%{"id" => "web", "engine" => "exa"}]})
    assert {r.status, r.json["error"]["code"]} == {403, "forbidden"}
    refute_received {:mock_request, _}
  end

  # --- file-parser --------------------------------------------------------------------------------------------------

  test "file-parser: pdf-text for a target without file input, cached by sha256", c do
    model = provider(c, "oai", :openai, "/v1", "gpt-mock")
    content = [%{"type" => "text", "text" => "summarize"}, pdf_part()]
    msgs = [%{"role" => "user", "content" => content}]

    r = chat(c, model, %{"messages" => msgs, "plugins" => [%{"id" => "file-parser"}]})
    assert r.status == 200, r.body

    u = upstream()
    assert u.body =~ "Hello Ket PDF"
    assert u.body =~ "Second page"
    assert u.body =~ "[hello.pdf]"
    refute u.body =~ "file_data"
    assert event().files_parsed == 1

    assert [%FileParse{engine: "pdf-text:100"} = row] = Repo.all(FileParse)

    Repo.update_all(from(f in FileParse, where: f.engine == ^row.engine),
      set: [text: "CACHED TEXT"]
    )

    r =
      chat(c, model, %{
        "messages" => msgs,
        "plugins" => [%{"id" => "file-parser", "pdf" => %{"engine" => "pdf-text"}}]
      })

    assert r.status == 200
    assert upstream().body =~ "CACHED TEXT"
    event()

    # max_pages is part of the cache key
    r =
      chat(c, model, %{
        "messages" => msgs,
        "plugins" => [%{"id" => "file-parser", "max_pages" => 1}]
      })

    assert r.status == 200
    body = upstream().body
    assert body =~ "Hello Ket PDF"
    refute body =~ "Second page"
  end

  test "web + file-parser: the search query is the user's own text, never the parsed PDF", c do
    model = provider(c, "oai", :openai, "/v1", "gpt-mock")
    exa(c)
    content = [pdf_part(), %{"type" => "text", "text" => "summarize this"}]

    r =
      chat(c, model, %{
        "messages" => [%{"role" => "user", "content" => content}],
        "plugins" => [%{"id" => "web"}, %{"id" => "file-parser"}]
      })

    assert r.status == 200, r.body
    s = upstream()
    assert s.path == "/search"
    assert %{"query" => "summarize this"} = JSON.decode!(s.body)
    assert upstream().body =~ "Hello Ket PDF"
    event()
  end

  test "file-parser: Anthropic reads files natively; ocr goes through a vision model", c do
    ant = provider(c, "ant", :anthropic, "", "claude-mock")

    doc = %{
      "type" => "document",
      "source" => %{
        "type" => "base64",
        "media_type" => "application/pdf",
        "data" => Base.encode64(File.read!(@pdf))
      }
    }

    r =
      request(c, "/ai/v1/messages", %{
        "model" => ant,
        "max_tokens" => 50,
        "messages" => [
          %{"role" => "user", "content" => [doc, %{"type" => "text", "text" => "hi"}]}
        ],
        "plugins" => [%{"id" => "file-parser"}]
      })

    assert r.status == 200, r.body
    body = JSON.decode!(upstream().body)
    assert [%{"content" => [%{"type" => "document"}, _]}] = body["messages"]
    refute Map.has_key?(body, "plugins")
    assert event().files_parsed == 0

    oai = provider(c, "oai", :openai, "/v1", "gpt-mock")
    ocr = provider(c, "gem", :google, "", "gemini-ocr")

    r =
      chat(c, oai, %{
        "messages" => [%{"role" => "user", "content" => [pdf_part()]}],
        "plugins" => [%{"id" => "file-parser", "pdf" => %{"engine" => "ocr"}, "model" => ocr}]
      })

    assert r.status == 200, r.body
    o = upstream()
    assert o.path =~ "gemini-ocr:generateContent"
    assert o.body =~ "inlineData"
    assert upstream().body =~ "tok tok tok tok tok"

    meta = event()
    assert meta.files_parsed == 1
    assert meta.plugin_usage.output > 0
    assert [%FileParse{engine: engine}] = Repo.all(FileParse)
    assert engine == "ocr:#{c.env}:gem/gemini-ocr"
  end

  # --- response-healing ---------------------------------------------------------------------------------------------

  test "response-healing: a fenced answer with a trailing comma and a numeric string is repaired",
       c do
    model =
      provider(c, "fx", :openai, "/v1", "gpt-mock",
        headers: %{"x-mock-fixture" => "plugin_heal_fence"}
      )

    r =
      chat(c, model, %{"response_format" => @schema, "plugins" => [%{"id" => "response-healing"}]})

    assert r.status == 200, r.body
    assert header(r, "ket-healed") == "1"
    assert [%{"message" => %{"content" => content}}] = r.json["choices"]
    assert JSON.decode!(content) == %{"name" => "Ket", "stars" => 5}
    assert event().healed
  end

  test "response-healing: an answer beyond repair is re-asked on the same target", c do
    model =
      provider(c, "fx", :openai, "/v1", "gpt-mock",
        headers: %{"x-mock-fixture" => "plugin_heal_reask"}
      )

    r =
      chat(c, model, %{"response_format" => @schema, "plugins" => [%{"id" => "response-healing"}]})

    assert r.status == 200, r.body
    assert [%{"message" => %{"content" => content}}] = r.json["choices"]
    assert JSON.decode!(content) == %{"name" => "Ket", "stars" => 5}

    first = JSON.decode!(upstream().body)
    second = JSON.decode!(upstream().body)
    assert length(second["messages"]) == length(first["messages"]) + 2
    assert %{"role" => "assistant"} = bad = Enum.at(second["messages"], -2)
    assert JSON.encode!(bad) =~ "Sorry, I am not sure."
    assert JSON.encode!(List.last(second["messages"])) =~ "not valid JSON"

    meta = event()
    assert {meta.usage.input, meta.usage.output} == {52, 14}
    refute meta.healed
  end

  test "response-healing: a failed re-ask still records the first round's usage and attempts",
       c do
    model =
      provider(c, "fx", :openai, "/v1", "gpt-mock",
        headers: %{"x-mock-fixture" => "plugin_heal_reask_fail"}
      )

    r =
      chat(c, model, %{"response_format" => @schema, "plugins" => [%{"id" => "response-healing"}]})

    assert r.status == 400, r.body
    assert header(r, "ket-attempts") == "2"
    upstream()
    upstream()

    meta = event()
    assert meta.status == :upstream_error
    assert {meta.usage.input, meta.usage.output} == {12, 6}
    assert meta.attempts == 2
  end

  test "response-healing: a stream ends with the ket.healing event", c do
    model =
      provider(c, "oai", :openai, "/v1", "gpt-mock",
        headers: %{"x-mock-content" => ~s({"name": "Ket", "stars": "5"})}
      )

    r =
      chat(c, model, %{
        "stream" => true,
        "response_format" => @schema,
        "plugins" => [%{"id" => "response-healing"}]
      })

    assert r.status == 200, r.body

    assert %{"healed" => true, "valid" => true, "object" => %{"name" => "Ket", "stars" => 5}} =
             sse_event(r.body, "ket.healing")

    assert event().healed
  end

  # --- ai_search_providers.* ----------------------------------------------------------------------------------------

  test "ai_search_providers.* Ops", c do
    run = fn op, params -> Ops.run(op, c.system, params) end

    assert {:ok, %{slug: "exa", kind: "exa", has_key: true, price_micros: 5_000, max_results: 3}} =
             run.("ai_search_providers.create", %{
               "project_id" => c.prj.id,
               "slug" => "exa",
               "kind" => "exa",
               "base_url" => c.up,
               "api_key" => "exa-key",
               "price_micros" => 5_000,
               "max_results" => 3
             })

    assert {:ok, s} = Secrets.get(c.prj.id, "ai_search_exa_key")
    assert {:ok, "exa-key"} = Secrets.value(c.prj.id, c.env, s.name)

    assert {:error, %{code: :conflict}} =
             run.("ai_search_providers.create", %{
               "project_id" => c.prj.id,
               "slug" => "exa",
               "kind" => "exa"
             })

    # nothing listens on port 1: the test answers ok false
    assert {:ok, %{slug: "sx", has_key: false, base_url: "http://127.0.0.1:1"}} =
             run.("ai_search_providers.create", %{
               "project_id" => c.prj.id,
               "slug" => "sx",
               "kind" => "searxng",
               "base_url" => "http://127.0.0.1:1/"
             })

    assert {:error, %{code: :invalid_input}} =
             run.("ai_search_providers.create", %{
               "project_id" => c.prj.id,
               "slug" => "nourl",
               "kind" => "searxng"
             })

    assert {:ok, %{search_providers: [%{slug: "exa"}], next: next}} =
             run.("ai_search_providers.list", %{"project_id" => c.prj.id, "limit" => 1})

    assert {:ok, %{search_providers: [%{slug: "sx"}], next: nil}} =
             run.("ai_search_providers.list", %{"project_id" => c.prj.id, "after" => next})

    assert {:ok, %{price_micros: 4_000, disabled: true}} =
             run.("ai_search_providers.update", %{
               "project_id" => c.prj.id,
               "slug" => "exa",
               "price_micros" => 4_000,
               "disabled" => true
             })

    # a disabled provider is tested with its key
    assert {:ok, %{ok: true}} =
             run.("ai_search_providers.test", %{"env_id" => c.env, "slug" => "exa"})

    assert {"x-api-key", "exa-key"} in upstream().headers

    assert {:ok, %{disabled: false}} =
             run.("ai_search_providers.update", %{
               "project_id" => c.prj.id,
               "slug" => "exa",
               "disabled" => false
             })

    assert {:ok, %{ok: true, results: 3, error: nil}} =
             run.("ai_search_providers.test", %{"env_id" => c.env, "slug" => "exa"})

    assert %{path: "/search"} = upstream()

    assert {:ok, %{ok: false}} =
             run.("ai_search_providers.test", %{"env_id" => c.env, "slug" => "sx"})

    assert {:ok, %{slug: "exa"}} =
             run.("ai_search_providers.get", %{"project_id" => c.prj.id, "slug" => "exa"})

    assert {:ok, %{slug: "exa"}} =
             run.("ai_search_providers.delete", %{"project_id" => c.prj.id, "slug" => "exa"})

    assert {:error, %{code: :not_found}} = Secrets.get(c.prj.id, "ai_search_exa_key")

    assert {:error, %{code: :not_found}} =
             run.("ai_search_providers.get", %{"project_id" => c.prj.id, "slug" => "exa"})
  end

  test "a kind change moves a row on the old default URL to the new kind's default", c do
    {:ok, _} = Search.create(c.prj.id, %{slug: "k", kind: :exa, api_key: "x"}, "t")
    {:ok, row, _} = Search.update(c.prj.id, "k", %{kind: :brave}, "t")
    assert row.base_url == SearchProvider.default_url(:brave)

    # a custom URL is kept
    {:ok, row, _} = Search.update(c.prj.id, "k", %{base_url: c.up}, "t")
    {:ok, row2, _} = Search.update(c.prj.id, "k", %{kind: :tavily}, "t")
    assert row2.base_url == row.base_url
  end

  test "every search kind's wire shape against the mock", c do
    for kind <- [:exa, :tavily, :serper, :brave, :searxng] do
      sp = %{
        slug: "s",
        kind: kind,
        base_url: c.up,
        api_key: Redacted.wrap("k"),
        price_micros: 0,
        project_id: c.prj.id
      }

      assert {:ok, [first, _]} = Search.query(sp, "ket docs", 2), inspect(kind)

      assert first == %{
               title: "Result for ket docs",
               url: "https://ket.example/docs",
               snippet: "Ket is a self-hosted platform."
             }

      r = upstream()
      assert r.path in ["/search", "/res/v1/web/search"], inspect(kind)
    end
  end
end
