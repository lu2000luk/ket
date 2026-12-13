defmodule KetWeb.SessionTest do
  # 01 §4.4, 08 §2.6/§2.8: dashboard sign-in through KetWeb.PathDispatch. Shares the login limiter table: not async.
  use Ket.RepoCase, async: false

  alias Ket.Accounts
  alias Ket.Accounts.{Limiter, Session}
  alias Ket.Tenancy
  alias Ket.Tenancy.{Member, Membership, Org, ProjectGrant}

  @pw "correct horse battery"

  setup do
    Limiter.reset()
    {:ok, org} = Tenancy.create_org(%{slug: "acme", name: "Acme"})
    {:ok, app} = Tenancy.create_project(%{org_id: org.id, slug: "app", name: "App"})
    {:ok, web} = Tenancy.create_project(%{org_id: org.id, slug: "web", name: "Web"})

    {:ok, prod} =
      Tenancy.create_environment(%{
        project_id: app.id,
        slug: "production",
        name: "Production",
        kind: :production
      })

    m =
      Repo.insert!(%Member{
        email: "Dev@Example.com",
        name: "Dev",
        password_hash: Argon2.hash_pwd_salt(@pw)
      })

    Repo.insert!(%Membership{org_id: org.id, member_id: m.id, role: "member"})
    Repo.insert!(%ProjectGrant{project_id: app.id, member_id: m.id, role: "developer"})
    %{org: org, app: app, web: web, prod: prod, member: m}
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

  defp body(conn), do: Jason.decode!(conn.resp_body)

  defp login(email \\ "dev@example.com", pw \\ @pw) do
    conn = req(:post, "/api/v1/session", %{email: email, password: pw})
    assert conn.status == 200, conn.resp_body
    token = conn.resp_cookies["ket_session"].value

    %{
      token: token,
      cookie: {"cookie", "ket_session=" <> token},
      csrf: body(conn)["csrf_token"],
      me: body(conn)
    }
  end

  test "the session cookie runs Ops on /api/v1; writes need the CSRF header", c do
    s = login()
    path = "/api/v1/projects/#{c.app.id}/scripts"

    conn = req(:get, path, nil, [s.cookie])
    assert conn.status == 200, conn.resp_body
    assert %{"scripts" => []} = body(conn)

    script = %{slug: "hello", name: "Hello"}
    assert %{status: 403} = conn = req(:post, path, script, [s.cookie])
    assert body(conn)["code"] == "forbidden"

    conn = req(:post, path, script, [s.cookie, {"x-ket-csrf", s.csrf}])
    assert conn.status == 200, conn.resp_body
    assert %{"slug" => "hello", "origin" => "dashboard"} = body(conn)

    assert %{status: 401} = req(:get, path, nil, [{"cookie", "ket_session=garbage"}])
    # no grant on `web`: refused (forbidden or hidden)
    assert req(:get, "/api/v1/projects/#{c.web.id}/scripts", nil, [s.cookie]).status in [403, 404]
  end

  test "instance is public and reports setup state" do
    b = body(req(:get, "/api/v1/instance"))
    assert b["auth_methods"] == ["password"]
    assert b["setup_required"] == false
    assert is_binary(b["version"])
  end

  test "instance names the docs site only when one is reachable (30 §14.6)" do
    boot = Application.get_env(:ket, :boot, [])
    on_exit(fn -> Application.put_env(:ket, :boot, boot) end)
    bare = Keyword.drop(boot, [:docs_upstream, :docs_public_url])

    Application.put_env(:ket, :boot, bare)
    assert body(req(:get, "/api/v1/instance"))["docs_url"] == nil

    Application.put_env(
      :ket,
      :boot,
      Keyword.put(bare, :docs_public_url, "https://docs.example.com/")
    )

    assert body(req(:get, "/api/v1/instance"))["docs_url"] == "https://docs.example.com/"

    Application.put_env(
      :ket,
      :boot,
      Keyword.merge(bare,
        docs_upstream: "http://ket-docs:3000",
        public_url: "https://ket.example.com"
      )
    )

    assert body(req(:get, "/api/v1/instance"))["docs_url"] == "https://ket.example.com/docs/"
  end

  test "login sets a secure http-only cookie and answers /me with the member's tree", c do
    conn = req(:post, "/api/v1/session", %{email: "dev@example.com", password: @pw})
    assert conn.status == 200
    cookie = conn.resp_cookies["ket_session"]
    assert cookie.http_only and cookie.secure and cookie.same_site == "Lax"
    assert ["no-store"] = Plug.Conn.get_resp_header(conn, "cache-control")

    %{"member" => member, "orgs" => [org], "csrf_token" => csrf} = body(conn)
    assert member["id"] == c.member.id
    assert is_binary(csrf)
    assert org["slug"] == "acme" and org["role"] == "member"
    # an org `member` sees only granted projects
    assert [%{"slug" => "app", "role" => "developer", "environments" => [env]} = prj] =
             org["projects"]

    assert env["slug"] == "production" and env["kind"] == "production"
    assert "flags:write" in prj["permissions"]
    refute "secrets:write" in prj["permissions"]
    refute "flags:write" in org["permissions"]
    refute "pii:read" in prj["permissions"]

    # the row stores only the hash
    [s] = Repo.all(Session)
    refute s.token_hash == cookie.value
  end

  test "an http:// public URL drops Secure so plain-HTTP installs keep the session" do
    boot = Application.get_env(:ket, :boot, [])
    on_exit(fn -> Application.put_env(:ket, :boot, boot) end)
    Application.put_env(:ket, :boot, Keyword.put(boot, :public_url, "http://10.0.0.5:8080"))
    conn = req(:post, "/api/v1/session", %{email: "dev@example.com", password: @pw})
    refute conn.resp_cookies["ket_session"].secure
    Application.put_env(:ket, :boot, Keyword.put(boot, :public_url, "https://ket.example.com"))
    conn = req(:post, "/api/v1/session", %{email: "dev@example.com", password: @pw})
    assert conn.resp_cookies["ket_session"].secure
  end

  test "org owners see every project", c do
    Repo.update_all(from(m in Membership, where: m.member_id == ^c.member.id),
      set: [role: "owner"]
    )

    %{me: me} = login()
    assert ["app", "web"] = Enum.map(hd(me["orgs"])["projects"], & &1["slug"])

    # specials that Ops check on top of their own permission are listed too (the SQL page gates on pii:read)
    assert "pii:read" in hd(hd(me["orgs"])["projects"])["permissions"]
  end

  test "wrong password, unknown email, disabled member and bad bodies are refused alike", c do
    for {email, pw} <- [{"dev@example.com", "nope"}, {"who@example.com", @pw}] do
      conn = req(:post, "/api/v1/session", %{email: email, password: pw})
      assert conn.status == 401
      assert body(conn)["code"] == "invalid_credentials"
    end

    Repo.update_all(from(m in Member, where: m.id == ^c.member.id),
      set: [disabled_at: DateTime.utc_now()]
    )

    assert req(:post, "/api/v1/session", %{email: "dev@example.com", password: @pw}).status == 401

    form =
      Plug.Test.conn(:post, "/api/v1/session", "email=a&password=b")
      |> Plug.Conn.put_req_header("content-type", "application/x-www-form-urlencoded")
      |> KetWeb.PathDispatch.call(KetWeb.PathDispatch.init([]))

    assert form.status == 400
  end

  test "a member with a TOTP secret cannot sign in until 2FA exists", c do
    Repo.update_all(from(m in Member, where: m.id == ^c.member.id),
      set: [totp_secret: <<1, 2, 3>>]
    )

    conn = req(:post, "/api/v1/session", %{email: "dev@example.com", password: @pw})
    assert conn.status == 401 and body(conn)["code"] == "totp_required"
  end

  test "repeated failures are rate limited" do
    for _ <- 1..10, do: req(:post, "/api/v1/session", %{email: "dev@example.com", password: "x"})
    conn = req(:post, "/api/v1/session", %{email: "dev@example.com", password: @pw})
    assert conn.status == 429
    assert ["300"] = Plug.Conn.get_resp_header(conn, "retry-after")
  end

  test "/me needs the cookie; mutations need the csrf header" do
    assert req(:get, "/api/v1/me").status == 401
    assert req(:get, "/api/v1/me", nil, [{"cookie", "ket_session=garbage"}]).status == 401

    s = login()
    assert req(:get, "/api/v1/me", nil, [s.cookie]).status == 200
    assert req(:patch, "/api/v1/me", %{name: "New"}, [s.cookie]).status == 403

    assert req(:patch, "/api/v1/me", %{name: "New"}, [s.cookie, {"x-ket-csrf", "wrong"}]).status ==
             403

    conn = req(:patch, "/api/v1/me", %{name: " New "}, [s.cookie, {"x-ket-csrf", s.csrf}])
    assert conn.status == 200 and body(conn)["member"]["name"] == "New"

    assert req(:patch, "/api/v1/me", %{name: ""}, [s.cookie, {"x-ket-csrf", s.csrf}]).status ==
             400
  end

  test "logout ends the session and clears the cookie" do
    s = login()
    conn = req(:delete, "/api/v1/session", nil, [s.cookie, {"x-ket-csrf", s.csrf}])
    assert conn.status == 204
    assert conn.resp_cookies["ket_session"].max_age == 0
    assert req(:get, "/api/v1/me", nil, [s.cookie]).status == 401
  end

  test "sessions are listed and revocable, only the member's own" do
    a = login()
    b = login()
    %{"items" => items} = body(req(:get, "/api/v1/me/sessions", nil, [a.cookie]))
    assert length(items) == 2
    assert [%{"id" => b_id}] = Enum.reject(items, & &1["current"])

    assert req(:delete, "/api/v1/me/sessions/mss_00000000000000000000000000", nil, [
             a.cookie,
             {"x-ket-csrf", a.csrf}
           ]).status ==
             404

    assert req(:delete, "/api/v1/me/sessions/" <> b_id, nil, [a.cookie, {"x-ket-csrf", a.csrf}]).status ==
             204

    assert req(:get, "/api/v1/me", nil, [b.cookie]).status == 401
    assert req(:get, "/api/v1/me", nil, [a.cookie]).status == 200
  end

  test "password change checks the current one, validates length and ends other sessions" do
    a = login()
    b = login()
    h = [a.cookie, {"x-ket-csrf", a.csrf}]
    new = "a much longer passphrase"

    assert req(:post, "/api/v1/me/password", %{current_password: "wrong", new_password: new}, h).status ==
             401

    assert req(:post, "/api/v1/me/password", %{current_password: @pw, new_password: "short"}, h).status ==
             400

    assert req(:post, "/api/v1/me/password", %{current_password: @pw, new_password: new}, h).status ==
             204

    assert req(:get, "/api/v1/me", nil, [b.cookie]).status == 401
    assert req(:get, "/api/v1/me", nil, [a.cookie]).status == 200
    assert req(:post, "/api/v1/session", %{email: "dev@example.com", password: @pw}).status == 401
    login("dev@example.com", new)
  end

  test "reauth starts sudo mode; expired sessions do not authenticate" do
    s = login()
    [row] = Repo.all(Session)
    Repo.update_all(Session, set: [sudo_at: DateTime.add(DateTime.utc_now(), -3600)])
    refute Accounts.sudo?(Repo.one(from(x in Session, where: x.id == ^row.id)))

    h = [s.cookie, {"x-ket-csrf", s.csrf}]
    assert req(:post, "/api/v1/session/reauth", %{password: "wrong"}, h).status == 401
    conn = req(:post, "/api/v1/session/reauth", %{password: @pw}, h)
    assert conn.status == 200 and body(conn)["session"]["sudo_until"]
    assert Accounts.sudo?(Repo.one(from(x in Session, where: x.id == ^row.id)))

    Repo.update_all(Session, set: [expires_at: DateTime.add(DateTime.utc_now(), -1)])
    assert req(:get, "/api/v1/me", nil, [s.cookie]).status == 401
  end

  test "actor/3 is the member in one org", c do
    {:ok, _token, session, _m} = Accounts.login("dev@example.com", @pw, %{ip: "127.0.0.1"})
    actor = Accounts.actor(session, c.org.id)
    assert actor.kind == :member and actor.id == c.member.id and actor.org_id == c.org.id
  end

  test "reserved slugs (08 §2.5)", c do
    assert {:error, cs} = Tenancy.create_org(%{slug: "login", name: "x"})
    assert {"is reserved", _} = cs.errors[:slug]
    assert {:error, _} = Tenancy.create_project(%{org_id: c.org.id, slug: "settings", name: "x"})

    assert {:error, _} =
             Tenancy.create_environment(%{
               project_id: c.app.id,
               slug: "agent",
               name: "x",
               kind: :custom
             })

    assert "admin" in Tenancy.reserved_slugs(Org)
  end

  test "the session cookie calls Ops on /api/v1 as the member, in the target's org; writes need csrf",
       c do
    s = login()

    conn = req(:get, "/api/v1/environments/#{c.prod.id}", nil, [s.cookie])
    assert conn.status == 200, conn.resp_body
    assert body(conn)["slug"] == "production"

    # no grant on `web`: the same 403 as for any credential
    assert req(:get, "/api/v1/projects/#{c.web.id}", nil, [s.cookie]).status == 403

    assert req(:get, "/api/v1/projects/#{c.app.id}", nil, [{"cookie", "ket_session=garbage"}]).status ==
             401

    flag = %{key: "checkout", name: "F", value_type: "boolean"}
    conn = req(:post, "/api/v1/projects/#{c.app.id}/flags", flag, [s.cookie])
    assert conn.status == 403
    assert body(conn)["title"] =~ "x-ket-csrf"

    conn =
      req(:post, "/api/v1/projects/#{c.app.id}/flags", flag, [s.cookie, {"x-ket-csrf", s.csrf}])

    assert conn.status == 200, conn.resp_body

    assert [%{actor_id: actor_id, org_id: org_id}] =
             Repo.all(from(a in Ket.Audit.Entry, where: a.op == "flags.create"))

    assert actor_id == c.member.id and org_id == c.org.id
  end
end
