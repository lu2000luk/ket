defmodule Ket.AI.GuardrailsPromptsTest do
  # PII detectors (04 §12.3), guardrail validation and checks (§14), managed prompts and their Ops (§15.1).
  use Ket.RepoCase, async: false

  alias Ket.{Actor, Ops, Tenancy}
  alias Ket.AI.{Guardrails, Prompts, Snapshot, Text}
  alias Ket.AI.Redact.PII, as: Redact
  alias Ket.Tenancy.{Member, Membership}

  setup do
    {:ok, org} = Tenancy.create_org(%{slug: "acme", name: "Acme"})
    {:ok, p} = Tenancy.create_project(%{org_id: org.id, slug: "app", name: "App"})

    {:ok, env} =
      Tenancy.create_environment(%{project_id: p.id, slug: "prod", name: "P", kind: :production})

    {:ok, stg} =
      Tenancy.create_environment(%{project_id: p.id, slug: "stg", name: "S", kind: :staging})

    mem = Repo.insert!(%Member{email: "o#{System.unique_integer([:positive])}@b.c"})
    Repo.insert!(%Membership{org_id: org.id, member_id: mem.id, role: "admin"})
    actor = %Actor{kind: :member, id: mem.id, org_id: org.id, request_id: "req-1"}
    %{org: org, p: p, env: env, stg: stg, actor: actor}
  end

  defp run(c, op, params), do: Ops.run(op, c.actor, params)
  defp all, do: %{detectors: Redact.detectors(), custom: []}

  describe "Redact" do
    test "built-in detectors and their validity checks" do
      hits = fn text -> Redact.scan(text, all()) |> Enum.map(&elem(&1, 0)) |> Enum.uniq() end

      assert "email" in hits.("write to jane.doe+x@example.co.uk now")
      assert "card" in hits.("card 4111 1111 1111 1111 exp")
      refute "card" in hits.("card 4111 1111 1111 1112 exp")
      assert "iban" in hits.("IBAN GB82 WEST 1234 5698 7654 32")
      refute "iban" in hits.("IBAN GB00 WEST 1234 5698 7654 32")
      assert "ssn" in hits.("ssn 123-45-6789")
      refute "ssn" in hits.("ssn 666-45-6789")
      assert "phone" in hits.("call +1 (415) 555-0100 today")
      refute "phone" in hits.("call 555-0100")
      assert "ip" in hits.("from 192.168.10.4 and 2001:db8::1")
      refute "ip" in hits.("version 1.2.3")
      assert "secret" in hits.("key sk-abcdefghijklmnopqrstuvwxyz123456")
      assert "secret" in hits.("token AKIAABCDEFGHIJKLMNOP")
      assert hits.("nothing to see") == []
    end

    test "placeholders are stable per value, numbered per kind, and rehydrate" do
      {:ok, custom} = Redact.compile_custom(["ACME-\\d{4}"])
      c = %{detectors: Redact.detectors(), custom: custom}

      {a, s} =
        Redact.redact("mail a@b.io and c@d.io, again a@b.io, order ACME-1234", c, Redact.new())

      assert a == "mail [EMAIL_1] and [EMAIL_2], again [EMAIL_1], order [REDACTED_1]"
      {b, s} = Redact.redact("reply to c@d.io", c, s)
      assert b == "reply to [EMAIL_2]"
      card = "4111 1111 1111 1111"
      {d, s} = Redact.redact("pay with #{card}", c, s)
      assert d == "pay with [CARD_1]"

      assert Redact.rehydrate("[EMAIL_2] paid with [CARD_1] ([X_9])", s.back) ==
               "c@d.io paid with #{card} ([X_9])"

      assert {:error, _} = Redact.compile_custom(["("])
      assert {:error, _} = Redact.compile_custom([String.duplicate("a", 513)])
    end

    test "built-in detectors stay linear on hostile runs (quadratic before: minutes, past the test timeout)" do
      assert Redact.scan(String.duplicate("a", 400_000) <> "@", all()) == []
      assert Redact.scan(String.duplicate("eyJ-", 100_000), all()) == []
      # a local part over 64 bytes is no longer matched from its middle
      assert [{"email", "jane@example.com"}] = Redact.scan("mail jane@example.com", all())
    end

    test "custom patterns fail closed: over 1 MB or past the match limit counts as a hit" do
      {:ok, deny} = Redact.compile_custom(["forbidden"])
      c = %{detectors: [], custom: deny}
      big = String.duplicate("x", 1_048_576) <> "forbidden"
      assert Redact.any?(big, c)
      assert {"[REDACTED_1]", _} = Redact.redact(big, c, Redact.new())
      refute Redact.any?("harmless", c)

      {:ok, nested} = Redact.compile_custom(["^(a+)+$"])
      hostile = String.duplicate("a", 40) <> "c"
      assert Redact.any?(hostile, %{detectors: [], custom: nested})
      assert [{"custom", ^hostile}] = Redact.scan(hostile, %{detectors: [], custom: nested})
    end
  end

  describe "Text" do
    test "caller text under structural key names is checked; media and signed thinking are not" do
      body = %{
        "messages" => [
          %{
            "role" => "user",
            "content" => [
              %{
                "type" => "document",
                "source" => %{
                  "type" => "text",
                  "media_type" => "text/plain",
                  "data" => "doc a@b.io"
                }
              },
              %{
                "type" => "image",
                "source" => %{"type" => "base64", "media_type" => "image/png", "data" => "QUJD"}
              },
              %{
                "type" => "tool_use",
                "id" => "tu_1",
                "name" => "lookup",
                "input" => %{"name" => "hidden x@y.io", "id" => "inner"}
              }
            ]
          },
          %{
            "role" => "assistant",
            "content" => [%{"type" => "thinking", "thinking" => "t c@d.io", "signature" => "sig"}]
          }
        ]
      }

      strings = Text.request_strings(:an_msg, body)
      assert "doc a@b.io" in strings and "hidden x@y.io" in strings and "inner" in strings

      refute "QUJD" in strings or "t c@d.io" in strings or "tu_1" in strings or
               "lookup" in strings

      c = %{detectors: ["email"], custom: []}
      {out, _} = Text.map_request(:an_msg, body, Redact.new(), &Redact.redact(&1, c, &2))
      assert get_in(out, ["messages", Access.at(1)]) == get_in(body, ["messages", Access.at(1)])
    end
  end

  describe "guardrails" do
    test "validation of check, stage, action and config", c do
      bad = [
        %{"stage" => "post", "check_kind" => "max_input_tokens", "config" => %{"max" => 5}},
        %{"stage" => "pre", "check_kind" => "json_schema", "config" => %{"schema" => %{}}},
        %{"check_kind" => "max_input_tokens", "config" => %{"max" => 5}, "action" => "redact"},
        %{"check_kind" => "regex_deny", "config" => %{"patterns" => ["("]}},
        %{"check_kind" => "regex_deny", "config" => %{}},
        %{"check_kind" => "pii", "config" => %{"detectors" => ["dna"]}},
        %{"check_kind" => "pii", "action" => "route:x", "stage" => "post"},
        %{"check_kind" => "max_cost_micros", "config" => %{"max" => 5}},
        %{"check_kind" => "pii", "applies_to" => %{"aliases" => ["x"]}},
        %{
          "stage" => "post",
          "check_kind" => "json_schema",
          "config" => %{"schema" => %{"oops" => 1}}
        }
      ]

      for b <- bad do
        params =
          Map.merge(
            %{
              "env_id" => c.env.id,
              "name" => "g",
              "stage" => "pre",
              "check_kind" => "pii",
              "action" => "block"
            },
            b
          )

        assert {:error, %{code: :invalid_input}} = run(c, "ai_guardrails.create", params),
               inspect(b)
      end
    end

    test "CRUD, reorder and the snapshot", c do
      mk = fn name, extra ->
        {:ok, g} =
          run(
            c,
            "ai_guardrails.create",
            Map.merge(
              %{
                "env_id" => c.env.id,
                "name" => name,
                "stage" => "pre",
                "check_kind" => "pii",
                "action" => "flag"
              },
              extra
            )
          )

        g
      end

      a = mk.("a", %{})

      b =
        mk.("b", %{
          "check_kind" => "max_input_tokens",
          "config" => %{"max" => 10},
          "action" => "block"
        })

      first =
        mk.("first", %{
          "position" => 0,
          "check_kind" => "regex_deny",
          "config" => %{"patterns" => ["x"]}
        })

      assert {:ok, %{guardrails: gs}} = run(c, "ai_guardrails.list", %{"env_id" => c.env.id})
      assert Enum.map(gs, & &1.name) == ["first", "a", "b"]
      assert Enum.map(gs, & &1.position) == [0, 1, 2]
      assert Enum.map(Snapshot.get(c.env.id).guardrails, & &1.id) == [first.id, a.id, b.id]

      assert {:ok, %{enabled: false}} =
               run(c, "ai_guardrails.update", %{
                 "env_id" => c.env.id,
                 "id" => a.id,
                 "enabled" => false
               })

      assert Enum.map(Snapshot.get(c.env.id).guardrails, & &1.id) == [first.id, b.id]

      assert {:error, %{code: :invalid_input}} =
               run(c, "ai_guardrails.update", %{
                 "env_id" => c.env.id,
                 "id" => b.id,
                 "action" => "redact"
               })

      assert {:error, %{code: :invalid_input}} =
               run(c, "ai_guardrails.reorder", %{"env_id" => c.env.id, "ids" => [a.id, b.id]})

      assert {:ok, %{guardrails: r}} =
               run(c, "ai_guardrails.reorder", %{
                 "env_id" => c.env.id,
                 "ids" => [b.id, a.id, first.id]
               })

      assert Enum.map(r, & &1.id) == [b.id, a.id, first.id]
      assert {:ok, _} = run(c, "ai_guardrails.delete", %{"env_id" => c.env.id, "id" => b.id})
      assert {:ok, %{guardrails: gs}} = run(c, "ai_guardrails.list", %{"env_id" => c.env.id})
      assert Enum.map(gs, &{&1.name, &1.position}) == [{"a", 0}, {"first", 1}]

      # another environment's guardrail is not found here
      assert {:error, %{code: :not_found}} =
               run(c, "ai_guardrails.get", %{"env_id" => c.stg.id, "id" => a.id})
    end

    test "pre checks: block, redact, flag, route and the cost estimate" do
      g = fn check, cfg, action ->
        {:ok, c} =
          Guardrails.compile(%Ket.AI.Guardrail{
            id: "grd_1",
            stage: :pre,
            check_kind: check,
            config: cfg,
            action: action,
            applies_to: %{}
          })

        c
      end

      body = %{"model" => "m", "messages" => [%{"role" => "user", "content" => "I am a@b.io"}]}
      req = %{format: :oa_chat, body: body, est_input_tokens: 100}

      assert {:error, %{code: :guardrail_blocked, details: %{guardrail_id: "grd_1"}}} =
               Guardrails.pre([g.("pii", %{}, "block")], req)

      assert {:ok, %{changed: true, body: b, back: %{"[EMAIL_1]" => "a@b.io"}}} =
               Guardrails.pre([g.("pii", %{"detectors" => ["email"]}, "redact")], req)

      assert get_in(b, ["messages", Access.at(0), "content"]) == "I am [EMAIL_1]"

      assert {:ok, %{flags: ["grd_1"], changed: false}} =
               Guardrails.pre([g.("pii", %{}, "flag")], req)

      assert {:ok, %{route: "cheap"}} =
               Guardrails.pre([g.("max_input_tokens", %{"max" => 50}, "route:cheap")], req)

      assert {:ok, %{route: nil, flags: []}} =
               Guardrails.pre([g.("max_input_tokens", %{"max" => 500}, "route:cheap")], req)

      cost = %{
        "max" => 1000,
        "input_micros_per_mtok" => 1_000_000,
        "output_micros_per_mtok" => 4_000_000
      }

      # 100 input tokens * $1/M + 1024 default output * $4/M = 4196 micros > 1000
      assert {:error, _} = Guardrails.pre([g.("max_cost_micros", cost, "block")], req)

      small = put_in(req.body["max_tokens"], 100)
      assert {:ok, _} = Guardrails.pre([g.("max_cost_micros", cost, "block")], small)

      # a non-object (Gemini, decoded lazily) body does not crash the cost estimate
      assert {:ok, _} =
               Guardrails.pre([g.("max_cost_micros", %{cost | "max" => 10_000_000}, "block")], %{
                 req
                 | format: :gm_gen,
                   body: ["x"]
               })

      # the role and model strings are not content
      assert {:ok, %{flags: []}} =
               Guardrails.pre([g.("regex_deny", %{"patterns" => ["^user$|^m$"]}, "flag")], req)

      assert {:ok, %{flags: ["grd_1"]}} =
               Guardrails.pre(
                 [g.("regex_deny", %{"patterns" => ["A@B"], "case_insensitive" => true}, "flag")],
                 req
               )
    end

    test "applies_to by model and key" do
      {:ok, g} =
        Guardrails.compile(%Ket.AI.Guardrail{
          id: "grd_1",
          stage: :pre,
          check_kind: "pii",
          config: %{},
          action: "flag",
          applies_to: %{"models" => ["a"], "keys" => ["key_1"]}
        })

      assert [_] = Guardrails.applicable([g], :pre, ["a", "x"], "key_1")
      assert [] = Guardrails.applicable([g], :pre, ["b"], "key_1")
      assert [] = Guardrails.applicable([g], :pre, ["a"], "key_2")
      assert [] = Guardrails.applicable([g], :post, ["a"], "key_1")
    end

    test "post checks on bodies and stream text" do
      {:ok, schema} =
        Guardrails.compile(%Ket.AI.Guardrail{
          id: "grd_s",
          stage: :post,
          check_kind: "json_schema",
          config: %{"schema" => %{"type" => "object", "required" => ["ok"]}},
          action: "block",
          applies_to: %{},
          stream_mode: :buffered
        })

      reply = fn text ->
        JSON.encode!(%{
          "choices" => [%{"message" => %{"role" => "assistant", "content" => text}}]
        })
      end

      assert {:ok, body, []} = Guardrails.post([schema], :oa_chat, reply.(~s({"ok": true})), %{})
      assert body == reply.(~s({"ok": true}))

      assert {:error, %{code: :guardrail_blocked}, ["grd_s"]} =
               Guardrails.post([schema], :oa_chat, reply.("nope"), %{})

      assert {:ok, out, []} =
               Guardrails.post([], :oa_chat, reply.("hi [EMAIL_1]"), %{"[EMAIL_1]" => "a@b.io"})

      assert JSON.decode!(out)["choices"] |> hd() |> get_in(["message", "content"]) == "hi a@b.io"

      assert {:error, _, _} = Guardrails.post_text([schema], "not json")
      assert {:ok, []} = Guardrails.post_text([schema], ~s({"ok":1}))
      assert {:ok, ["grd_s"]} = Guardrails.post_text([%{schema | stream_mode: :flag}], "not json")
    end
  end

  describe "prompts" do
    @template [
      %{"role" => "system", "content" => "You help {{company}} customers."},
      %{"role" => "user", "content" => "Ticket: {{ticket.title}} ({{priority}})"}
    ]
    @schema %{
      "type" => "object",
      "properties" => %{
        "company" => %{"type" => "string"},
        "ticket" => %{"type" => "object"},
        "priority" => %{"type" => "integer", "default" => 3}
      },
      "required" => ["ticket"]
    }

    test "create, versions, warnings, labels, rollback and render", c do
      assert {:ok, %{prompt: p, version: v1}} =
               run(c, "ai_prompts.create", %{
                 "project_id" => c.p.id,
                 "slug" => "support",
                 "template" => @template,
                 "variables_schema" => @schema,
                 "model" => "oai/gpt",
                 "params" => %{"temperature" => 0.1, "max_tokens" => 99, "stop" => "END"},
                 "cache_breakpoints" => [0]
               })

      assert v1.number == 1
      assert [w] = v1.warnings
      assert w =~ "company is inside the cached prefix"

      assert {:error, %{code: :conflict}} =
               run(c, "ai_prompts.create", %{"project_id" => c.p.id, "slug" => "support"})

      assert {:error, %{code: :invalid_input}} =
               run(c, "ai_prompts.create_version", %{
                 "project_id" => c.p.id,
                 "prompt" => "support",
                 "template" => [%{"role" => "robot", "content" => "x"}],
                 "model" => "m"
               })

      assert {:error, %{code: :invalid_input}} =
               run(c, "ai_prompts.create_version", %{
                 "project_id" => c.p.id,
                 "prompt" => p.id,
                 "template" => @template,
                 "model" => "m",
                 "params" => %{"messages" => []}
               })

      assert {:ok, v2} =
               run(c, "ai_prompts.create_version", %{
                 "project_id" => c.p.id,
                 "prompt" => p.id,
                 "template" => [%{"role" => "user", "content" => "v2 {{ticket.title}}"}],
                 "variables_schema" => @schema,
                 "model" => "oai/gpt2"
               })

      assert v2.number == 2 and v2.warnings == []

      assert {:error, %{code: :not_found}} =
               run(c, "ai_prompts.render", %{"env_id" => c.env.id, "prompt" => "support"})

      assert {:ok, %{version: 1}} =
               run(c, "ai_prompts.set_label", %{
                 "env_id" => c.env.id,
                 "prompt" => "support",
                 "label" => "production",
                 "version" => 1
               })

      assert %{{"support", "production"} => %{number: 1}} = Snapshot.get(c.env.id).prompts
      assert Snapshot.get(c.stg.id).prompts == %{}

      vars = %{"company" => "Acme", "ticket" => %{"title" => "Broken"}}

      assert {:ok, r} =
               run(c, "ai_prompts.render", %{
                 "env_id" => c.env.id,
                 "prompt" => "support",
                 "variables" => vars,
                 "format" => "an_msg",
                 "messages" => [%{"role" => "assistant", "content" => "ok"}]
               })

      assert r.messages == [
               %{"role" => "system", "content" => "You help Acme customers."},
               %{"role" => "user", "content" => "Ticket: Broken (3)"}
             ]

      assert r.body["model"] == "oai/gpt"
      assert r.body["max_tokens"] == 99
      assert r.body["stop_sequences"] == ["END"]

      assert [%{"type" => "text", "text" => "You help Acme customers.", "cache_control" => _}] =
               r.body["system"]

      assert [%{"role" => "user"}, %{"role" => "assistant", "content" => "ok"}] =
               r.body["messages"]

      assert {:error, %{code: :invalid_input, message: msg}} =
               run(c, "ai_prompts.render", %{
                 "env_id" => c.env.id,
                 "prompt" => "support",
                 "variables" => %{}
               })

      assert msg =~ "ticket"

      assert {:ok, %{version: 2, previous_version_id: prev}} =
               run(c, "ai_prompts.set_label", %{
                 "env_id" => c.env.id,
                 "prompt" => "support",
                 "label" => "production"
               })

      assert prev == v1.id

      assert {:ok, %{version: 1}} =
               run(c, "ai_prompts.rollback_label", %{
                 "env_id" => c.env.id,
                 "prompt" => "support",
                 "label" => "production"
               })

      assert %{{"support", "production"} => %{number: 1}} = Snapshot.get(c.env.id).prompts

      assert {:ok,
              %{
                prompt: %{latest_version: 2, labels: [%{label: "production", version: 1}]},
                version: %{number: 2}
              }} =
               run(c, "ai_prompts.get", %{"project_id" => c.p.id, "prompt" => "support"})

      assert {:ok, %{versions: [%{number: 2}, %{number: 1}]}} =
               run(c, "ai_prompts.list_versions", %{"project_id" => c.p.id, "prompt" => "support"})

      assert {:ok, %{prompts: [%{slug: "support"}]}} =
               run(c, "ai_prompts.list", %{"project_id" => c.p.id})

      assert {:ok, _} =
               run(c, "ai_prompts.delete", %{"project_id" => c.p.id, "prompt" => "support"})

      assert Snapshot.get(c.env.id).prompts == %{}
      assert {:ok, %{prompts: []}} = run(c, "ai_prompts.list", %{"project_id" => c.p.id})

      assert {:ok, %{prompt: _}} =
               run(c, "ai_prompts.create", %{"project_id" => c.p.id, "slug" => "support"})
    end

    test "basic prompts: content versions, render, snapshot type and conversion both ways", c do
      assert {:ok, %{prompt: %{type: "basic"} = p, version: %{content: "Be brief.", model: nil}}} =
               run(c, "ai_prompts.create", %{
                 "project_id" => c.p.id,
                 "slug" => "tone",
                 "type" => "basic",
                 "content" => "Be brief."
               })

      assert {:error, %{code: :invalid_input}} =
               run(c, "ai_prompts.create_version", %{
                 "project_id" => c.p.id,
                 "prompt" => "tone",
                 "template" => @template,
                 "model" => "m"
               })

      assert {:error, %{code: :invalid_input}} =
               run(c, "ai_prompts.create_version", %{"project_id" => c.p.id, "prompt" => "tone"})

      assert {:ok, %{number: 2, content: "Be very brief."}} =
               run(c, "ai_prompts.create_version", %{
                 "project_id" => c.p.id,
                 "prompt" => "tone",
                 "content" => "Be very brief."
               })

      assert {:ok, _} =
               run(c, "ai_prompts.set_label", %{
                 "env_id" => c.env.id,
                 "prompt" => "tone",
                 "label" => "production"
               })

      assert %{{"tone", "production"} => %{prompt_type: "basic", number: 2}} =
               Snapshot.get(c.env.id).prompts

      assert {:ok, %{type: "basic", content: "Be very brief.", body: nil, model: nil}} =
               run(c, "ai_prompts.render", %{"env_id" => c.env.id, "prompt" => "tone"})

      # a managed prompt rejects content
      assert {:ok, _} =
               run(c, "ai_prompts.create", %{
                 "project_id" => c.p.id,
                 "slug" => "support",
                 "template" => @template,
                 "variables_schema" => @schema,
                 "model" => "oai/gpt",
                 "params" => %{"temperature" => 0.1}
               })

      assert {:error, %{code: :invalid_input}} =
               run(c, "ai_prompts.create_version", %{
                 "project_id" => c.p.id,
                 "prompt" => "support",
                 "content" => "x"
               })

      # managed → basic: the system messages become the text, the rest is reported
      assert {:ok, %{type: "basic", latest_version: 2, warnings: [w]}} =
               run(c, "ai_prompts.update", %{
                 "project_id" => c.p.id,
                 "prompt" => "support",
                 "type" => "basic"
               })

      assert w =~ "basic copy of version 1" and w =~ "model" and w =~ "non-system messages"

      assert {:ok, %{version: %{content: "You help {{company}} customers.", model: nil}}} =
               run(c, "ai_prompts.get", %{"project_id" => c.p.id, "prompt" => "support"})

      # basic → managed needs a model; labels stay and are reported
      assert {:error, %{code: :invalid_input}} =
               run(c, "ai_prompts.update", %{
                 "project_id" => c.p.id,
                 "prompt" => p.id,
                 "type" => "managed"
               })

      assert {:ok, %{prompt: %{type: "basic"}}} =
               run(c, "ai_prompts.get", %{"project_id" => c.p.id, "prompt" => "tone"})

      assert {:ok, %{type: "managed", latest_version: 3, warnings: [_, labels]}} =
               run(c, "ai_prompts.update", %{
                 "project_id" => c.p.id,
                 "prompt" => "tone",
                 "type" => "managed",
                 "model" => "oai/gpt"
               })

      assert labels =~ "labels still point at the basic versions"

      assert {:ok,
              %{version: %{template: [%{"role" => "system", "content" => "Be very brief."}]}}} =
               run(c, "ai_prompts.get", %{"project_id" => c.p.id, "prompt" => "tone"})

      assert %{{"tone", "production"} => %{prompt_type: "managed", model: nil}} =
               Snapshot.get(c.env.id).prompts
    end

    test "the AI request templating setting: project value, env override, snapshot", c do
      assert {:ok, %{project: "off", env: nil, effective: "off"}} =
               run(c, "ai_prompts.get_templating", %{"project_id" => c.p.id, "env_id" => c.env.id})

      assert {:ok, %{project: "on", effective: "on"}} =
               run(c, "ai_prompts.set_templating", %{"project_id" => c.p.id, "mode" => "on"})

      assert Snapshot.get(c.env.id).templating == "on"

      assert {:ok, %{env: "reject", effective: "reject"}} =
               run(c, "ai_prompts.set_templating", %{
                 "project_id" => c.p.id,
                 "env_id" => c.env.id,
                 "mode" => "reject"
               })

      assert Snapshot.get(c.env.id).templating == "reject"
      assert Snapshot.get(c.stg.id).templating == "on"

      assert {:ok, %{env: nil, effective: "on"}} =
               run(c, "ai_prompts.set_templating", %{
                 "project_id" => c.p.id,
                 "env_id" => c.env.id,
                 "mode" => nil
               })

      assert {:error, _} =
               run(c, "ai_prompts.set_templating", %{"project_id" => c.p.id, "mode" => "maybe"})
    end

    test "render to every format" do
      v = %Ket.AI.PromptVersion{
        id: "pmv_1",
        template: [
          %{"role" => "system", "content" => "S {{x}}"},
          %{"role" => "user", "content" => "U {{x}}"},
          %{"role" => "assistant", "content" => "A"}
        ],
        variables_schema: %{},
        model: "m",
        params: %{"temperature" => 0.5, "max_tokens" => 7, "top_p" => 0.9},
        cache_breakpoints: [1]
      }

      req = %{"ket_prompt_variables" => %{"x" => 1}, "stream" => true}

      assert {:ok, oa} =
               Prompts.render(
                 v,
                 :oa_chat,
                 Map.put(req, "messages", [%{"role" => "user", "content" => "more"}]),
                 :openai
               )

      assert oa["temperature"] == 0.5 and oa["stream"] == true and oa["model"] == "m"
      assert Enum.map(oa["messages"], & &1["content"]) == ["S 1", "U 1", "A", "more"]
      refute Map.has_key?(oa, "ket_prompt_variables")

      assert {:ok, orr} = Prompts.render(v, :oa_chat, req, :openrouter)

      assert [%{"cache_control" => %{"type" => "ephemeral"}}] =
               Enum.at(orr["messages"], 1)["content"]

      assert {:ok, rs} = Prompts.render(v, :oa_resp, Map.put(req, "input", "next"), :openai)
      assert rs["max_output_tokens"] == 7
      assert List.last(rs["input"]) == %{"role" => "user", "content" => "next"}

      assert {:ok, gm} =
               Prompts.render(v, :gm_gen, %{"ket_prompt_variables" => %{"x" => "y"}}, :google)

      assert gm["systemInstruction"] == %{"parts" => [%{"text" => "S y"}]}
      assert [%{"role" => "user"}, %{"role" => "model"}] = gm["contents"]

      assert gm["generationConfig"] == %{
               "temperature" => 0.5,
               "maxOutputTokens" => 7,
               "topP" => 0.9
             }

      assert {:error, %{code: :invalid_input}} = Prompts.render(v, :oa_chat, %{}, nil)
      assert Prompts.parse_ref("ket/prompt:a@staging") == {:ok, "a", "staging"}
      assert Prompts.parse_ref("ket/prompt:a") == {:ok, "a", "production"}
      assert Prompts.parse_ref("oai/gpt") == :no
    end
  end
end
