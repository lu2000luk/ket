defmodule KetWeb.OpsRouterSessionTest do
  # #146 / 08 §2.8: the dashboard calls Ops on /api/v1 with its `ket_session` cookie: CSRF on writes, sudo mode for
  # issuing credentials, the member's roles in each Op's org. Shares the key cache and limiter tables: not async.
  use Ket.RepoCase, async: false

  alias Ket.{Accounts, Tenancy}
  alias Ket.Ingest.RateLimit
  alias Ket.Tenancy.{Member, Membership}

  @pw "correct horse battery staple"

  setup do
    :ets.delete_all_objects(RateLimit.table())
    {:ok, org} = Tenancy.create_org(%{slug: "acme", name: "Acme"})
    {:ok, other} = Tenancy.create_org(%{slug: "other", name: "Other"})

    m =
      Repo.insert!(%Member{
        email: "owner@example.com",
        name: "O",
        password_hash: Argon2.hash_pwd_salt(@pw)
      })

    Repo.insert!(%Membership{org_id: org.id, member_id: m.id, role: "owner"})

    {:ok, token, _session, _member} =
      Accounts.login("owner@example.com", @pw, %{ip: nil, user_agent: nil})

    %{org: org, other: other, token: token, csrf: Accounts.csrf_token(token)}
  end

  defp call(method, path, c, body \\ nil, headers \\ []) do
    conn =
      Plug.Test.conn(method, path, body && Jason.encode!(body))
      |> Plug.Conn.put_req_header("content-type", "application/json")
      |> Plug.Conn.put_req_header("cookie", "ket_session=" <> c.token)

    headers
    |> Enum.reduce(conn, fn {k, v}, conn -> Plug.Conn.put_req_header(conn, k, v) end)
    |> KetWeb.PathDispatch.call(KetWeb.PathDispatch.init([]))
  end

  defp json(conn), do: Jason.decode!(conn.resp_body)

  test "reads with the cookie; the member's org roles decide", c do
    conn = call(:get, "/api/v1/orgs/#{c.org.id}/keys", c)
    assert conn.status == 200, conn.resp_body
    assert %{"keys" => []} = json(conn)
    # not a member of the other org
    assert call(:get, "/api/v1/orgs/#{c.other.id}/keys", c).status == 403

    bad = %{c | token: String.duplicate("x", 43)}
    assert call(:get, "/api/v1/orgs/#{c.org.id}/keys", bad).status == 401
  end

  test "writes need x-ket-csrf; keys.create and keys.rotate need sudo mode", c do
    sat = %{kind: "sat", name: "ci", grants: [%{perm: "flags:read", envs: "*"}]}
    path = "/api/v1/orgs/#{c.org.id}/keys"

    assert %{"code" => "forbidden"} = json(call(:post, path, c, sat))
    # sudo from the sign-in has lapsed
    Repo.update_all(Ket.Accounts.Session, set: [sudo_at: nil])
    conn = call(:post, path, c, sat, [{"x-ket-csrf", c.csrf}])
    assert conn.status == 403 and json(conn)["code"] == "reauth_required"

    {:ok, s, _} = Accounts.authenticate(c.token)
    {:ok, _} = Accounts.reauth(s, @pw, %{ip: nil, user_agent: nil})
    conn = call(:post, path, c, sat, [{"x-ket-csrf", c.csrf}])
    assert conn.status == 200, conn.resp_body
    assert %{"token" => "ket_sat_" <> _, "id" => id, "created_by" => created_by} = json(conn)
    {:ok, _, member} = Accounts.authenticate(c.token)
    assert created_by == member.id

    # the change is audited as the member, over no key
    conn = call(:get, "/api/v1/orgs/#{c.org.id}/keys/#{id}/audit", c)

    assert [%{"op" => "keys.create", "actor_kind" => "member", "key_id" => nil}] =
             json(conn)["entries"]

    # other writes need only the csrf header
    conn = call(:patch, path <> "/" <> id, c, %{name: "ci2"}, [{"x-ket-csrf", c.csrf}])
    assert conn.status == 200 and json(conn)["name"] == "ci2"
  end

  test "sudo mode also holds in /batch and with a non-Bearer authorization header", c do
    sat = %{kind: "sat", name: "ci", grants: [%{perm: "flags:read", envs: "*"}]}
    Repo.update_all(Ket.Accounts.Session, set: [sudo_at: nil])
    csrf = {"x-ket-csrf", c.csrf}

    # the cookie session still acts (no Bearer), so the header must not skip the check
    conn =
      call(:post, "/api/v1/orgs/#{c.org.id}/keys", c, sat, [csrf, {"authorization", "Basic eDp5"}])

    assert conn.status == 403 and json(conn)["code"] == "reauth_required"

    batch = %{ops: [%{name: "keys.create", input: Map.put(sat, :org_id, c.org.id)}]}
    conn = call(:post, "/api/v1/batch", c, batch, [csrf])
    assert conn.status == 200, conn.resp_body
    assert [%{"ok" => false, "error" => %{"code" => "reauth_required"}}] = json(conn)["results"]

    {:ok, s, _} = Accounts.authenticate(c.token)
    {:ok, _} = Accounts.reauth(s, @pw, %{ip: nil, user_agent: nil})
    conn = call(:post, "/api/v1/batch", c, batch, [csrf])
    assert [%{"ok" => true, "output" => %{"token" => "ket_sat_" <> _}}] = json(conn)["results"]
  end

  test "production script deploys and secret reveals need sudo mode; other envs do not", c do
    {:ok, prj} = Tenancy.create_project(%{org_id: c.org.id, slug: "app", name: "App"})

    {:ok, prod} =
      Tenancy.create_environment(%{
        project_id: prj.id,
        slug: "prod",
        name: "P",
        kind: :production
      })

    {:ok, dev} =
      Tenancy.create_environment(%{
        project_id: prj.id,
        slug: "dev",
        name: "D",
        kind: :development
      })

    Repo.update_all(Ket.Accounts.Session, set: [sudo_at: nil])
    csrf = [{"x-ket-csrf", c.csrf}]
    body = %{version_id: "scv_01h455vb4pex5vsknk084sn02q"}

    for op <- ~w(deploy promote rollback) do
      conn = call(:post, "/api/v1/environments/#{prod.id}/scripts/hello/#{op}", c, body, csrf)
      assert conn.status == 403 and json(conn)["code"] == "reauth_required", op
    end

    for op <- ~w(pause resume) do
      conn = call(:post, "/api/v1/environments/#{prod.id}/scripts/hello/#{op}", c, %{}, csrf)
      assert conn.status == 403 and json(conn)["code"] == "reauth_required", op
    end

    approve =
      "/api/v1/environments/#{prod.id}/deploy-requests/dpr_01h455vb4pex5vsknk084sn02q/approve"

    assert json(call(:post, approve, c, %{}, csrf))["code"] == "reauth_required"

    commit = %{message: "m", files: [%{path: "scripts/a/index.ts", content: "x"}]}
    commits = "/api/v1/projects/#{prj.id}/git/commits"

    conn = call(:post, commits, c, Map.put(commit, :branch, "env/prod"), csrf)
    assert conn.status == 403 and json(conn)["code"] == "reauth_required"

    refs = %{refs: [%{name: "refs/heads/env/prod", new: String.duplicate("0", 40)}]}
    conn = call(:post, "/api/v1/projects/#{prj.id}/git/refs", c, refs, csrf)
    assert json(conn)["code"] == "reauth_required"

    for branch <- ~w(env/dev main) do
      conn = call(:post, commits, c, Map.put(commit, :branch, branch), csrf)
      refute json(conn)["code"] == "reauth_required", branch
    end

    # outside production the call runs (and fails on its own: the script does not exist)
    conn = call(:post, "/api/v1/environments/#{dev.id}/scripts/hello/deploy", c, body, csrf)
    refute json(conn)["code"] == "reauth_required"

    conn = call(:post, "/api/v1/projects/#{prj.id}/secrets/STRIPE/reveal", c, %{}, csrf)
    assert conn.status == 403 and json(conn)["code"] == "reauth_required"

    {:ok, s, _} = Accounts.authenticate(c.token)
    {:ok, _} = Accounts.reauth(s, @pw, %{ip: nil, user_agent: nil})
    conn = call(:post, "/api/v1/environments/#{prod.id}/scripts/hello/deploy", c, body, csrf)
    refute json(conn)["code"] == "reauth_required"
  end

  test "signing, a stored signature and the seal need sudo mode (22 §14.4)", c do
    {:ok, prj} = Tenancy.create_project(%{org_id: c.org.id, slug: "app", name: "App"})
    Repo.update_all(Ket.Accounts.Session, set: [sudo_at: nil])
    csrf = [{"x-ket-csrf", c.csrf}]
    legal = "/api/v1/projects/#{prj.id}/legal"

    for {method, path, body} <- [
          {:post, "/envelopes/lge_01h455vb4pex5vsknk084sn02q/countersign", %{}},
          {:put, "/settings/signature", %{kind: "typed", name: "O"}},
          {:put, "/settings/seal", %{name: "Acme"}}
        ] do
      conn = call(method, legal <> path, c, body, csrf)
      assert conn.status == 403 and json(conn)["code"] == "reauth_required", path
    end
  end
end
