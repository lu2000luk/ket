defmodule Ket.MCPTest do
  # 07 §4: the MCP protocol layer (Ket.MCP), the tool catalog (Ket.Ops.Catalog), the docs and meta Ops
  use Ket.RepoCase, async: true

  alias Ket.{Docs, Keys, MCP, Tenancy}
  alias Ket.MCP.{Prompts, Session}
  alias Ket.Ops.Catalog

  @meta %{"io.modelcontextprotocol/protocolVersion" => "2026-07-28"}

  setup do
    {:ok, org} = Tenancy.create_org(%{slug: "acme", name: "Acme"})
    {:ok, prj} = Tenancy.create_project(%{org_id: org.id, slug: "app", name: "App"})

    {:ok, env} =
      Tenancy.create_environment(%{
        project_id: prj.id,
        slug: "dev",
        name: "Dev",
        kind: :development
      })

    mem = Repo.insert!(%Tenancy.Member{email: "m#{System.unique_integer([:positive])}@b.c"})
    Repo.insert!(%Tenancy.Membership{org_id: org.id, member_id: mem.id, role: "owner"})

    %{org: org, prj: prj, env: env, mem: mem, actor: pat(org, mem)}
  end

  defp pat(org, mem, extra \\ %{}) do
    {:ok, token, _} =
      Keys.issue(
        Map.merge(
          %{
            kind: :pat,
            org_id: org.id,
            member_id: mem.id,
            name: "p",
            expires_at: DateTime.add(DateTime.utc_now(), 3600)
          },
          extra
        )
      )

    {:ok, actor} = Keys.authenticate(token, "mcp", nil)
    actor
  end

  defp ctx(c, extra),
    do: Map.merge(%{actor: c.actor, era: :modern, version: "2026-07-28"}, extra)

  defp req(method, params),
    do: %{
      "jsonrpc" => "2.0",
      "id" => 1,
      "method" => method,
      "params" => Map.put(params, "_meta", @meta)
    }

  defp result(c, method, params \\ %{}, extra \\ %{}) do
    assert {:reply, %{"result" => r}} = MCP.handle(req(method, params), ctx(c, extra))
    r
  end

  defp error(c, method, params, extra \\ %{}) do
    assert {:reply, %{"error" => e}} = MCP.handle(req(method, params), ctx(c, extra))
    e
  end

  describe "negotiation and headers" do
    test "versions: _meta, header, initialize, none, unknown" do
      assert {:ok, :modern, "2026-07-28"} =
               MCP.negotiate(%{"method" => "tools/list", "params" => %{"_meta" => @meta}}, nil)

      assert {:ok, :legacy, "2025-11-25"} =
               MCP.negotiate(%{"method" => "tools/list"}, "2025-11-25")

      assert {:ok, :legacy, "2025-03-26"} = MCP.negotiate(%{"method" => "tools/list"}, nil)

      assert {:ok, :legacy, "2025-06-18"} =
               MCP.negotiate(
                 %{"method" => "initialize", "params" => %{"protocolVersion" => "2025-06-18"}},
                 nil
               )

      assert {:ok, :legacy, "2025-11-25"} =
               MCP.negotiate(
                 %{"method" => "initialize", "params" => %{"protocolVersion" => "2024-11-05"}},
                 nil
               )

      assert {:error,
              %{"error" => %{"code" => -32_022, "data" => %{"supported" => ["2026-07-28" | _]}}}} =
               MCP.negotiate(%{"id" => 1, "method" => "tools/list"}, "1999-01-01")
    end

    test "2026-07-28 requires Mcp-Method and Mcp-Name matching the body; compat only checks what is sent" do
      call = %{
        "id" => 1,
        "method" => "tools/call",
        "params" => %{"name" => "docs_search", "_meta" => @meta}
      }

      ok = %{method: "tools/call", name: "docs_search", version: "2026-07-28"}
      assert :ok = MCP.check_headers(call, :modern, ok)

      assert :ok =
               MCP.check_headers(call, :modern, %{
                 ok
                 | name: "=?base64?" <> Base.encode64("docs_search") <> "?="
               })

      assert {:error, %{"error" => %{"code" => -32_020}}} =
               MCP.check_headers(call, :modern, %{ok | method: nil})

      assert {:error, %{"error" => %{"code" => -32_020}}} =
               MCP.check_headers(call, :modern, %{ok | name: "other"})

      assert {:error, _} = MCP.check_headers(call, :modern, %{ok | version: "2025-11-25"})
      assert :ok = MCP.check_headers(call, :legacy, %{method: nil, name: nil, version: nil})

      assert {:error, _} =
               MCP.check_headers(call, :legacy, %{method: "tools/list", name: nil, version: nil})
    end

    test "compat session ids are signed per token and expire", c do
      id = Session.issue(c.actor, 1_000)
      assert Session.valid?(id, c.actor, 1_100)
      refute Session.valid?(id, %{c.actor | key_id: "key_other"}, 1_100)
      refute Session.valid?(id, c.actor, 1_000 + 86_401)
      refute Session.valid?("v1.1000.forged", c.actor, 1_100)
    end
  end

  describe "discover, initialize, ping, envelopes" do
    test "server/discover (2026-07-28) is typed, cacheable and names the server", c do
      r = result(c, "server/discover")
      assert r["supportedVersions"] == ["2026-07-28", "2025-11-25", "2025-06-18"]
      assert r["resultType"] == "complete"
      assert %{"name" => "ket"} = r["_meta"]["io.modelcontextprotocol/serverInfo"]

      assert %{"tools" => _, "resources" => _, "prompts" => _, "completions" => _} =
               r["capabilities"]

      assert is_integer(r["ttlMs"])
    end

    test "compat results stay plain: initialize and ping", c do
      legacy = %{era: :legacy, version: "2025-11-25"}

      msg = %{
        "jsonrpc" => "2.0",
        "id" => 1,
        "method" => "initialize",
        "params" => %{"protocolVersion" => "2025-11-25"}
      }

      assert {:reply,
              %{
                "result" =>
                  %{"protocolVersion" => "2025-11-25", "serverInfo" => %{"name" => "ket"}} = r
              }} = MCP.handle(msg, ctx(c, legacy))

      refute Map.has_key?(r, "resultType")

      assert {:reply, %{"result" => %{}}} =
               MCP.handle(%{"jsonrpc" => "2.0", "id" => 2, "method" => "ping"}, ctx(c, legacy))

      assert :accepted =
               MCP.handle(
                 %{"jsonrpc" => "2.0", "method" => "notifications/initialized"},
                 ctx(c, legacy)
               )
    end

    test "unknown methods are -32601", c do
      assert %{"code" => -32_601} = error(c, "sampling/createMessage", %{})
    end
  end

  describe "tools/list" do
    test "core by default; all; named toolsets; read-only; docs profile", c do
      names = fn extra -> for t <- result(c, "tools/list", %{}, extra)["tools"], do: t["name"] end
      core = names.(%{})
      assert "projects_list" in core and "ops_search" in core and "docs_search" in core
      refute "ai_cache_purge" in core

      all = names.(%{toolsets: :all})
      assert length(all) > length(core) and "ai_cache_purge" in all
      docs = names.(%{toolsets: ["docs"]})
      assert ~w(docs_read docs_script_api docs_search docs_sections docs_status) -- docs == []
      assert Enum.all?(docs, &String.starts_with?(&1, "docs_"))

      ro = result(c, "tools/list", %{}, %{toolsets: :all, read_only: true})["tools"]
      assert Enum.all?(ro, & &1["annotations"]["readOnlyHint"])
      refute Enum.any?(ro, &(&1["name"] == "ops_call"))

      assert Enum.sort(names.(%{profile: :docs})) == [
               "docs_read",
               "docs_script_api",
               "docs_search",
               "docs_sections",
               "ops_describe"
             ]
    end

    test "a token sees only the tools its scopes reach", c do
      narrow = pat(c.org, c.mem, %{scopes: ["mcp:connect", "projects:read"]})

      names =
        for t <- result(c, "tools/list", %{}, %{actor: narrow, toolsets: :all})["tools"],
            do: t["name"]

      assert "projects_list" in names and "docs_search" in names
      refute "flags_list" in names
    end

    test "tool definitions: JSON Schema input, loose object output, annotations, deterministic order" do
      tools = Catalog.tools()

      assert tools ==
               Enum.sort_by(tools, &{&1["_meta"]["io.ket/toolset"], &1["_meta"]["io.ket/op"]})

      assert Jason.encode!(tools)

      for t <- tools do
        assert t["inputSchema"]["type"] == "object" and
                 t["inputSchema"]["additionalProperties"] == false,
               t["name"]

        refute "org_id" in t["inputSchema"]["required"], t["name"]

        if o = t["outputSchema"],
          do: assert(o["type"] == "object" and not Map.has_key?(o, "required"))

        assert is_boolean(t["annotations"]["readOnlyHint"])
      end

      {:ok, flags, _} = Catalog.fetch("flags.list")
      assert flags["name"] == "flags_list"
      assert "env_id" in flags["inputSchema"]["required"]

      assert flags["inputSchema"]["properties"]["limit"] == %{
               "type" => "integer",
               "minimum" => 1,
               "maximum" => 200,
               "description" => "page size (default 50)"
             }

      assert flags["annotations"]["readOnlyHint"] and not flags["annotations"]["destructiveHint"]
      assert flags["outputSchema"]["properties"]["next"]["type"] == ["string", "null"]
    end

    test "sensitive inputs never reach a model's schema" do
      for op <- Ket.Ops.all(), :mcp in op.exposure, f <- op.sensitive_inputs do
        {:ok, t, _} = Catalog.fetch(op.name)
        refute Map.has_key?(t["inputSchema"]["properties"], to_string(f)), "#{op.name}.#{f}"
      end
    end
  end

  describe "tools/call" do
    test "runs the Op as the token's actor; org_id defaults from the token", c do
      r = result(c, "tools/call", %{"name" => "projects_list", "arguments" => %{}})
      assert r["isError"] == false
      assert [%{"id" => id}] = r["structuredContent"]["projects"]
      assert id == c.prj.id
      assert [%{"type" => "text", "text" => text}] = r["content"]
      assert Jason.decode!(text) == r["structuredContent"]
    end

    test "Ket.Error is a tool error with code and details; unknown tools are -32602", c do
      r =
        result(c, "tools/call", %{
          "name" => "environments_list",
          "arguments" => %{"project_id" => c.prj.id, "x" => 1}
        })

      assert r["isError"] and r["structuredContent"]["code"] == "invalid_input"
      assert [%{"path" => "/x"}] = r["structuredContent"]["errors"]

      r =
        result(c, "tools/call", %{
          "name" => "projects_get",
          "arguments" => %{"project_id" => "prj_01h455vb4pex5vsknk084sn02q"}
        })

      assert r["structuredContent"]["code"] == "not_found"

      assert %{"code" => -32_602} =
               error(c, "tools/call", %{"name" => "nope_nope", "arguments" => %{}})

      assert %{"code" => -32_602} =
               error(c, "tools/call", %{"name" => "projects_list", "arguments" => [1]})
    end

    test "a permission outside the token's scopes is a step-up; read-only and docs profiles bind calls",
         c do
      narrow = pat(c.org, c.mem, %{scopes: ["mcp:connect", "projects:read"]})
      msg = req("tools/call", %{"name" => "flags_list", "arguments" => %{"env_id" => c.env.id}})

      assert {:step_up, "flags:read", %{"error" => %{"data" => %{"scope" => "flags:read"}}}} =
               MCP.handle(msg, ctx(c, %{actor: narrow}))

      create = %{
        "name" => "flags_create",
        "arguments" => %{
          "project_id" => c.prj.id,
          "key" => "a",
          "name" => "A",
          "value_type" => "boolean"
        }
      }

      assert %{"code" => -32_602} = error(c, "tools/call", create, %{read_only: true})

      assert %{"code" => -32_602} =
               error(c, "tools/call", %{"name" => "projects_list"}, %{profile: :docs})
    end

    test "a PAT on /mcp passes the model confirmation gate (07 §4.10)", c do
      {:ok, prod} =
        Tenancy.create_environment(%{
          project_id: c.prj.id,
          slug: "prod",
          name: "P",
          kind: :production
        })

      r =
        result(
          c,
          "tools/call",
          %{
            "name" => "environments_update",
            "arguments" => %{"env_id" => prod.id, "name" => "Prod"}
          },
          %{toolsets: :all}
        )

      assert r["isError"] and r["structuredContent"]["code"] == "confirmation_required"
    end

    test "a PAT on /mcp is a model in the Ops' own guards too (07 §4.10, OD-70)", c do
      call = fn name, args, extra ->
        result(
          c,
          "tools/call",
          %{"name" => name, "arguments" => args},
          Map.put(extra, :toolsets, :all)
        )
      end

      query = %{
        "env_id" => c.env.id,
        "id" => "con_x",
        "kind_op" => "sql.query",
        "access" => "write"
      }

      for extra <- [%{}, %{read_only: true}] do
        r = call.("connectors_query", query, extra)
        assert r["isError"] and r["structuredContent"]["code"] == "forbidden"
        assert r["structuredContent"]["message"] =~ "read-only"
      end

      r =
        call.(
          "environments_identity_update",
          %{"env_id" => c.env.id, "require_verified_identity" => false},
          %{}
        )

      assert r["isError"] and r["structuredContent"]["code"] == "confirmation_required"

      r =
        call.(
          "incoming_webhooks_create",
          %{"env_id" => c.env.id, "name" => "s", "scheme" => "standard_webhooks"},
          %{}
        )

      refute r["isError"]
      refute Map.has_key?(r["structuredContent"], "secret")
    end

    test "meta-tools: ops_search, ops_describe, ops_call", c do
      r =
        result(c, "tools/call", %{
          "name" => "ops_search",
          "arguments" => %{"query" => "list environments of a project"}
        })

      assert Enum.any?(r["structuredContent"]["results"], &(&1["name"] == "environments_list"))

      r =
        result(c, "tools/call", %{
          "name" => "ops_describe",
          "arguments" => %{"name" => "environments.list"}
        })

      assert %{
               "op" => "environments.list",
               "input_schema" => %{"type" => "object"},
               "risk" => "read"
             } = r["structuredContent"]

      r =
        result(c, "tools/call", %{
          "name" => "ops_call",
          "arguments" => %{"name" => "environments_list", "input" => %{"project_id" => c.prj.id}}
        })

      assert %{"op" => "environments.list", "result" => %{"environments" => [_]}} =
               r["structuredContent"]

      r =
        result(c, "tools/call", %{
          "name" => "ops_call",
          "arguments" => %{"name" => "ops_call", "input" => %{}}
        })

      assert r["structuredContent"]["code"] == "invalid_input"

      narrow = pat(c.org, c.mem, %{scopes: ["mcp:connect"]})

      r =
        result(
          c,
          "tools/call",
          %{"name" => "ops_call", "arguments" => %{"name" => "projects_list"}},
          %{actor: narrow}
        )

      assert r["structuredContent"]["code"] == "forbidden"
    end

    test "public docs (no token): docs tools only", c do
      r =
        result(
          c,
          "tools/call",
          %{"name" => "docs_search", "arguments" => %{"query" => "connectors"}},
          %{actor: nil, profile: :docs}
        )

      assert [_ | _] = r["structuredContent"]["results"]

      assert %{"code" => -32_602} =
               error(
                 c,
                 "tools/call",
                 %{"name" => "ops_describe", "arguments" => %{"name" => "x"}},
                 %{actor: nil, profile: :docs}
               )
    end
  end

  describe "resources and completion" do
    test "list, templates, read (Ops behind them), not found", c do
      uris = for r <- result(c, "resources/list")["resources"], do: r["uri"]
      assert uris == ["ket://projects", "ket://script-types/index.d.ts", "ket://docs/llms.txt"]

      assert Enum.any?(
               result(c, "resources/templates/list")["resourceTemplates"],
               &(&1["uriTemplate"] == "ket://env/{env_id}/flags")
             )

      [p] = result(c, "resources/read", %{"uri" => "ket://projects"})["contents"]

      assert [%{"id" => id, "environments" => [%{"id" => env_id}]}] =
               Jason.decode!(p["text"])["projects"]

      assert {id, env_id} == {c.prj.id, c.env.id}

      [f] = result(c, "resources/read", %{"uri" => "ket://env/#{c.env.id}/flags"})["contents"]
      assert %{"flags" => []} = Jason.decode!(f["text"])

      [d] = result(c, "resources/read", %{"uri" => "ket://docs/guides/connectors.md"})["contents"]
      assert d["mimeType"] == "text/markdown" and d["text"] =~ "Connecting app databases"
      [l] = result(c, "resources/read", %{"uri" => "ket://docs/llms.txt"})["contents"]
      assert l["text"] =~ "admin/connectors.md"

      assert %{"code" => -32_602} = error(c, "resources/read", %{"uri" => "ket://nope"})

      assert %{"code" => -32_602} =
               error(c, "resources/read", %{
                 "uri" => "ket://env/env_01h455vb4pex5vsknk084sn02q/flags"
               })

      assert %{"code" => -32_602} =
               error(c, "resources/read", %{"uri" => "ket://docs/../mix.exs"})

      # malformed escapes are not found, not a crash
      assert %{"code" => -32_602} = error(c, "resources/read", %{"uri" => "ket://docs/%zz"})

      assert %{"code" => -32_602} =
               error(c, "resources/read", %{"uri" => "ket://env/%zz/flags"})
    end

    test "completion of ids and docs paths", c do
      done = fn arg, value ->
        result(c, "completion/complete", %{
          "ref" => %{"type" => "ref/resource", "uri" => "x"},
          "argument" => %{"name" => arg, "value" => value}
        })["completion"]["values"]
      end

      assert done.("env_id", "") == [c.env.id]
      assert done.("project_id", "ap") == [c.prj.id]
      assert "admin/connectors.md" in done.("path", "connect")
      assert done.("other", "") == []
      assert done.("env_id", %{"x" => 1}) == [c.env.id]
    end
  end

  describe "prompts" do
    test "list, get with arguments, validation", c do
      names = for p <- result(c, "prompts/list")["prompts"], do: p["name"]
      assert "investigate_issue" in names and length(names) == 9

      r =
        result(c, "prompts/get", %{
          "name" => "investigate_metric_change",
          "arguments" => %{"env_id" => "env_1", "metric" => "signup"}
        })

      assert [%{"role" => "user", "content" => %{"type" => "text", "text" => text}}] =
               r["messages"]

      assert text =~ "`signup`" and text =~ "the last 7 days"

      assert %{"code" => -32_602} =
               error(c, "prompts/get", %{
                 "name" => "investigate_issue",
                 "arguments" => %{"env_id" => "e"}
               })

      assert %{"code" => -32_602} =
               error(c, "prompts/get", %{
                 "name" => "investigate_issue",
                 "arguments" => %{"env_id" => "e", "issue_id" => "i", "x" => "y"}
               })

      assert %{"code" => -32_602} = error(c, "prompts/get", %{"name" => "nope"})
    end

    test "every tool a prompt names exists" do
      for %{"name" => name} <- Prompts.list(),
          {:ok, %{"messages" => [%{"content" => %{"text" => text}}]}} =
            Prompts.get(name, args(name)),
          [_, tool] <- Regex.scan(~r/`([a-z][a-z0-9]*(?:_[a-z0-9]+)+)`/, text),
          not String.ends_with?(tool, "_id"),
          do: assert({:ok, _, _} = Catalog.fetch(tool), "#{name} names #{tool}")
    end

    defp args(name) do
      [p] = for p <- Prompts.list(), p["name"] == name, do: p
      Map.new(p["arguments"], &{&1["name"], "x"})
    end
  end

  describe "docs" do
    test "search, read, sections, script API" do
      assert [%{path: "admin/connectors.md"} | _] =
               Docs.search("connectors postgres mysql redis", 3)

      assert {:ok, md} = Docs.read("admin/connectors.md", "set-one-up")
      assert md =~ ~r/\A## Set one up/
      refute md =~ "\n## "
      assert {:ok, _} = Docs.read("/docs/admin/connectors")
      # pages moved by the docs site answer on their old paths (30 §6.2)
      assert Docs.read("guides/connectors.md", "set-one-up") == {:ok, md}
      assert {:ok, hosting} = Docs.read("guides/self-hosting/README.md")
      assert {:ok, ^hosting} = Docs.read("docs/guides/self-hosting")
      assert hosting =~ "aliases=guides/self-hosting/README.md"

      assert {:ok, "<!-- ket: aliases=compliance/toms.md -->" <> _} =
               Docs.read("compliance/toms.md")

      assert Docs.moved()["guides/agent.md"] == "admin/agent.md"

      refute Enum.any?(Docs.files(), fn {path, _} ->
               String.starts_with?(path, "guides/self-hosting/")
             end)

      assert {:error, :not_found} = Docs.read("plan/07-ai-agent-and-mcp.md")
      assert {:error, :not_found} = Docs.read("../server/mix.exs")
      assert {:ok, decl} = Docs.script_api("KetEvent")
      assert decl =~ "KetEvent"
      assert {:error, :not_found} = Docs.script_api("NoSuchSymbolAnywhere")
    end
  end

  test "every member role may connect MCP, app keys may not", c do
    assert MCP.connect?(c.actor)
    {:ok, sk, _} = Keys.issue(%{kind: :sk, org_id: c.org.id, env_id: c.env.id, name: "sk"})
    {:ok, sk_actor} = Keys.authenticate(sk, "mcp", nil)
    refute MCP.connect?(sk_actor)
    refute MCP.connect?(pat(c.org, c.mem, %{scopes: ["projects:read"]}))
  end
end
