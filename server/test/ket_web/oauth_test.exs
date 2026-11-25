defmodule KetWeb.OAuthTest do
  # 07 §4.10: the OAuth server's HTTP surface through KetWeb.PathDispatch (metadata, authorize → consent → decision,
  # token, register, revoke, CORS) and the token audience on /mcp vs /api/v1. Shares the key cache: not async.
  use Ket.RepoCase, async: false

  alias Ket.{Accounts, Tenancy}
  alias Ket.Ingest.RateLimit

  @pw "correct horse battery staple"
  @base "http://www.example.com"
  @redirect "http://127.0.0.1:53682/callback"

  setup do
    :ets.delete_all_objects(RateLimit.table())
    {:ok, org} = Tenancy.create_org(%{slug: "acme", name: "Acme"})

    m =
      Repo.insert!(%Tenancy.Member{
        email: "o#{System.unique_integer([:positive])}@example.com",
        name: "O",
        password_hash: Argon2.hash_pwd_salt(@pw)
      })

    Repo.insert!(%Tenancy.Membership{org_id: org.id, member_id: m.id, role: "owner"})
    {:ok, token, _session, _} = Accounts.login(m.email, @pw, %{ip: nil, user_agent: nil})
    %{org: org, cookie: "ket_session=" <> token, csrf: Accounts.csrf_token(token)}
  end

  defp dispatch(conn), do: KetWeb.PathDispatch.call(conn, KetWeb.PathDispatch.init([]))

  defp get(path, headers \\ []), do: Plug.Test.conn(:get, path) |> headers(headers) |> dispatch()

  defp post(path, body, type, headers \\ []) do
    raw = if type == "application/json", do: Jason.encode!(body), else: URI.encode_query(body)

    Plug.Test.conn(:post, path, raw)
    |> Plug.Conn.put_req_header("content-type", type)
    |> headers(headers)
    |> dispatch()
  end

  defp headers(conn, hs),
    do: Enum.reduce(hs, conn, fn {k, v}, c -> Plug.Conn.put_req_header(c, k, v) end)

  defp json(conn), do: Jason.decode!(conn.resp_body)
  defp header(conn, h), do: conn |> Plug.Conn.get_resp_header(h) |> List.first()

  test "metadata documents and CORS" do
    for path <- [
          "/.well-known/oauth-protected-resource/mcp",
          "/.well-known/oauth-protected-resource"
        ] do
      conn = get(path)
      assert conn.status == 200 and header(conn, "access-control-allow-origin") == "*"

      assert %{"resource" => "http://www.example.com/mcp", "authorization_servers" => [@base]} =
               json(conn)
    end

    for path <- ["/.well-known/oauth-authorization-server", "/.well-known/openid-configuration"] do
      assert %{
               "issuer" => @base,
               "registration_endpoint" => "http://www.example.com/oauth/register"
             } = json(get(path))
    end

    pre = Plug.Test.conn(:options, "/oauth/token") |> dispatch()
    assert pre.status == 204 and header(pre, "access-control-allow-methods") =~ "POST"
    assert get("/.well-known/nope").status == 404
  end

  test "register → authorize → consent → decision → token → /mcp; revoke", c do
    reg =
      post(
        "/oauth/register",
        %{"redirect_uris" => [@redirect], "application_type" => "native", "client_name" => "E2E"},
        "application/json"
      )

    assert reg.status == 201 and header(reg, "cache-control") == "no-store"
    client_id = json(reg)["client_id"]

    verifier = :crypto.strong_rand_bytes(32) |> Base.url_encode64(padding: false)
    challenge = :crypto.hash(:sha256, verifier) |> Base.url_encode64(padding: false)

    q =
      URI.encode_query(%{
        "response_type" => "code",
        "client_id" => client_id,
        "redirect_uri" => @redirect,
        "code_challenge" => challenge,
        "code_challenge_method" => "S256",
        "resource" => @base <> "/mcp",
        "state" => "abc"
      })

    auth = get("/oauth/authorize?" <> q)
    assert auth.status == 302
    consent = URI.parse(header(auth, "location"))
    assert consent.path == "/oauth/consent"
    request = URI.decode_query(consent.query)["request"]

    assert get("/oauth/authorize/request?" <> URI.encode_query(%{request: request})).status == 401

    info =
      get("/oauth/authorize/request?" <> URI.encode_query(%{request: request}), [
        {"cookie", c.cookie}
      ])

    assert info.status == 200

    assert %{"client" => %{"name" => "E2E", "kind" => "dcr"}, "orgs" => [%{"id" => org_id}]} =
             json(info)

    decision = %{"request" => request, "approve" => true, "org_id" => org_id}

    assert post("/oauth/authorize/decision", decision, "application/json", [{"cookie", c.cookie}]).status ==
             403

    d =
      post("/oauth/authorize/decision", decision, "application/json", [
        {"cookie", c.cookie},
        {"x-ket-csrf", c.csrf}
      ])

    assert d.status == 200
    back = URI.parse(json(d)["redirect_to"])
    assert "#{back.scheme}://#{back.host}:#{back.port}#{back.path}" == @redirect
    cb = URI.decode_query(back.query)
    assert cb["state"] == "abc" and cb["iss"] == @base

    form = %{
      "grant_type" => "authorization_code",
      "code" => cb["code"],
      "code_verifier" => verifier,
      "redirect_uri" => @redirect,
      "client_id" => client_id
    }

    t = post("/oauth/token", form, "application/x-www-form-urlencoded")
    assert t.status == 200 and header(t, "cache-control") == "no-store"
    %{"refresh_token" => refresh} = json(t)

    again = post("/oauth/token", form, "application/x-www-form-urlencoded")
    assert again.status == 400 and json(again)["error"] == "invalid_grant"

    # the code reuse revoked that grant: start a fresh one for the audience checks
    assert post(
             "/oauth/token",
             %{
               "grant_type" => "refresh_token",
               "refresh_token" => refresh,
               "client_id" => client_id
             },
             "application/x-www-form-urlencoded"
           ).status == 400

    {access, refresh} = fresh(c, client_id)
    mcp = %{"jsonrpc" => "2.0", "id" => 1, "method" => "ping"}
    ok = post("/mcp", mcp, "application/json", [{"authorization", "Bearer " <> access}])
    assert ok.status == 200

    # audience: an MCP access token is no API key
    assert get("/api/v1/orgs/#{c.org.id}/keys", [{"authorization", "Bearer " <> access}]).status ==
             401

    assert post("/oauth/revoke", %{"token" => refresh}, "application/x-www-form-urlencoded").status ==
             200

    assert post("/mcp", mcp, "application/json", [{"authorization", "Bearer " <> access}]).status ==
             401

    bad = post("/oauth/token", %{"grant_type" => "password"}, "application/x-www-form-urlencoded")
    assert bad.status == 400 and json(bad)["error"] == "unsupported_grant_type"
    assert get("/oauth/authorize?client_id=nope").status == 401
  end

  defp fresh(c, client_id) do
    verifier = :crypto.strong_rand_bytes(32) |> Base.url_encode64(padding: false)
    challenge = :crypto.hash(:sha256, verifier) |> Base.url_encode64(padding: false)

    {:ok, request, _} =
      Ket.OAuth.authorize(
        %{
          "response_type" => "code",
          "client_id" => client_id,
          "redirect_uri" => @redirect,
          "code_challenge" => challenge,
          "code_challenge_method" => "S256",
          "resource" => @base <> "/mcp"
        },
        @base
      )

    [%{id: member}] = Repo.all(Tenancy.Member)

    {:ok, url} =
      Ket.OAuth.decide(request, member, %{"approve" => true, "org_id" => c.org.id}, @base)

    code = URI.decode_query(URI.parse(url).query)["code"]

    {:ok, t} =
      Ket.OAuth.token(
        %{
          "grant_type" => "authorization_code",
          "code" => code,
          "code_verifier" => verifier,
          "redirect_uri" => @redirect,
          "client_id" => client_id
        },
        nil,
        @base
      )

    {t["access_token"], t["refresh_token"]}
  end

  test "registration is rate limited per IP" do
    body = %{"redirect_uris" => [@redirect], "application_type" => "native"}
    codes = for _ <- 1..11, do: post("/oauth/register", body, "application/json").status
    assert Enum.take(codes, 10) |> Enum.all?(&(&1 == 201))
    assert List.last(codes) == 429
  end
end
