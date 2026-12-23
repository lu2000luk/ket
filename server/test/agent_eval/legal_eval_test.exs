Code.require_file("../../../bench/mock-provider/lib/ket_mock_provider.ex", __DIR__)

defmodule Ket.AgentEval.LegalTest do
  # #429 (22 §17): bench/agent-evals/cases/legal, Op `legal_assist.run`. The model's answers replay from
  # bench/agent-evals/cassettes/<id>.json through Ket's AI proxy; everything else is real: templates, documents, the
  # facts of the fixture install, the checks of the answer and the Ops that save it. PDFs come from a fake renderer.
  # A case may set up `template` (key `nda`, published), `party`, `document` (its id is `$document` in inputs), a
  # `published` built-in template, AI `providers` (before) and `providers_after`, and a `docx` sent as the file.
  use Ket.RepoCase, async: false

  alias Ket.{Actor, Agent, AI, Legal, Ops, Storage, Tenancy}
  alias Ket.Agent.Tools
  alias Ket.AI.Plugins.FileParser
  alias Ket.AI.{ProviderRow, Providers}
  alias Ket.Audit.Entry
  alias Ket.Legal.Document
  alias Ket.Ops.Catalog
  alias Ket.Tenancy.{Member, Membership}

  @cases Path.expand("../../../bench/agent-evals/cases/legal", __DIR__)
  @case_files @cases |> Path.join("*.json") |> Path.wildcard() |> Enum.sort()
  for f <- @case_files, do: @external_resource(f)

  defmodule FakeRenderer do
    @moduledoc false
    def legal(input, _opts),
      do: {:ok, %{pdf: "%PDF-1.7\n#{:erlang.phash2(input)}\n%%EOF", pages: 1, fields: []}}
  end

  defmodule ScriptedModel do
    @moduledoc false
    # answers `content` after running `fun`: what somebody else does while the model works
    @behaviour Plug
    import Plug.Conn

    @impl true
    def init(opts), do: opts

    @impl true
    def call(conn, {content, fun}) do
      {:ok, _, conn} = read_body(conn)
      fun.()

      body = %{
        id: "x",
        object: "chat.completion",
        created: 0,
        model: "gpt",
        choices: [
          %{
            index: 0,
            finish_reason: "stop",
            message: %{role: "assistant", content: Jason.encode!(content)}
          }
        ],
        usage: %{prompt_tokens: 1, completion_tokens: 1, total_tokens: 2}
      }

      conn |> put_resp_content_type("application/json") |> send_resp(200, Jason.encode!(body))
    end
  end

  setup do
    root = Path.join(System.tmp_dir!(), "ket-legal-eval-#{System.unique_integer([:positive])}")
    previous = Application.get_env(:ket, AI)
    Application.put_env(:ket, AI, allow_hosts: ["127.0.0.1"], keepalive_ms: 50)
    Application.put_env(:ket, Storage, root: root)
    Application.put_env(:ket, Legal, renderer: FakeRenderer)

    on_exit(fn ->
      Application.delete_env(:ket, Storage)
      Application.delete_env(:ket, Legal)
      File.rm_rf(root)

      if previous,
        do: Application.put_env(:ket, AI, previous),
        else: Application.delete_env(:ket, AI)
    end)

    mock = start_supervised!({KetMock.Provider, notify: self()})
    {:ok, org} = Tenancy.create_org(%{slug: "acme", name: "Acme"})
    {:ok, prj} = Tenancy.create_project(%{org_id: org.id, slug: "app", name: "App"})

    {:ok, env} =
      Tenancy.create_environment(%{
        project_id: prj.id,
        slug: "production",
        name: "Production",
        kind: :production
      })

    mem = Repo.insert!(%Member{email: "admin@b.c"})
    Repo.insert!(%Membership{org_id: org.id, member_id: mem.id, role: "admin"})

    %{
      org: org,
      p: prj.id,
      env: env,
      admin: %Actor{kind: :member, id: mem.id, org_id: org.id, request_id: "req-legal"},
      up: "http://127.0.0.1:#{KetMock.Provider.port(mock)}/v1"
    }
  end

  defp call(c, op, input, actor \\ nil, opts \\ []),
    do: Ops.run(op, actor || c.admin, Map.put(input, "project_id", c.p), opts)

  defp run!(c, op, input) do
    assert {:ok, out} = call(c, op, input)
    out
  end

  defp model(c, cassette) do
    {:ok, %{row: row}} =
      Providers.create(
        %{org_id: c.org.id, project_id: c.p},
        %{
          slug: "cas",
          api_type: :openai,
          base_url: c.up,
          api_key: "k",
          headers: %{"x-mock-cassette" => cassette}
        },
        "t"
      )

    mode = %{"provider_id" => row.id, "upstream_model" => "gpt"}

    {:ok, _} =
      Ops.run("agent.settings_update", c.admin, %{
        "env_id" => c.env.id,
        "fast" => mode,
        "smart" => mode
      })
  end

  defp providers(c, list) do
    for [slug, url] <- list || [] do
      Repo.insert!(%ProviderRow{
        org_id: c.org.id,
        slug: slug,
        name: slug,
        base_url: url,
        api_type: :openai
      })
    end
  end

  # -> the case with `$document` and the DOCX filled in
  defp setup_case(c, kase) do
    model(c, kase["id"])
    providers(c, kase["providers"])

    run!(c, "legal_settings.update", %{
      "company" => %{
        "legal_name" => "Acme Ltd",
        "address" => "Dublin",
        "email" => "hi@acme.example"
      }
    })

    if content = kase["template"] do
      run!(c, "legal_templates.create", %{"key" => "nda", "name" => "NDA", "content" => content})
      run!(c, "legal_templates.publish", %{"id" => "nda"})
    end

    party = kase["party"] && run!(c, "legal_parties.create", kase["party"])
    doc = kase["document"] && document(c, kase["document"], party)

    if key = kase["published"] do
      d = run!(c, "legal_documents.create", %{"template" => key, "render" => true})
      run!(c, "legal_documents.publish", %{"id" => d.id})
    end

    providers(c, kase["providers_after"])

    kase =
      kase
      |> Jason.encode!()
      |> String.replace("$document", if(doc, do: doc.id, else: ""))
      |> Jason.decode!()

    if x = kase["docx"],
      do: put_in(kase, ["input", "file"], %{"name" => "redline.docx", "data" => docx(x)}),
      else: kase
  end

  defp document(c, d, party) do
    input = %{
      "template" => "nda",
      "party_id" => party.id,
      "vars" => d["vars"],
      "render" => d["render"] != false
    }

    run!(c, "legal_documents.create", input)
  end

  defp docx(%{"document" => body, "comments" => comments}) do
    ns = ~s(xmlns:w="http://schemas.openxmlformats.org/wordprocessingml/2006/main")

    files = [
      {~c"word/document.xml", "<w:document #{ns}><w:body>#{body}</w:body></w:document>"},
      {~c"word/comments.xml", "<w:comments #{ns}>#{comments}</w:comments>"}
    ]

    {:ok, {_, bytes}} = :zip.create(~c"r.docx", files, [:memory])
    Base.encode64(bytes)
  end

  defp prompts do
    receive do
      {:mock_request, %{path: "/v1/chat/completions", body: b}} ->
        [
          b |> Jason.decode!() |> Map.fetch!("messages") |> Enum.map_join("\n", & &1["content"])
          | prompts()
        ]

      {:mock_request, _} ->
        prompts()
    after
      0 -> []
    end
  end

  defp json(out), do: out |> Catalog.json() |> Jason.encode!() |> Jason.decode!()

  # every key of `expected` matches; lists element by element
  defp subset?(%{} = e, %{} = a),
    do: Enum.all?(e, fn {k, v} -> Map.has_key?(a, k) and subset?(v, a[k]) end)

  defp subset?(e, a) when is_list(e) and is_list(a),
    do: length(e) == length(a) and Enum.all?(Enum.zip(e, a), fn {x, y} -> subset?(x, y) end)

  defp subset?(e, a), do: e == a

  for file <- @case_files do
    kase = file |> File.read!() |> Jason.decode!()
    @kase kase

    test "legal: #{kase["id"]}", c do
      kase = setup_case(c, @kase)
      expect = kase["expect"]

      assert {:ok, out} = call(c, "legal_assist.run", kase["input"])
      out = json(out)
      assert out["disclaimer"] =~ "Not legal advice"
      assert subset?(expect["output"], out), inspect(out, pretty: true)

      for f <- expect["findings"] || [] do
        {words, f} = Map.pop(f, "message_contains", [])
        found = Enum.find(out["findings"], &subset?(f, &1))
        assert found, "no #{inspect(f)} in #{inspect(out["findings"], pretty: true)}"
        for w <- words, do: assert(found["message"] =~ w)
      end

      sent = prompts()
      assert length(sent) == expect["model_calls"]
      all = Enum.join(sent, "\n")
      # texts travel as JSON strings
      for s <- expect["prompt_contains"] || [], do: assert(all =~ s, "prompt lacks #{s}")
      for s <- expect["prompt_excludes"] || [], do: refute(all =~ s)

      for a <- expect["after"] || [] do
        got = json(run!(c, a["op"], a["input"]))
        assert subset?(a["output"], got), inspect(got, pretty: true)
      end

      if n = expect["documents"], do: assert(Repo.aggregate(Document, :count) == n)
    end
  end

  describe "who may, and what stops before the model" do
    setup c do
      model(c, "legal_draft_clause")
      :ok
    end

    @clause %{"task" => "draft", "clause" => true, "prompt" => "x"}

    test "needs agent:read; save needs legal:write; personal data needs pii:read", c do
      for {scopes, input, says} <- [
            {["legal:read"], @clause, "agent:read"},
            {["legal:read", "agent:read"],
             %{"task" => "draft", "prompt" => "x", "key" => "k", "save" => true}, "legal:write"},
            {["legal:read", "agent:read"], Map.put(@clause, "include_personal", true), "pii:read"}
          ] do
        assert {:error, %{code: :forbidden, message: m}} =
                 call(c, "legal_assist.run", input, %{c.admin | scopes: scopes})

        assert m =~ says
      end

      assert prompts() == []
    end

    test "incomplete or unreadable input says what to send", c do
      zip = "PK" <> :crypto.strong_rand_bytes(40)

      for {input, says} <- [
            {%{"task" => "draft"}, "needs a prompt"},
            {%{"task" => "draft", "prompt" => "x", "save" => true}, "needs a key"},
            {%{"task" => "draft", "prompt" => "x", "template_id" => "ket-dpa", "save" => true},
             "read-only"},
            {%{"task" => "review", "text" => "x"}, "document_id"},
            {%{"task" => "review", "template_id" => "ket-dpa"}, "file (DOCX or PDF)"},
            {%{"task" => "review", "template_id" => "ket-dpa", "file" => %{"data" => "%%"}},
             "not base64"},
            {%{
               "task" => "review",
               "template_id" => "ket-dpa",
               "file" => %{"data" => Base.encode64(zip)}
             }, "not a readable DOCX"},
            {%{"task" => "check", "text" => "x"}, "needs its type"},
            {%{"task" => "explain", "text" => " "}, "has no text"},
            {%{"task" => "explain", "text" => "x", "save" => true}, "only draft and fill"}
          ] do
        assert {:error, %{code: :invalid_input, message: m}} = call(c, "legal_assist.run", input)
        assert m =~ says, m
      end

      assert prompts() == []
    end

    test "is audited without the texts, and limited per member", c do
      boot = Application.get_env(:ket, :boot, [])
      Application.put_env(:ket, :boot, Keyword.put(boot, :legal_assist_per_minute, 1))
      on_exit(fn -> Application.put_env(:ket, :boot, boot) end)

      # two calls in one minute, or three when it just turned
      results = for _ <- 1..3, do: call(c, "legal_assist.run", @clause)
      assert {:ok, %{status: "ok"}} = hd(results)
      assert Enum.any?(results, &match?({:error, %{code: :rate_limited}}, &1))

      assert [entry | _] = Repo.all(from(e in Entry, where: e.op == "read:legal_assist.run"))
      assert entry.changes["task"] == [nil, "draft"]
      refute is_map_key(entry.changes, "prompt")
    end
  end

  describe "answers of a scripted model" do
    # -> the case of `id` with a model that answers `content` after `fun`
    defp scripted(c, id, content, fun \\ fn -> :ok end, change \\ & &1) do
      server =
        start_supervised!(
          {Bandit,
           plug: {ScriptedModel, {content, fun}}, ip: :loopback, port: 0, startup_log: false}
        )

      {:ok, {_, port}} = ThousandIsland.listener_info(server)
      kase = @cases |> Path.join(id <> ".json") |> File.read!() |> Jason.decode!()
      setup_case(%{c | up: "http://127.0.0.1:#{port}/v1"}, change.(kase))
    end

    @edit %{
      "edits" => [%{"find" => "EUR 100,000", "replace" => "EUR 250,000"}],
      "change_summary" => "Cap raised.",
      "confidence" => 0.9
    }

    test "a template somebody changed meanwhile is not overwritten", c do
      kase =
        scripted(c, "legal_draft_edits", @edit, fn ->
          {:ok, t} = call(c, "legal_templates.get", %{"id" => "nda"})
          locales = put_in(json(t)["content"]["locales"], ["en", "title"], "Corrected")
          input = %{"id" => "nda", "content" => %{"locales" => locales}}
          {:ok, _} = call(c, "legal_templates.update", input)
        end)

      out = run!(c, "legal_assist.run", kase["input"])
      assert out.saved == nil
      assert out.content["locales"]["en"]["body"] =~ "EUR 250,000"
      assert [%{message: "not saved: nda was changed while" <> _}] = out.errors

      after_edit = json(run!(c, "legal_templates.get", %{"id" => "nda"}))
      assert after_edit["content"]["locales"]["en"]["title"] == "Corrected"
      assert after_edit["content"]["locales"]["en"]["body"] =~ "EUR 100,000"
    end

    test "the locales a draft did not change are named", c do
      kase =
        scripted(c, "legal_draft_edits", @edit, fn -> :ok end, fn kase ->
          update_in(kase, ["template", "locales"], &Map.put(&1, "de", &1["en"]))
        end)

      out = run!(c, "legal_assist.run", kase["input"])
      assert ["only en was changed: de still say" <> _] = out.warnings
      assert out.saved
    end

    test "fill keeps a value the request does not name", c do
      answer = %{"vars" => %{"months" => 24, "city" => "Berlin"}, "confidence" => 0.9}

      kase =
        scripted(c, "legal_fill_document", answer, fn -> :ok end, fn kase ->
          put_in(kase, ["document", "vars"], %{"months" => 12})
        end)

      input = Map.put(kase["input"], "prompt", "They sign in Berlin.")
      out = run!(c, "legal_assist.run", input)
      assert out.vars == %{"city" => "Berlin"}
      assert ["vars.months keeps its value; the model proposed 24" <> _] = out.warnings
      doc = json(run!(c, "legal_documents.get", %{"id" => input["document_id"]}))
      assert doc["document"]["vars"] == %{"months" => 12, "city" => "Berlin"}

      out =
        run!(c, "legal_assist.run", Map.put(input, "prompt", "Change the term in months to 24."))

      assert out.vars == %{"months" => 24}
      assert out.warnings == []
    end

    test "a quote of nothing but marks is not verified", c do
      answer = %{
        "explanation" => [%{"clause" => "1", "quote" => "***", "text" => "x"}],
        "confidence" => 0.9
      }

      scripted(c, "legal_draft_clause", answer)
      out = run!(c, "legal_assist.run", %{"task" => "explain", "text" => "Some clause."})
      assert [%{verified: false}] = out.explanation
    end
  end

  describe "limits of a file" do
    defp boot!(pairs) do
      boot = Application.get_env(:ket, :boot, [])
      Application.put_env(:ket, :boot, Keyword.merge(boot, pairs))
      on_exit(fn -> Application.put_env(:ket, :boot, boot) end)
    end

    defp explain(bytes),
      do: %{"task" => "explain", "file" => %{"name" => "f", "data" => Base.encode64(bytes)}}

    test "a PDF or DOCX over its limit is refused, never cut", c do
      boot!(legal_assist_max_pages: 1, legal_assist_docx_max_mb: 1)
      pdf = File.read!(Path.expand("../fixtures/ai/plugins/hello.pdf", __DIR__))
      assert {:error, %{code: :payload_too_large} = e} = call(c, "legal_assist.run", explain(pdf))
      assert e.message =~ "over 1 pages (KET_LEGAL_ASSIST_MAX_PAGES)"

      xml = "<w:p>#{String.duplicate(" ", 2_000_000)}</w:p>"
      {:ok, {_, zip}} = :zip.create(~c"r.docx", [{~c"word/document.xml", xml}], [:memory])
      assert {:error, %{code: :payload_too_large} = e} = call(c, "legal_assist.run", explain(zip))
      assert e.message =~ "KET_LEGAL_ASSIST_DOCX_MAX_MB"

      assert {:ok, _, nil} = FileParser.extract(pdf, 2, 1000)
      assert {:ok, "Hello", :text} = FileParser.extract(pdf, 2, 5)
    end

    test "a file that cannot be read counts for the rate limit", c do
      boot!(legal_assist_per_minute: 1)
      results = for _ <- 1..3, do: call(c, "legal_assist.run", explain("PK broken"))
      assert Enum.any?(results, &match?({:error, %{code: :rate_limited}}, &1))
    end
  end

  test "check answers from the facts when no model does", c do
    assert {:ok, out} =
             call(c, "legal_assist.run", %{"task" => "check", "type" => "ropa", "text" => "x"})

    assert out.status == "low_confidence" and out.cost_micros == 0
    assert [%{message: "the model did not answer" <> _}] = out.errors
    assert Enum.any?(out.findings, &(&1.kind == "missing_legal_basis"))
  end

  describe "agent and MCP actors (22 §17)" do
    setup c do
      model(c, "legal_draft_template")

      %{
        agent: %Actor{
          kind: :agent,
          id: Ket.ID.generate("agr"),
          org_id: c.org.id,
          on_behalf_of: c.admin.id,
          request_id: "r"
        }
      }
    end

    @save %{"task" => "draft", "prompt" => "An NDA", "key" => "acme-nda", "save" => true}

    test "a draft is saved only through a card the member approves", c do
      assert {:error, %{code: :confirmation_required}} =
               call(c, "legal_assist.run", @save, c.agent)

      {:ok, tool, op} = Catalog.fetch("legal_assist.run")
      assert tool["inputSchema"]["properties"]["confirmation_id"]

      ctx = fn mode ->
        %{
          run: %{
            mode: mode,
            id: nil,
            org_id: c.org.id,
            project_id: c.p,
            env_id: c.env.id
          },
          production: true,
          index: %{"legal_assist_run" => op},
          results: %{},
          actor: c.agent,
          next_ref: 1
        }
      end

      input = Map.put(@save, "project_id", c.p)

      assert {:done, %{"ok" => false, "content" => m}} =
               Tools.execute(ctx.(:ask), "legal_assist_run", input)

      assert m =~ "ask mode" and m =~ "save"
      assert prompts() == []

      assert {:pending, %{"proposal_id" => id, "risk" => "write"} = pending} =
               Tools.execute(ctx.(:propose), "legal_assist_run", input)

      assert {:ok, _} = Tools.decide(c.admin, c.org.id, id, :approve, nil)
      assert {%{"ok" => true}, _} = Tools.apply_call(ctx.(:propose), pending)

      assert %{has_draft: true, version: 0} =
               run!(c, "legal_templates.get", %{"id" => "acme-nda"})

      assert [%{actor_kind: "agent"}] =
               Repo.all(from(e in Entry, where: e.op == "legal_templates.create"))
    end

    test "sending, signing, approving and publishing are not theirs to do", c do
      mcp = %{c.agent | kind: :mcp, id: c.admin.id}

      d =
        run!(c, "legal_documents.create", %{"template" => "ket-subprocessors"})

      for actor <- [c.agent, mcp],
          {op, input} <- [
            {"legal_documents.publish", %{"id" => d.id}},
            {"legal_documents.void", %{"id" => d.id, "reason" => "x"}},
            {"subprocessors.publish_notice", %{}},
            {"legal_requests.approve", %{"id" => "lrq_01h455vb4pex5vsknk084sn02q"}},
            {"legal_requests.reject", %{"id" => "lrq_01h455vb4pex5vsknk084sn02q"}}
          ] do
        assert {:error, %{code: code, details: details}} = call(c, op, input, actor)
        assert code == :confirmation_required, "#{op} as #{actor.kind}: #{code}"
        assert details.confirm.op == op
      end

      assert Repo.get!(Document, d.id).published_version == nil
    end

    # holds for the Ops of #426 and #428 too, once they are registered
    test "every legal Op with such a verb is confirmed always or closed to models" do
      verbs = ~w(publish publish_notice send void approve reject)
      signing = ~w(sign countersign)

      for %{toolset: :legal, name: name} = op <- Ops.all(),
          not String.starts_with?(name, "legal_templates."),
          verb = name |> String.split(".") |> List.last() do
        models = op.exposure -- [:rest]
        if verb in verbs, do: assert(models == [] or op.confirm == :always, name)
        if verb in signing, do: assert(models == [], name)
      end
    end
  end

  test "the agent finds the helper by searching", c do
    assert [%{name: name} | _] = Catalog.search(c.admin, "review contract redline", "legal", 5)
    assert name =~ "legal"
    assert function_exported?(Agent, :legal_assist, 5)
  end
end
