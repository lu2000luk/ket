defmodule Ket.Accounts.SSOTest do
  # 08 §9.3 (#126): OIDC SSO against an in-process fake IdP (state, nonce, PKCE, full ID token validation), JIT,
  # verified domains, enforced SSO and its break-glass owners. Swaps the SSO HTTP module and shares the login
  # limiter: not async.
  use Ket.RepoCase, async: false

  alias Ket.Accounts.{Limiter, OIDC, SSO}
  alias Ket.{FakeIdP, Tenancy}
  alias Ket.Tenancy.{Member, Membership}

  @pw "correct horse battery"

  setup do
    Limiter.reset()
    start_supervised!(FakeIdP)
    Application.put_env(:ket, Ket.Accounts.SSO, http: FakeIdP)
    on_exit(fn -> Application.delete_env(:ket, Ket.Accounts.SSO) end)

    {:ok, org} = Tenancy.create_org(%{slug: "acme", name: "Acme"})
    {:ok, other} = Tenancy.create_org(%{slug: "other", name: "Other"})

    {:ok, conn} =
      SSO.create(org.id, %{
        name: "Fake",
        issuer: FakeIdP.issuer(),
        client_id: "ket-client",
        client_secret: "s3cret",
        role_map: %{"ket-admins" => "admin"}
      })

    %{org: org, other: other, sso: conn}
  end

  defp req(method, path, body \\ nil, headers \\ []) do
    conn =
      if body,
        do:
          Plug.Test.conn(method, path, Jason.encode!(body))
          |> Plug.Conn.put_req_header("content-type", "application/json"),
        else: Plug.Test.conn(method, path)

    conn = Enum.reduce(headers, conn, fn {k, v}, c -> Plug.Conn.put_req_header(c, k, v) end)
    KetWeb.PathDispatch.call(conn, KetWeb.PathDispatch.init([]))
  end

  defp location(conn), do: conn |> Plug.Conn.get_resp_header("location") |> hd()

  # the browser: start at Ket, sign in at the IdP, come back with the code
  defp sign_in(claims, opts \\ []) do
    start = req(:get, "/api/v1/session/sso/acme?next=" <> Keyword.get(opts, :next, "/acme"))
    assert start.status == 302, start.resp_body
    sealed = start.resp_cookies["ket_sso"].value
    {code, q} = FakeIdP.authorize(location(start), claims)
    state = Keyword.get(opts, :state, q["state"])
    cookie = Keyword.get(opts, :cookie, sealed)

    req(:get, "/oauth/oidc/callback?" <> URI.encode_query(%{code: code, state: state}), nil, [
      {"cookie", "ket_sso=" <> cookie}
    ])
  end

  defp claims(email, extra \\ %{}),
    do:
      Map.merge(
        %{"email" => email, "email_verified" => true, "name" => "Ada", "sub" => "u-" <> email},
        extra
      )

  defp sso_error(conn) do
    assert conn.status == 302

    location(conn)
    |> URI.parse()
    |> Map.fetch!(:query)
    |> URI.decode_query()
    |> Map.get("sso_error")
  end

  describe "sign-in" do
    test "redirects with state, nonce and S256 PKCE, then signs a JIT member in", c do
      start = req(:get, "/api/v1/session/sso/acme?next=/acme/settings")
      q = location(start) |> URI.parse() |> Map.fetch!(:query) |> URI.decode_query()

      assert q["response_type"] == "code" and q["code_challenge_method"] == "S256"
      assert q["client_id"] == "ket-client" and q["scope"] == "openid email profile"

      assert byte_size(q["state"]) >= 32 and byte_size(q["nonce"]) >= 32 and
               q["code_challenge"] != nil

      assert q["redirect_uri"] =~ ~r{/oauth/oidc/callback$}
      cookie = start.resp_cookies["ket_sso"]

      assert cookie.http_only and cookie.same_site == "Lax" and
               cookie.path == "/oauth/oidc/callback"

      done =
        sign_in(claims("ada@acme.com", %{"groups" => ["ket-admins"]}), next: "/acme/settings")

      assert done.status == 302 and location(done) == "/acme/settings"
      token = done.resp_cookies["ket_session"].value

      me = req(:get, "/api/v1/me", nil, [{"cookie", "ket_session=" <> token}])
      assert me.status == 200
      body = Jason.decode!(me.resp_body)
      assert body["session"]["auth_method"] == "sso"
      assert [%{"slug" => "acme", "role" => "admin"}] = body["orgs"]

      m = Repo.get_by!(Member, email: "ada@acme.com")
      assert m.password_hash == nil
      assert Repo.get(SSO.Connection, c.sso.id).last_login_at != nil
    end

    test "a wrong state, a missing cookie or a replayed code fail without a session" do
      assert sso_error(sign_in(claims("a@acme.com"), state: "forged")) == "sso_failed"
      assert sso_error(sign_in(claims("a@acme.com"), cookie: "garbage")) == "sso_failed"

      start = req(:get, "/api/v1/session/sso/acme")
      sealed = start.resp_cookies["ket_sso"].value
      {code, q} = FakeIdP.authorize(location(start), claims("b@acme.com"))
      path = "/oauth/oidc/callback?" <> URI.encode_query(%{code: code, state: q["state"]})
      first = req(:get, path, nil, [{"cookie", "ket_sso=" <> sealed}])
      assert first.resp_cookies["ket_session"]
      # the IdP refuses a code twice
      again = req(:get, path, nil, [{"cookie", "ket_sso=" <> sealed}])
      assert sso_error(again) == "sso_failed"
      refute again.resp_cookies["ket_session"]
    end

    test "the ID token is checked: nonce, audience, issuer, expiry, algorithm" do
      for {k, v} <- [
            nonce: "other",
            aud: "someone-else",
            iss: "https://evil.test",
            exp: System.os_time(:second) - 3600,
            alg: "none",
            kid: "unknown"
          ] do
        FakeIdP.put(k, v)
        assert sso_error(sign_in(claims("c@acme.com"))) == "sso_failed", "#{k} passed"
        Agent.update(FakeIdP, &Map.put(&1, :overrides, %{}))
      end

      refute Repo.get_by(Member, email: "c@acme.com")
    end

    test "unverified emails, disallowed domains and JIT off are refused", c do
      assert sso_error(sign_in(claims("d@acme.com", %{"email_verified" => false}))) ==
               "sso_email_unverified"

      {:ok, _} = SSO.update(c.org.id, c.sso.id, %{allowed_domains: ["acme.com"]})
      assert sso_error(sign_in(claims("d@gmail.com"))) == "sso_domain_not_allowed"

      {:ok, _} = SSO.update(c.org.id, c.sso.id, %{jit_enabled: false})
      assert sso_error(sign_in(claims("e@acme.com"))) == "sso_no_account"
    end

    test "a member of another org joins only once the email domain is verified here", c do
      m = Repo.insert!(%Member{email: "f@acme.com", name: "F"})
      Repo.insert!(%Membership{org_id: c.other.id, member_id: m.id, role: "member"})

      assert sso_error(sign_in(claims("f@acme.com"))) == "sso_no_account"

      {:ok, d} = SSO.add_domain(c.org.id, "Acme.com")

      Application.put_env(:ket, Ket.Accounts.SSO,
        http: FakeIdP,
        dns: fn "acme.com" -> [SSO.txt_record(d)] end
      )

      {:ok, d} = SSO.verify_domain(c.org.id, d.id)
      assert d.verified_at

      done = sign_in(claims("f@acme.com"))
      assert location(done) == "/acme"
      assert %{role: "member"} = Tenancy.membership(c.org.id, m.id)
    end
  end

  describe "enforced SSO" do
    setup c do
      m =
        Repo.insert!(%Member{
          email: "g@acme.com",
          name: "G",
          password_hash: Argon2.hash_pwd_salt(@pw)
        })

      Repo.insert!(%Membership{org_id: c.org.id, member_id: m.id, role: "admin"})

      o =
        Repo.insert!(%Member{
          email: "owner@acme.com",
          name: "O",
          password_hash: Argon2.hash_pwd_salt(@pw)
        })

      Repo.insert!(%Membership{org_id: c.org.id, member_id: o.id, role: "owner"})
      %{member: m, owner: o}
    end

    test "refuses password sign-in and password sessions; owners pass, audited", c do
      login = req(:post, "/api/v1/session", %{email: "g@acme.com", password: @pw})
      assert login.status == 200
      token = login.resp_cookies["ket_session"].value
      path = "/api/v1/orgs/#{c.org.id}/security"
      assert req(:get, path, nil, [{"cookie", "ket_session=" <> token}]).status == 200

      {:ok, _} = SSO.update(c.org.id, c.sso.id, %{enforced: true})

      refused = req(:post, "/api/v1/session", %{email: "g@acme.com", password: @pw})
      assert refused.status == 403

      assert %{"code" => "sso_required", "details" => %{"org_slug" => "acme"}} =
               Jason.decode!(refused.resp_body)

      # the session from before enforcement is refused in the org from its next call
      gated = req(:get, path, nil, [{"cookie", "ket_session=" <> token}])
      assert gated.status == 403 and Jason.decode!(gated.resp_body)["code"] == "sso_required"

      owner = req(:post, "/api/v1/session", %{email: "owner@acme.com", password: @pw})
      assert owner.status == 200

      assert Repo.exists?(
               from(e in Ket.Audit.Entry,
                 where: e.op == "auth.sso_bypass" and e.resource_id == ^c.owner.id
               )
             )

      # SSO sign-in still works for the member
      assert location(sign_in(claims("g@acme.com"))) == "/acme"
    end
  end

  describe "session scope" do
    setup c do
      m = Repo.insert!(%Member{email: "h@acme.com", name: "H"})
      Repo.insert!(%Membership{org_id: c.org.id, member_id: m.id, role: "owner"})
      Repo.insert!(%Membership{org_id: c.other.id, member_id: m.id, role: "admin"})
      %{member: m}
    end

    test "an SSO session counts only in the org whose connection signed it in", c do
      {:ok, b} =
        SSO.create(c.other.id, %{
          name: "B",
          issuer: FakeIdP.issuer(),
          client_id: "b-client",
          client_secret: "b"
        })

      {:ok, _} = SSO.update(c.other.id, b.id, %{enforced: true})
      token = sign_in(claims("h@acme.com")).resp_cookies["ket_session"].value
      h = [{"cookie", "ket_session=" <> token}]
      assert req(:get, "/api/v1/orgs/#{c.org.id}/security", nil, h).status == 200

      gated = req(:get, "/api/v1/orgs/#{c.other.id}/security", nil, h)
      assert gated.status == 403 and Jason.decode!(gated.resp_body)["code"] == "sso_required"

      # another org's IdP is not this org's second factor either
      {:ok, _} = SSO.update(c.other.id, b.id, %{enforced: false})

      c.other
      |> Ecto.Changeset.change(settings: %{"security" => %{"require_2fa" => true}})
      |> Repo.update!()

      gated = req(:get, "/api/v1/orgs/#{c.other.id}/security", nil, h)
      assert Jason.decode!(gated.resp_body)["code"] == "two_factor_required"
    end

    test "an owner with 2FA does not sign in through a connection that skips email verification",
         c do
      Repo.update_all(from(m in Member, where: m.id == ^c.member.id), set: [totp_secret: "x"])
      assert location(sign_in(claims("h@acme.com"))) == "/acme"

      {:ok, _} = SSO.update(c.org.id, c.sso.id, %{require_email_verified: false})
      assert sso_error(sign_in(claims("h@acme.com"))) == "sso_email_unverified"
    end

    test "next must stay on this site" do
      for next <- ~w(/%09/evil.example /%5C/evil.example /%0A/evil.example //evil.example),
          do: assert(location(sign_in(claims("h@acme.com"), next: next)) == "/", next)
    end
  end

  describe "discovery" do
    test "finds the org's SSO from a verified email domain only", c do
      {:ok, d} = SSO.add_domain(c.org.id, "acme.com")
      assert req(:post, "/api/v1/session/sso/discover", %{email: "x@acme.com"}).status == 404

      Application.put_env(:ket, Ket.Accounts.SSO,
        http: FakeIdP,
        dns: fn _ -> ["v=spf1", SSO.txt_record(d)] end
      )

      {:ok, _} = SSO.verify_domain(c.org.id, d.id)

      found = req(:post, "/api/v1/session/sso/discover", %{email: "X@ACME.com"})
      assert found.status == 200
      assert %{"org_slug" => "acme", "connection" => "Fake"} = Jason.decode!(found.resp_body)
      assert {:error, %Ket.Error{}} = SSO.add_domain(c.other.id, "acme.com")
      assert "sso" in Jason.decode!(req(:get, "/api/v1/instance").resp_body)["auth_methods"]
    end

    test "a removed TXT record unverifies the domain on the next check", c do
      {:ok, d} = SSO.add_domain(c.org.id, "acme.com")

      Application.put_env(:ket, Ket.Accounts.SSO,
        http: FakeIdP,
        dns: fn _ -> [SSO.txt_record(d)] end
      )

      assert {:ok, %{verified_at: %DateTime{}}} = SSO.verify_domain(c.org.id, d.id)
      Application.put_env(:ket, Ket.Accounts.SSO, http: FakeIdP, dns: fn _ -> [] end)

      assert {:ok, %{verified_at: nil, checked_at: %DateTime{}}} =
               SSO.verify_domain(c.org.id, d.id)

      assert {:error, %{code: :invalid_input}} = SSO.add_domain(c.org.id, "not a domain")
    end
  end

  describe "ID token validation" do
    setup do
      rsa = :public_key.generate_key({:rsa, 2048, 65_537})
      {:RSAPrivateKey, _, n, e, _, _, _, _, _, _, _} = rsa

      jwk = %{
        "kty" => "RSA",
        "kid" => "r1",
        "n" => b64(:binary.encode_unsigned(n)),
        "e" => b64(:binary.encode_unsigned(e))
      }

      now = System.os_time(:second)

      base = %{
        "iss" => "https://i",
        "aud" => "cid",
        "sub" => "s",
        "iat" => now,
        "exp" => now + 60,
        "nonce" => "n1"
      }

      %{rsa: rsa, jwk: jwk, base: base, expect: %{issuer: "https://i", client_id: "cid"}}
    end

    defp b64(bin), do: Base.url_encode64(bin, padding: false)

    test "RS256 passes; each broken claim fails", c do
      ok = FakeIdP.sign(c.base, c.rsa, "RS256", "r1")
      assert {:ok, %{"sub" => "s"}} = OIDC.validate(ok, [c.jwk], c.expect, "n1")
      assert {:error, "id_token: nonce mismatch"} = OIDC.validate(ok, [c.jwk], c.expect, "n2")

      bad = [
        %{"iss" => "https://x"},
        %{"aud" => "other"},
        %{"aud" => ["cid", "other"]},
        %{"exp" => System.os_time(:second) - 120},
        %{"iat" => System.os_time(:second) + 3600},
        %{"iat" => System.os_time(:second) - 3600},
        %{"nbf" => System.os_time(:second) + 3600}
      ]

      for b <- bad do
        jwt = FakeIdP.sign(Map.merge(c.base, b), c.rsa, "RS256", "r1")
        assert {:error, _} = OIDC.validate(jwt, [c.jwk], c.expect, "n1"), "#{inspect(b)} passed"
      end

      # several audiences need azp = the client
      multi =
        FakeIdP.sign(
          Map.merge(c.base, %{"aud" => ["cid", "x"], "azp" => "cid"}),
          c.rsa,
          "RS256",
          "r1"
        )

      assert {:ok, _} = OIDC.validate(multi, [c.jwk], c.expect, "n1")

      [h, p, s] = String.split(ok, ".")
      tampered = h <> "." <> b64(Jason.encode!(Map.put(c.base, "sub", "admin"))) <> "." <> s

      assert {:error, "id_token: bad signature"} =
               OIDC.validate(tampered, [c.jwk], c.expect, "n1")

      _ = p

      assert {:error, _} =
               OIDC.validate(FakeIdP.sign(c.base, c.rsa, "none", "r1"), [c.jwk], c.expect, "n1")

      hs = h |> Base.url_decode64!(padding: false) |> Jason.decode!() |> Map.put("alg", "HS256")

      assert {:error, _} =
               OIDC.validate(
                 b64(Jason.encode!(hs)) <> "." <> p <> "." <> s,
                 [c.jwk],
                 c.expect,
                 "n1"
               )

      assert {:error, _} =
               OIDC.validate(
                 FakeIdP.sign(c.base, c.rsa, "RS256", "other"),
                 [c.jwk],
                 c.expect,
                 "n1"
               )
    end

    test "ES256 with a P-256 key passes", c do
      {:ECPrivateKey, _, _priv, _params, <<4, x::binary-32, y::binary-32>>, _} =
        ec = :public_key.generate_key({:namedCurve, :secp256r1})

      jwk = %{"kty" => "EC", "crv" => "P-256", "kid" => "e1", "x" => b64(x), "y" => b64(y)}
      input = b64(Jason.encode!(%{alg: "ES256", kid: "e1"})) <> "." <> b64(Jason.encode!(c.base))

      {:"ECDSA-Sig-Value", r, s} =
        :public_key.der_decode(:"ECDSA-Sig-Value", :public_key.sign(input, :sha256, ec))

      sig = <<r::256, s::256>>
      assert {:ok, _} = OIDC.validate(input <> "." <> b64(sig), [jwk], c.expect, "n1")
    end
  end
end
