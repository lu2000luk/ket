defmodule Ket.OAuthTest.CIMDPlug do
  # serves client metadata documents for the CIMD tests: /good.json names itself, /bad.json another URL
  @moduledoc false
  import Plug.Conn

  def init(opts), do: opts

  def call(conn, _opts) do
    url = "http://127.0.0.1:#{conn.port}#{conn.request_path}"

    doc =
      case conn.request_path do
        "/good.json" ->
          %{
            "client_id" => url,
            "client_name" => "Fixture Editor",
            "redirect_uris" => ["http://127.0.0.1/callback"],
            "logo_uri" => "https://example.com/logo.png"
          }

        "/bad.json" ->
          %{
            "client_id" => "https://elsewhere.example/c.json",
            "client_name" => "X",
            "redirect_uris" => []
          }

        _ ->
          nil
      end

    if doc,
      do: conn |> put_resp_content_type("application/json") |> send_resp(200, Jason.encode!(doc)),
      else: send_resp(conn, 404, "")
  end
end

defmodule Ket.OAuthTest do
  # 07 §4.10: Ket's OAuth 2.1 authorization server (authorize, consent, code, token, refresh rotation, revocation,
  # DCR, CIMD). Shares the key cache and app env: not async.
  use Ket.RepoCase, async: false

  alias Ket.{Authz, Keys, OAuth, Tenancy}
  alias Ket.OAuth.{CIMD, Grant, Scopes}

  @base "http://ket.test"
  @redirect "http://127.0.0.1:53682/callback"

  setup do
    {:ok, org} = Tenancy.create_org(%{slug: "acme", name: "Acme"})
    {:ok, prj} = Tenancy.create_project(%{org_id: org.id, slug: "app", name: "App"})

    {:ok, dev} =
      Tenancy.create_environment(%{
        project_id: prj.id,
        slug: "dev",
        name: "Dev",
        kind: :development
      })

    {:ok, prod} =
      Tenancy.create_environment(%{
        project_id: prj.id,
        slug: "prod",
        name: "Prod",
        kind: :production
      })

    owner = Repo.insert!(%Tenancy.Member{email: "o#{System.unique_integer([:positive])}@b.c"})
    Repo.insert!(%Tenancy.Membership{org_id: org.id, member_id: owner.id, role: "owner"})
    viewer = Repo.insert!(%Tenancy.Member{email: "v#{System.unique_integer([:positive])}@b.c"})
    Repo.insert!(%Tenancy.Membership{org_id: org.id, member_id: viewer.id, role: "viewer"})

    on_exit(fn -> Application.delete_env(:ket, Ket.OAuth) end)
    %{org: org, prj: prj, dev: dev, prod: prod, owner: owner, viewer: viewer}
  end

  defp pkce do
    verifier = :crypto.strong_rand_bytes(32) |> Base.url_encode64(padding: false)
    {verifier, :crypto.hash(:sha256, verifier) |> Base.url_encode64(padding: false)}
  end

  defp params(challenge, extra \\ %{}),
    do:
      Map.merge(
        %{
          "response_type" => "code",
          "client_id" => "ket-cli",
          "redirect_uri" => @redirect,
          "code_challenge" => challenge,
          "code_challenge_method" => "S256",
          "resource" => @base <> "/mcp",
          "scope" => "mcp:connect projects:read flags:read flags:write",
          "state" => "st-1"
        },
        extra
      )

  defp query(url), do: url |> URI.parse() |> Map.fetch!(:query) |> URI.decode_query()

  # authorize → consent → decide → the code
  defp code(c, member, decision \\ %{}, extra \\ %{}) do
    {verifier, challenge} = pkce()
    assert {:ok, request, _client} = OAuth.authorize(params(challenge, extra), @base)

    assert {:ok, url} =
             OAuth.decide(
               request,
               member.id,
               Map.merge(%{"approve" => true, "org_id" => c.org.id}, decision),
               @base
             )

    q = query(url)
    assert q["state"] == "st-1" and q["iss"] == @base
    {q["code"], verifier}
  end

  defp exchange(code, verifier, extra \\ %{}) do
    OAuth.token(
      Map.merge(
        %{
          "grant_type" => "authorization_code",
          "code" => code,
          "code_verifier" => verifier,
          "redirect_uri" => @redirect,
          "client_id" => "ket-cli",
          "resource" => @base <> "/mcp"
        },
        extra
      ),
      nil,
      @base
    )
  end

  defp refresh(token),
    do:
      OAuth.token(
        %{"grant_type" => "refresh_token", "refresh_token" => token, "client_id" => "ket-cli"},
        nil,
        @base
      )

  test "metadata: RFC 9728 resource and RFC 8414 server documents" do
    r = OAuth.resource_metadata(@base)
    assert r["resource"] == "http://ket.test/mcp" and r["authorization_servers"] == [@base]
    assert "mcp:connect" in r["scopes_supported"] and "projects:read" in r["scopes_supported"]
    refute "flags:write" in r["scopes_supported"]

    m = OAuth.server_metadata(@base)
    assert m["issuer"] == @base and m["code_challenge_methods_supported"] == ["S256"]

    assert m["client_id_metadata_document_supported"] and
             m["authorization_response_iss_parameter_supported"]

    assert m["token_endpoint"] == @base <> "/oauth/token"
    assert "flags:write" in m["scopes_supported"]
  end

  test "authorize: a bad client or redirect is shown, other errors go back to the client with iss" do
    {_v, ch} = pkce()

    assert {:error, %{code: :invalid_client}} =
             OAuth.authorize(params(ch, %{"client_id" => "nope"}), @base)

    assert {:error, %{code: :invalid_redirect_uri}} =
             OAuth.authorize(params(ch, %{"redirect_uri" => "https://evil.test/cb"}), @base)

    # RFC 8252: any port on a loopback redirect
    assert {:ok, _, _} =
             OAuth.authorize(
               params(ch, %{"redirect_uri" => "http://127.0.0.1:1/callback"}),
               @base
             )

    refute OAuth.authorize(params(ch, %{"redirect_uri" => "http://127.0.0.1:1/other"}), @base)
           |> elem(0) == :ok

    for {extra, error} <- [
          {%{"code_challenge_method" => "plain"}, "invalid_request"},
          {%{"code_challenge" => "short"}, "invalid_request"},
          {%{"response_type" => "token"}, "unsupported_response_type"},
          {%{"resource" => "http://other.test/mcp"}, "invalid_target"},
          {%{"resource" => nil}, "invalid_target"},
          {%{"scope" => "mcp:connect nope:read"}, "invalid_scope"}
        ] do
      assert {:redirect, url} = OAuth.authorize(params(ch, extra), @base)
      q = query(url)
      assert q["error"] == error and q["state"] == "st-1" and q["iss"] == @base, inspect(extra)
      assert String.starts_with?(url, @redirect)
    end
  end

  test "consent: the client, scopes as sentences, orgs with what the member holds", c do
    {_v, ch} = pkce()
    {:ok, request, _} = OAuth.authorize(params(ch), @base)

    assert {:ok, data} = OAuth.consent(request, c.viewer.id)
    assert data.client.name == "Ket CLI" and data.client.kind == "preregistered"
    assert data.redirect_host == "127.0.0.1"

    assert %{scope: "flags:write", description: "Create and change flags", read: false} in data.scopes

    [org] = data.orgs
    assert org.id == c.org.id and org.allowed
    assert "flags:read" in org.held and "flags:write" not in org.held
    assert [%{environments: envs}] = org.projects
    assert length(envs) == 2

    assert {:error, %{code: :invalid_request}} = OAuth.consent("tampered" <> request, c.viewer.id)
  end

  test "code → tokens: PKCE, single use, audience, scopes the member holds", c do
    {code, verifier} = code(c, c.viewer)
    {bad_code, _} = code(c, c.viewer)
    assert {:error, %{code: :invalid_grant}} = exchange(bad_code, String.duplicate("a", 43))

    assert {:error, %{code: :invalid_grant}} =
             exchange(code, verifier, %{"redirect_uri" => "http://127.0.0.1:9/x"})

    {code, verifier} = code(c, c.viewer)

    assert {:error, %{code: :invalid_target}} =
             exchange(code, verifier, %{"resource" => "http://x/mcp"})

    {code, verifier} = code(c, c.viewer)
    assert {:ok, t} = exchange(code, verifier)
    assert t["token_type"] == "Bearer" and t["expires_in"] == 3600
    assert "ket_mcp_" <> _ = t["access_token"]
    assert "ket_mcr_" <> _ = t["refresh_token"]
    # a viewer does not hold flags:write: not granted
    assert t["scope"] == "mcp:connect projects:read flags:read"

    # 07 §4.10 audience: valid on /mcp only
    assert {:ok, actor} = Keys.authenticate(t["access_token"], "mcp")
    assert actor.kind == :mcp and actor.on_behalf_of == c.viewer.id
    assert actor.scopes == ["mcp:connect", "projects:read", "flags:read"]
    assert Keys.authenticate(t["access_token"], "rest") == :error
    assert Ket.MCP.connect?(actor)

    # a code presented again revokes what it bought
    assert {:error, %{code: :invalid_grant}} = exchange(code, verifier)
    assert Keys.authenticate(t["access_token"], "mcp") == :error
    assert {:error, %{code: :invalid_grant}} = refresh(t["refresh_token"])
  end

  test "a spent code replayed with another redirect_uri does not revoke the grant", c do
    {code, verifier} = code(c, c.viewer)
    assert {:ok, t} = exchange(code, verifier)

    assert {:error, %{code: :invalid_grant}} =
             exchange(code, "x", %{"redirect_uri" => "http://127.0.0.1:9/x"})

    assert {:ok, _} = Keys.authenticate(t["access_token"], "mcp")
  end

  test "refresh rotates; a rotated refresh token presented again revokes the family", c do
    {code, verifier} = code(c, c.owner)
    {:ok, t1} = exchange(code, verifier)
    assert {:ok, t2} = refresh(t1["refresh_token"])
    assert t2["refresh_token"] != t1["refresh_token"] and t2["scope"] == t1["scope"]
    assert {:ok, _} = Keys.authenticate(t2["access_token"], "mcp")

    # fewer scopes may be asked for, never more
    assert {:error, %{code: :invalid_scope}} =
             OAuth.token(
               %{
                 "grant_type" => "refresh_token",
                 "refresh_token" => t2["refresh_token"],
                 "client_id" => "ket-cli",
                 "scope" => "admin:read"
               },
               nil,
               @base
             )

    assert {:error, %{code: :invalid_grant}} = refresh(t1["refresh_token"])
    assert Keys.authenticate(t2["access_token"], "mcp") == :error
    assert {:error, %{code: :invalid_grant}} = refresh(t2["refresh_token"])
    assert Repo.aggregate(from(g in Grant, where: is_nil(g.revoked_at)), :count) == 0
  end

  test "restrictions: one environment, read-only", c do
    {code, verifier} = code(c, c.owner, %{"env_ids" => [c.dev.id], "read_only" => true})
    {:ok, t} = exchange(code, verifier)
    assert t["scope"] == "mcp:connect projects:read flags:read"
    {:ok, actor} = Keys.authenticate(t["access_token"], "mcp")

    at = fn env -> %{org_id: c.org.id, project_id: c.prj.id, env_id: env.id} end
    assert Authz.can?(actor, "flags:read", at.(c.dev))
    refute Authz.can?(actor, "flags:read", at.(c.prod))
    refute Authz.can?(actor, "flags:write", at.(c.dev))
    assert Authz.can?(actor, "projects:read", %{org_id: c.org.id, project_id: nil, env_id: nil})
    assert Ket.MCP.connect?(actor)

    {_v, ch} = pkce()
    {:ok, request, _} = OAuth.authorize(params(ch), @base)

    assert {:error, %{code: :invalid_input}} =
             OAuth.decide(
               request,
               c.owner.id,
               %{"approve" => true, "org_id" => c.org.id, "env_ids" => ["env_x"]},
               @base
             )

    assert {:error, %{code: :invalid_input}} =
             OAuth.decide(request, c.owner.id, %{"approve" => true, "org_id" => "org_x"}, @base)
  end

  test "a declined consent and an org's client allowlist", c do
    {_v, ch} = pkce()
    {:ok, request, _} = OAuth.authorize(params(ch), @base)
    assert {:ok, url} = OAuth.decide(request, c.owner.id, %{"approve" => false}, @base)
    assert %{"error" => "access_denied", "state" => "st-1", "iss" => @base} = query(url)

    {:ok, _} =
      Tenancy.update_org(c.org, %{
        settings: %{"mcp" => %{"allowed_client_hosts" => ["claude.ai"]}}
      })

    assert {:ok, %{orgs: [%{allowed: false}]}} = OAuth.consent(request, c.owner.id)

    assert {:error, %{code: :access_denied}} =
             OAuth.decide(request, c.owner.id, %{"approve" => true, "org_id" => c.org.id}, @base)
  end

  test "revocation (RFC 7009) of an access or a refresh token", c do
    {code, verifier} = code(c, c.owner)
    {:ok, t} = exchange(code, verifier)
    assert :ok = OAuth.revoke(t["access_token"])
    assert Keys.authenticate(t["access_token"], "mcp") == :error
    assert {:ok, t2} = refresh(t["refresh_token"])
    assert :ok = OAuth.revoke(t2["refresh_token"])
    assert Keys.authenticate(t2["access_token"], "mcp") == :error
    assert :ok = OAuth.revoke("ket_mcp_nope")
    assert :ok = OAuth.revoke(nil)
  end

  test "dynamic registration: validation, a public client, a secret client" do
    assert {:error, %{code: :invalid_client_metadata}} =
             OAuth.register(%{"redirect_uris" => [@redirect], "client_name" => "X"})

    assert {:error, %{code: :invalid_redirect_uri}} =
             OAuth.register(%{"redirect_uris" => [@redirect], "application_type" => "web"})

    assert {:error, %{code: :invalid_redirect_uri}} =
             OAuth.register(%{
               "redirect_uris" => ["http://evil.test/cb"],
               "application_type" => "native"
             })

    assert {:error, %{code: :invalid_client_metadata}} =
             OAuth.register(%{
               "redirect_uris" => [@redirect],
               "application_type" => "native",
               "grant_types" => ["password"]
             })

    assert {:ok, pub} =
             OAuth.register(%{
               "redirect_uris" => [@redirect],
               "application_type" => "native",
               "client_name" => "Editor"
             })

    assert "ket-dcr-" <> _ = pub["client_id"]
    refute Map.has_key?(pub, "client_secret")

    assert {:ok, %{kind: :dcr, name: "Editor", host: "127.0.0.1"}} =
             OAuth.client(pub["client_id"])

    assert {:ok, conf} =
             OAuth.register(%{
               "redirect_uris" => ["https://app.example.com/cb"],
               "application_type" => "web",
               "token_endpoint_auth_method" => "client_secret_basic"
             })

    assert is_binary(conf["client_secret"])

    # one host per client: the consent screen and the org allowlist judge it by that host
    assert {:error, %{code: :invalid_redirect_uri}} =
             OAuth.register(%{
               "redirect_uris" => ["https://claude.ai/x", "https://evil.example/cb"],
               "application_type" => "web",
               "client_name" => "Claude"
             })

    assert {:ok, mixed} =
             OAuth.register(%{
               "redirect_uris" => [@redirect, "https://app.example.com/cb"],
               "application_type" => "native",
               "logo_uri" => "javascript:alert(1)",
               "client_uri" => "https://app.example.com",
               "software_id" => %{"x" => 1}
             })

    assert {:ok, %{host: "app.example.com", metadata: meta}} = OAuth.client(mixed["client_id"])
    assert meta == %{"client_uri" => "https://app.example.com"}

    assert {:error, %{code: :invalid_client}} =
             OAuth.token(
               %{"grant_type" => "refresh_token", "refresh_token" => "x"},
               {conf["client_id"], "wrong"},
               @base
             )

    assert {:error, %{code: :invalid_grant}} =
             OAuth.token(
               %{"grant_type" => "refresh_token", "refresh_token" => "x"},
               {conf["client_id"], conf["client_secret"]},
               @base
             )
  end

  test "CIMD: a client_id URL is fetched through the egress guard and cached" do
    bandit =
      start_supervised!(
        {Bandit, plug: Ket.OAuthTest.CIMDPlug, port: 0, ip: :loopback, startup_log: false}
      )

    {:ok, {_, port}} = ThousandIsland.listener_info(bandit)
    good = "http://127.0.0.1:#{port}/good.json"

    # plain http and loopback are refused by default
    refute CIMD.url?(good)

    Application.put_env(:ket, Ket.OAuth, cimd: [allow_http: true])
    assert {:error, %{code: :invalid_client, message: msg}} = OAuth.client(good)
    assert msg =~ "not reachable"

    Application.put_env(:ket, Ket.OAuth, cimd: [allow_http: true, allow_hosts: ["127.0.0.1"]])
    assert {:ok, client} = OAuth.client(good)
    assert client.kind == :cimd and client.name == "Fixture Editor" and client.host == "127.0.0.1"
    assert OAuth.client_view(client).logo_uri == "https://example.com/logo.png"

    {_v, ch} = pkce()
    assert {:ok, _, _} = OAuth.authorize(params(ch, %{"client_id" => good}), @base)

    assert {:error, %{message: bad}} = OAuth.client("http://127.0.0.1:#{port}/bad.json")
    assert bad =~ "client_id is not the URL"
    assert {:error, %{message: gone}} = OAuth.client("http://127.0.0.1:#{port}/missing.json")
    assert gone =~ "404"
  end

  test "connected apps: oauth_grants.list / revoke as Ops", c do
    {code, verifier} = code(c, c.viewer)
    {:ok, t} = exchange(code, verifier)
    viewer = %Ket.Actor{kind: :member, id: c.viewer.id, org_id: c.org.id}
    owner = %Ket.Actor{kind: :member, id: c.owner.id, org_id: c.org.id}

    assert {:ok, %{grants: [g]}} =
             Ket.Ops.run("oauth_grants.list", viewer, %{"org_id" => c.org.id})

    assert g.client.name == "Ket CLI" and g.member_id == c.viewer.id
    assert {:ok, %{grants: []}} = Ket.Ops.run("oauth_grants.list", owner, %{"org_id" => c.org.id})

    assert {:ok, %{grants: [_]}} =
             Ket.Ops.run("oauth_grants.list", owner, %{"org_id" => c.org.id, "all" => true})

    # a viewer is no mcp:admin: `all` shows only their own
    assert {:ok, %{grants: [_]}} =
             Ket.Ops.run("oauth_grants.list", viewer, %{"org_id" => c.org.id, "all" => true})

    assert {:ok, _} =
             Ket.Ops.run("oauth_grants.revoke", owner, %{"org_id" => c.org.id, "id" => g.id})

    assert Keys.authenticate(t["access_token"], "mcp") == :error
    assert {:error, %{code: :invalid_grant}} = refresh(t["refresh_token"])

    assert {:ok, %{grants: []}} =
             Ket.Ops.run("oauth_grants.list", viewer, %{"org_id" => c.org.id})

    assert {:ok, %{confirmation: "standard"}} =
             Ket.Ops.run("mcp_settings.get", owner, %{"org_id" => c.org.id})

    assert {:ok, %{confirmation: "strict", allowed_client_hosts: ["claude.ai"]}} =
             Ket.Ops.run("mcp_settings.update", owner, %{
               "org_id" => c.org.id,
               "confirmation" => "strict",
               "allowed_client_hosts" => ["Claude.ai"]
             })

    assert {:error, %{code: :forbidden}} =
             Ket.Ops.run("mcp_settings.update", viewer, %{
               "org_id" => c.org.id,
               "confirmation" => "standard"
             })
  end

  test "scopes: parse, wildcards, read-only, sentences" do
    assert {:ok, ["mcp:connect", "flags:*"]} = Scopes.parse("flags:* flags:*")
    assert {:ok, s} = Scopes.parse(nil)
    assert s == Scopes.supported()
    assert {:error, ["nope"]} = Scopes.parse("mcp:connect nope")

    assert Scopes.read_only(["flags:write", "flags:read", "pii:read"]) == [
             "mcp:connect",
             "flags:read",
             "pii:read"
           ]

    assert Scopes.covers?(["flags:*"], "flags:deploy")
    assert Scopes.describe("scripts:deploy") == "Deploy scripts"
    assert Scopes.describe("mcp:connect") =~ "Connect"
  end
end
