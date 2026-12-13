defmodule KetWeb.MCPTest do
  # 07 §4.3: POST /mcp through KetWeb.PathDispatch. Shares the key cache, rate-limit table and app env: not async.
  use Ket.RepoCase, async: false

  alias Ket.Ingest.RateLimit
  alias Ket.{Keys, Tenancy}

  @modern "2026-07-28"

  setup do
    :ets.delete_all_objects(RateLimit.table())
    boot = Application.get_env(:ket, :boot, [])

    on_exit(fn ->
      Application.put_env(:ket, :boot, boot)
      Application.delete_env(:ket, KetWeb.MCP)
    end)

    {:ok, org} = Tenancy.create_org(%{slug: "acme", name: "Acme"})
    {:ok, prj} = Tenancy.create_project(%{org_id: org.id, slug: "app", name: "App"})

    {:ok, env} =
      Tenancy.create_environment(%{
        project_id: prj.id,
        slug: "dev",
        name: "D",
        kind: :development
      })

    mem = Repo.insert!(%Tenancy.Member{email: "m#{System.unique_integer([:positive])}@b.c"})
    Repo.insert!(%Tenancy.Membership{org_id: org.id, member_id: mem.id, role: "viewer"})
    exp = DateTime.add(DateTime.utc_now(), 3600)

    {:ok, pat, _} =
      Keys.issue(%{kind: :pat, org_id: org.id, member_id: mem.id, name: "p", expires_at: exp})

    {:ok, rest_only, _} =
      Keys.issue(%{
        kind: :pat,
        org_id: org.id,
        member_id: mem.id,
        name: "r",
        expires_at: exp,
        surfaces: ["rest"]
      })

    {:ok, narrow, _} =
      Keys.issue(%{
        kind: :pat,
        org_id: org.id,
        member_id: mem.id,
        name: "n",
        expires_at: exp,
        scopes: ["mcp:connect", "projects:read"]
      })

    {:ok, sk, _} = Keys.issue(%{kind: :sk, org_id: org.id, env_id: env.id, name: "sk"})
    %{pat: pat, rest_only: rest_only, narrow: narrow, sk: sk, env: env.id, prj: prj.id}
  end

  defp post(body, token, headers \\ [], path \\ "/mcp") do
    conn =
      Plug.Test.conn(:post, path, Jason.encode!(body))
      |> Plug.Conn.put_req_header("content-type", "application/json")

    conn =
      if token,
        do: Plug.Conn.put_req_header(conn, "authorization", "Bearer " <> token),
        else: conn

    headers
    |> Enum.reduce(conn, fn {k, v}, c -> Plug.Conn.put_req_header(c, k, v) end)
    |> KetWeb.PathDispatch.call(KetWeb.PathDispatch.init([]))
  end

  defp modern(method, params \\ %{}) do
    {%{
       "jsonrpc" => "2.0",
       "id" => 1,
       "method" => method,
       "params" =>
         Map.put(params, "_meta", %{"io.modelcontextprotocol/protocolVersion" => @modern})
     }, [{"mcp-method", method}, {"mcp-protocol-version", @modern}]}
  end

  defp json(conn), do: Jason.decode!(conn.resp_body)
  defp header(conn, name), do: conn |> Plug.Conn.get_resp_header(name) |> List.first()

  test "GET and DELETE are 405 Allow: POST", c do
    for m <- [:get, :delete] do
      conn =
        Plug.Test.conn(m, "/mcp")
        |> Plug.Conn.put_req_header("authorization", "Bearer " <> c.pat)
        |> KetWeb.PathDispatch.call(KetWeb.PathDispatch.init([]))

      assert conn.status == 405 and header(conn, "allow") == "POST"
    end
  end

  test "a foreign Origin is 403 unless configured; this host's origin passes", c do
    {body, h} = modern("server/discover")

    assert post(body, c.pat, [{"origin", "https://evil.test"} | h]).status == 403
    assert post(body, c.pat, [{"origin", "http://www.example.com"} | h]).status == 200

    Application.put_env(:ket, KetWeb.MCP, origins: ["https://evil.test"])
    assert post(body, c.pat, [{"origin", "https://evil.test"} | h]).status == 200
  end

  test "401 challenges: no token, a bad one, an sk, a key without the mcp surface", c do
    for token <- [nil, "ket_pat_nope", c.sk, c.rest_only] do
      conn = post(%{"jsonrpc" => "2.0", "id" => 1, "method" => "ping"}, token)
      assert conn.status == 401, inspect(token)

      assert header(conn, "www-authenticate") =~
               ~r/^Bearer resource_metadata=".*\/\.well-known\/oauth-protected-resource\/mcp", scope="mcp:connect projects:read analytics:read [a-z: ]+"$/

      assert %{"error" => %{"code" => -32_001}} = json(conn)
    end
  end

  test "a 2026-07-28 round trip: discover, tools/list, tools/call", c do
    {body, hs} = modern("server/discover")
    conn = post(body, c.pat, hs)
    assert conn.status == 200 and header(conn, "content-type") =~ "application/json"

    assert %{"result" => %{"supportedVersions" => [@modern | _], "resultType" => "complete"}} =
             json(conn)

    assert header(conn, "x-request-id")

    {body, hs} = modern("tools/list")

    assert %{"result" => %{"tools" => [_ | _], "ttlMs" => _, "cacheScope" => "private"}} =
             json(post(body, c.pat, hs))

    {body, hs} =
      modern("tools/call", %{"name" => "projects_get", "arguments" => %{"project_id" => c.prj}})

    conn = post(body, c.pat, hs ++ [{"mcp-name", "projects_get"}])
    assert %{"result" => %{"isError" => false, "structuredContent" => %{"id" => id}}} = json(conn)
    assert id == c.prj
  end

  test "protocol errors are 400: bad version, lying headers, a batch, bad JSON", c do
    {body, _} = modern("tools/list")

    bad =
      put_in(body, ["params", "_meta", "io.modelcontextprotocol/protocolVersion"], "2099-01-01")

    conn = post(bad, c.pat)
    assert conn.status == 400
    assert %{"error" => %{"code" => -32_022}} = json(conn)

    conn = post(body, c.pat, [{"mcp-method", "prompts/list"}])
    assert conn.status == 400
    assert %{"error" => %{"code" => -32_020}} = json(conn)
    conn = post(body, c.pat)
    assert conn.status == 400
    assert %{"error" => %{"code" => -32_020}} = json(conn)

    assert %{status: 400} = conn = post([body], c.pat)
    assert %{"error" => %{"code" => -32_600}} = json(conn)

    conn =
      Plug.Test.conn(:post, "/mcp", "{nope")
      |> Plug.Conn.put_req_header("authorization", "Bearer " <> c.pat)
      |> KetWeb.PathDispatch.call(KetWeb.PathDispatch.init([]))

    assert conn.status == 400
    assert %{"error" => %{"code" => -32_700}} = json(conn)
  end

  test "compat: initialize issues a session id; a foreign one is 404; notifications are 202", c do
    init = %{
      "jsonrpc" => "2.0",
      "id" => 1,
      "method" => "initialize",
      "params" => %{
        "protocolVersion" => "2025-11-25",
        "capabilities" => %{},
        "clientInfo" => %{"name" => "t", "version" => "1"}
      }
    }

    conn = post(init, c.pat)
    assert %{"result" => %{"protocolVersion" => "2025-11-25"}} = json(conn)
    sid = header(conn, "mcp-session-id")
    assert sid =~ ~r/^v1\./

    note = %{"jsonrpc" => "2.0", "method" => "notifications/initialized"}

    assert %{status: 202, resp_body: ""} =
             post(note, c.pat, [{"mcp-session-id", sid}, {"mcp-protocol-version", "2025-11-25"}])

    list = %{"jsonrpc" => "2.0", "id" => 2, "method" => "tools/list"}
    conn = post(list, c.pat, [{"mcp-session-id", sid}, {"mcp-protocol-version", "2025-11-25"}])
    assert %{"result" => %{"tools" => _} = r} = json(conn)
    refute Map.has_key?(r, "ttlMs")

    assert %{status: 404} = post(list, c.narrow, [{"mcp-session-id", sid}])
  end

  test "a tool the token's scopes lack is a 403 insufficient_scope step-up", c do
    {body, hs} =
      modern("tools/call", %{"name" => "flags_list", "arguments" => %{"env_id" => c.env}})

    conn = post(body, c.narrow, hs ++ [{"mcp-name", "flags_list"}])
    assert conn.status == 403
    assert header(conn, "www-authenticate") =~ ~s(error="insufficient_scope", scope="flags:read")
  end

  test "rate limit per token: 429 with retry-after", c do
    Application.put_env(:ket, KetWeb.MCP, rate: {1, 1})
    {body, hs} = modern("tools/list")
    assert %{status: 200} = post(body, c.pat, hs)
    conn = post(body, c.pat, hs)
    assert conn.status == 429 and header(conn, "retry-after")
  end

  test "the docs profile, public docs and docs-only nodes", c do
    {body, hs} = modern("tools/list")
    names = fn conn -> for t <- json(conn)["result"]["tools"], do: t["name"] end

    assert Enum.sort(names.(post(body, c.pat, hs, "/mcp?profile=docs"))) ==
             ~w(docs_read docs_script_api docs_search docs_sections ops_describe)

    assert %{status: 401} = post(body, nil, hs, "/mcp?profile=docs")

    Application.put_env(
      :ket,
      :boot,
      Keyword.merge(Application.get_env(:ket, :boot, []),
        mcp_public_docs: true,
        mcp_profile: :docs_only
      )
    )

    assert Enum.sort(names.(post(body, nil, hs, "/mcp?profile=docs"))) ==
             ~w(docs_read docs_script_api docs_search docs_sections)

    assert Enum.sort(names.(post(body, nil, hs, "/mcp?toolsets=all"))) ==
             ~w(docs_read docs_script_api docs_search docs_sections)

    assert "ops_describe" in names.(post(body, c.pat, hs, "/mcp?toolsets=all"))
    refute "projects_list" in names.(post(body, c.pat, hs, "/mcp?toolsets=all"))
  end
end
