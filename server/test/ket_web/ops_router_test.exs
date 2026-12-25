defmodule KetWeb.OpsRouterTest do
  # 01 §9.3, 08 §3.1: `/api/v1` generated from the Op registry, through `KetWeb.PathDispatch` like production.
  # Shares the key cache, the rate-limit table and the app env: not async.
  use Ket.RepoCase, async: false

  alias Ket.Accounts.Limiter
  alias Ket.Ingest.RateLimit
  alias Ket.{Keys, Ops, Tenancy}
  alias Ket.Ops.Keys.Schemas, as: KeySchemas
  alias KetWeb.OpsRouter

  # --- parity (the `parity` CI rule: every Op has a REST route) -------------------------------------------------

  describe "parity" do
    test "every Op is matched at its http method and path" do
      for op <- Ops.all() do
        {method, path} = op.http
        method = method |> Atom.to_string() |> String.upcase()

        segments =
          for s <- String.split(path, "/", trim: true),
              do:
                if(String.starts_with?(s, ":"), do: "v-" <> String.trim_leading(s, ":"), else: s)

        assert {:ok, name, params} = OpsRouter.match(method, segments), "#{op.name}: no route"
        assert name == op.name, "#{method} #{path} routes to #{name}, not #{op.name}"

        for {k, v} <- params, do: assert(v == "v-" <> k)
      end
    end

    test "no two Ops share a method and path shape" do
      shapes =
        for {m, segs, name} <- OpsRouter.routes(),
            do: {{m, Enum.map(segs, &if(is_tuple(&1), do: :param, else: &1))}, name}

      dupes =
        shapes
        |> Enum.group_by(&elem(&1, 0), &elem(&1, 1))
        |> Enum.filter(fn {_, names} -> length(names) > 1 end)

      assert dupes == []
      assert length(OpsRouter.routes()) == length(Ops.all())
    end

    test "every Op route reaches the router through the public listener" do
      for op <- Ops.all() do
        {method, path} = op.http
        path = Regex.replace(~r/:([a-z_]+)/, path, "v-\\1")

        conn = Plug.Test.conn(method, path) |> dispatch()

        # the share-link read (08 §2.14) takes no credentials: an unknown token is not found
        # neither do pairing requests of other instances (21 §8.3)
        {status, code} =
          case op.name do
            "report_runs.view" -> {404, "not_found"}
            "peering.request_status" -> {404, "not_found"}
            "peering.request_create" -> {400, "invalid_input"}
            # the public hash check of signed documents (22 §14.5)
            "legal.verify_hash" -> {400, "invalid_input"}
            _ -> {401, "unauthenticated"}
          end

        assert conn.status == status, "#{op.name}: #{conn.status} #{conn.resp_body}"
        assert %{"code" => ^code} = Jason.decode!(conn.resp_body)
      end
    end

    test "unknown routes and methods" do
      assert %{status: 404} = Plug.Test.conn(:get, "/api/v1/nope") |> dispatch()

      assert %{status: 405} =
               Plug.Test.conn(:put, "/api/v1/environments/env_x/flags") |> dispatch()
    end
  end

  # --- requests ---------------------------------------------------------------------------------------------------

  setup do
    on_exit(fn ->
      Application.delete_env(:ket, OpsRouter)
      :persistent_term.erase({OpsRouter, :openapi})
    end)

    :ets.delete_all_objects(RateLimit.table())

    {:ok, org} = Tenancy.create_org(%{slug: "acme", name: "Acme"})
    {:ok, prj} = Tenancy.create_project(%{org_id: org.id, slug: "app", name: "App"})

    {:ok, env} =
      Tenancy.create_environment(%{
        project_id: prj.id,
        slug: "dev",
        name: "D",
        kind: :development
      })

    {:ok, sk, _} = Keys.issue(%{kind: :sk, org_id: org.id, env_id: env.id, name: "sk"})
    {:ok, pk, _} = Keys.issue(%{kind: :pk, org_id: org.id, env_id: env.id, name: "pk"})

    {:ok, rest_less, _} =
      Keys.issue(%{kind: :sk, org_id: org.id, env_id: env.id, name: "git", surfaces: ["git"]})

    %{env: env.id, prj: prj.id, sk: sk, pk: pk, rest_less: rest_less}
  end

  defp dispatch(conn), do: KetWeb.PathDispatch.call(conn, KetWeb.PathDispatch.init([]))

  defp call(method, path, key, body \\ nil, headers \\ []) do
    conn =
      Plug.Test.conn(method, path, body && Jason.encode!(body))
      |> Plug.Conn.put_req_header("content-type", "application/json")

    conn =
      if key, do: Plug.Conn.put_req_header(conn, "authorization", "Bearer " <> key), else: conn

    headers
    |> Enum.reduce(conn, fn {k, v}, c -> Plug.Conn.put_req_header(c, k, v) end)
    |> dispatch()
  end

  defp json(conn), do: Jason.decode!(conn.resp_body)
  defp header(conn, name), do: conn |> Plug.Conn.get_resp_header(name) |> List.first()

  defp create_flag(c, key, headers \\ []) do
    call(
      :post,
      "/api/v1/projects/#{c.prj}/flags",
      c.sk,
      %{key: key, name: "F", value_type: "boolean"},
      headers
    )
  end

  describe "dashboard session cookie" do
    setup c do
      Limiter.reset()
      org_id = Tenancy.get_project(c.prj).org_id

      m =
        Repo.insert!(%Ket.Tenancy.Member{
          email: "dash@example.com",
          password_hash: Argon2.hash_pwd_salt("correct horse battery")
        })

      Repo.insert!(%Ket.Tenancy.Membership{org_id: org_id, member_id: m.id, role: "member"})

      Repo.insert!(%Ket.Tenancy.ProjectGrant{
        project_id: c.prj,
        member_id: m.id,
        role: "developer"
      })

      {:ok, token, _session, _member} =
        Ket.Accounts.login("dash@example.com", "correct horse battery", %{
          ip: nil,
          user_agent: nil
        })

      %{cookie: {"cookie", "ket_session=" <> token}, csrf: Ket.Accounts.csrf_token(token)}
    end

    test "reads with the cookie alone; writes also need x-ket-csrf", c do
      conn = call(:get, "/api/v1/environments/#{c.env}/flags?limit=10", nil, nil, [c.cookie])
      assert conn.status == 200, conn.resp_body

      body = %{key: "dash", name: "F", value_type: "boolean"}
      conn = call(:post, "/api/v1/projects/#{c.prj}/flags", nil, body, [c.cookie])
      assert conn.status == 403
      assert %{"code" => "forbidden"} = json(conn)

      conn =
        call(:post, "/api/v1/projects/#{c.prj}/flags", nil, body, [
          c.cookie,
          {"x-ket-csrf", c.csrf}
        ])

      assert conn.status == 200, conn.resp_body
    end

    test "an ended or forged session is 401; another org's resource is refused", c do
      conn =
        call(:get, "/api/v1/environments/#{c.env}/flags", nil, nil, [
          {"cookie", "ket_session=" <> String.duplicate("x", 43)}
        ])

      assert conn.status == 401

      {:ok, other} = Tenancy.create_org(%{slug: "other", name: "Other"})
      {:ok, op} = Tenancy.create_project(%{org_id: other.id, slug: "o", name: "O"})

      {:ok, oe} =
        Tenancy.create_environment(%{project_id: op.id, slug: "d", name: "D", kind: :development})

      conn = call(:get, "/api/v1/environments/#{oe.id}/flags", nil, nil, [c.cookie])
      assert conn.status == 403
    end
  end

  test "a read Op with a secret key: output, request id, rate-limit headers", c do
    conn =
      call(:get, "/api/v1/environments/#{c.env}/flags?limit=10", c.sk, nil, [
        {"x-request-id", "req-1"}
      ])

    assert conn.status == 200, conn.resp_body
    assert %{"flags" => [], "next" => nil} = json(conn)
    assert header(conn, "content-type") =~ "application/json"
    assert header(conn, "x-request-id") == "req-1"
    assert header(conn, "ratelimit-limit") == "100"
    assert header(conn, "ratelimit-remaining") == "99"
  end

  test "a write Op takes the JSON body, path params from the path; audited with the request id",
       c do
    conn = create_flag(c, "checkout", [{"x-request-id", "req-create"}])
    assert conn.status == 200, conn.resp_body
    assert %{"key" => "checkout", "project_id" => prj} = json(conn)
    assert prj == c.prj

    # 13 §12.1: the audit row carries Ket's req_ id; the client's own id is echoed in x-request-id
    assert "req_" <> _ = rid = header(conn, "ket-request-id")
    assert header(conn, "x-request-id") == "req-create"

    assert Repo.exists?(
             from(a in "audit_entries",
               where: a.request_id == ^rid and a.op == "flags.create"
             )
           )

    conn = call(:get, "/api/v1/environments/#{c.env}/flags/checkout", c.sk)
    assert %{"key" => "checkout", "env_id" => env} = json(conn)
    assert env == c.env
  end

  test "errors are problem+json with code, details and request_id", c do
    conn =
      call(:post, "/api/v1/projects/#{c.prj}/flags", c.sk, %{key: "x", nope: 1}, [
        {"x-request-id", "req-bad"}
      ])

    assert conn.status == 400
    assert header(conn, "content-type") =~ "application/problem+json"
    assert header(conn, "x-request-id") == "req-bad"
    rid = header(conn, "ket-request-id")

    assert %{
             "type" => "urn:ket:error:invalid_input",
             "code" => "invalid_input",
             "status" => 400,
             "request_id" => ^rid,
             "details" => %{"errors" => [_ | _]}
           } = json(conn)

    conn = call(:get, "/api/v1/environments/#{c.env}/flags/missing", c.sk)
    assert conn.status == 404
    assert %{"code" => "not_found", "request_id" => rid} = json(conn)
    assert rid == header(conn, "x-request-id")

    conn = Plug.Test.conn(:post, "/api/v1/projects/#{c.prj}/flags", "[1]") |> auth(c.sk)
    assert %{status: 400} = dispatch(conn)
  end

  defp auth(conn, key), do: Plug.Conn.put_req_header(conn, "authorization", "Bearer " <> key)

  test "credentials: missing, unknown, a public key, a key without the rest surface", c do
    conn = call(:get, "/api/v1/environments/#{c.env}/flags", nil)
    assert conn.status == 401
    assert header(conn, "www-authenticate") == "Bearer"

    assert %{status: 401} = call(:get, "/api/v1/environments/#{c.env}/flags", "ket_sk_nope")
    assert %{status: 401} = call(:get, "/api/v1/environments/#{c.env}/flags", c.rest_less)
    # the live tail checks the surface too
    assert %{status: 401} = call(:get, "/api/v1/environments/#{c.env}/events/tail", c.rest_less)

    # the scheme is case-insensitive
    lower =
      Plug.Test.conn(:get, "/api/v1/environments/#{c.env}/flags")
      |> Plug.Conn.put_req_header("authorization", "bearer " <> c.sk)
      |> dispatch()

    assert lower.status == 200

    conn = call(:get, "/api/v1/environments/#{c.env}/flags", c.pk)
    assert conn.status == 403
    assert %{"code" => "forbidden"} = json(conn)
  end

  test "rate limit per actor: 429 with retry-after", c do
    Application.put_env(:ket, OpsRouter, rate: {1, 2})

    for _ <- 1..2,
        do: assert(%{status: 200} = call(:get, "/api/v1/environments/#{c.env}/flags", c.sk))

    conn = call(:get, "/api/v1/environments/#{c.env}/flags", c.sk)
    assert conn.status == 429
    assert %{"code" => "rate_limited"} = json(conn)
    assert header(conn, "retry-after") == "1"
    assert header(conn, "ratelimit-remaining") == "0"
  end

  describe "Idempotency-Key" do
    test "a retry replays the stored response without running the Op again", c do
      a = create_flag(c, "idem", [{"idempotency-key", "k1"}])
      assert a.status == 200
      b = create_flag(c, "idem", [{"idempotency-key", "k1"}])
      assert b.status == 200
      assert b.resp_body == a.resp_body
      assert header(b, "idempotent-replayed") == "true"

      # without the key the same request runs and conflicts with the flag made the first time
      assert %{status: 409} = create_flag(c, "idem")
    end

    test "the same key for a different request is a conflict; a stored error replays too", c do
      assert %{status: 200} = create_flag(c, "one", [{"idempotency-key", "k2"}])
      conn = create_flag(c, "two", [{"idempotency-key", "k2"}])
      assert conn.status == 409
      assert %{"code" => "conflict"} = json(conn)

      bad =
        call(:post, "/api/v1/projects/#{c.prj}/flags", c.sk, %{}, [
          {"idempotency-key", "k3"},
          {"x-request-id", "first"}
        ])

      again =
        call(:post, "/api/v1/projects/#{c.prj}/flags", c.sk, %{}, [
          {"idempotency-key", "k3"},
          {"x-request-id", "retry"}
        ])

      assert bad.status == 400 and again.status == 400
      assert header(again, "idempotent-replayed") == "true"
      # the replayed problem names the retry, not the first request
      first = header(bad, "ket-request-id")
      retry = header(again, "ket-request-id")
      assert first != retry
      assert %{"request_id" => ^first} = json(bad)
      assert %{"request_id" => ^retry, "code" => "invalid_input"} = json(again)
    end

    test "a key over 255 bytes or not printable ASCII is refused", c do
      conn = create_flag(c, "long", [{"idempotency-key", String.duplicate("k", 256)}])
      assert conn.status == 400
      conn = create_flag(c, "bin", [{"idempotency-key", <<0xFF, 0xFE>>}])
      assert conn.status == 400
      assert %{"code" => "invalid_input"} = json(conn)
    end

    test "a batch calling a secret_output Op keeps no body: its retry is a conflict", c do
      reveal = %{
        ops: [%{name: "secrets.reveal", input: %{project_id: c.prj, env_id: c.env, name: "NOPE"}}]
      }

      first = call(:post, "/api/v1/batch", c.sk, reveal, [{"idempotency-key", "s1"}])
      assert first.status == 200, first.resp_body
      retry = call(:post, "/api/v1/batch", c.sk, reveal, [{"idempotency-key", "s1"}])
      assert retry.status == 409
      assert %{"code" => "conflict"} = json(retry)
      assert header(retry, "idempotent-replayed") == nil
    end
  end

  describe "batch" do
    test "runs each call on its own, results in order", c do
      conn =
        call(:post, "/api/v1/batch", c.sk, %{
          ops: [
            %{
              name: "flags.create",
              input: %{project_id: c.prj, key: "b1", name: "B", value_type: "boolean"}
            },
            %{name: "flags.get", input: %{env_id: c.env, key: "b1"}},
            %{name: "flags.get", input: %{env_id: c.env, key: "missing"}},
            %{name: "nope.nope", input: %{}},
            %{name: "events.tail", input: %{env_id: c.env}},
            %{name: "flags.get", input: [1]}
          ]
        })

      assert conn.status == 200, conn.resp_body
      assert %{"results" => results} = json(conn)

      assert [
               %{"ok" => true, "output" => %{"key" => "b1"}},
               %{"ok" => true, "output" => %{"key" => "b1", "env_id" => _}},
               %{"ok" => false, "error" => %{"code" => "not_found", "request_id" => _}},
               %{"ok" => false, "error" => %{"code" => "not_found"}},
               %{"ok" => false, "error" => %{"code" => "invalid_input"}},
               %{"ok" => false, "error" => %{"code" => "invalid_input"}}
             ] = results

      # each call took a rate-limit token
      assert header(conn, "ratelimit-remaining") == "94"
    end

    test "1 to 50 calls", c do
      assert %{status: 400} = call(:post, "/api/v1/batch", c.sk, %{ops: []})

      many = for _ <- 1..51, do: %{name: "flags.list", input: %{env_id: c.env}}
      assert %{status: 400} = call(:post, "/api/v1/batch", c.sk, %{ops: many})
      assert %{status: 401} = call(:post, "/api/v1/batch", nil, %{ops: many})
    end
  end

  test "GET /api/v1/openapi.json: public, the committed document, ETag" do
    conn = Plug.Test.conn(:get, "/api/v1/openapi.json") |> dispatch()
    assert conn.status == 200
    assert %{"openapi" => _, "paths" => %{"/api/v1/batch" => _}} = json(conn)
    etag = header(conn, "etag")

    conn =
      Plug.Test.conn(:get, "/api/v1/openapi.json")
      |> Plug.Conn.put_req_header("if-none-match", etag)
      |> dispatch()

    assert conn.status == 304
  end

  test "query values for array fields: JSON text or comma-separated" do
    schema = Ops.fetch("events.volume") |> elem(1) |> Map.fetch!(:input) |> then(& &1.schema())

    assert %{"event" => ["a", "b"], "env_id" => "e"} =
             OpsRouter.query_input(%{"event" => ~s(["a","b"]), "env_id" => "e"}, schema)

    assert %{"event" => ["a", "b"]} = OpsRouter.query_input(%{"event" => "a,b"}, schema)
    assert %{"event" => ["a"]} = OpsRouter.query_input(%{"event" => ["a"]}, schema)
  end

  test "a deprecated Op answers Deprecation, Sunset and Link headers" do
    assert OpsRouter.http_date(~D[2027-03-01]) == "Mon, 01 Mar 2027 00:00:00 GMT"

    op = %Ket.Op{name: "x.y", deprecated: %{since: ~D[2026-11-01], sunset: ~D[2027-03-01]}}
    conn = OpsRouter.deprecation(Plug.Test.conn(:get, "/"), op)
    assert header(conn, "deprecation") == "@1793491200"
    assert header(conn, "sunset") == "Mon, 01 Mar 2027 00:00:00 GMT"
    assert header(conn, "link") =~ ~s(rel="deprecation")

    conn = OpsRouter.deprecation(Plug.Test.conn(:get, "/"), %Ket.Op{name: "x.y"})
    assert header(conn, "deprecation") == nil
  end

  test "path params are URL-decoded", c do
    assert %{status: 200} = create_flag(c, "a.b")
    conn = call(:get, "/api/v1/environments/#{c.env}/flags/a%2Eb", c.sk)
    assert %{"key" => "a.b"} = json(conn)
  end

  # --- #106 rest: catalog, socket tokens, member tokens on /me, deprecated calls per key ---------------------------

  describe "rest (#106)" do
    test "GET /api/v1/ops: the public Op catalog with the gating facts" do
      conn = Plug.Test.conn(:get, "/api/v1/ops") |> dispatch()
      assert conn.status == 200
      items = json(conn)["items"]
      assert length(items) == length(Ops.all())

      assert %{"sensitive" => true, "method" => "POST", "permission" => "keys:write"} =
               Enum.find(items, &(&1["name"] == "keys.create"))

      assert %{"sensitive" => true} = Enum.find(items, &(&1["name"] == "secrets.reveal"))

      assert %{"sensitive" => false, "path" => "/api/v1/environments/:env_id/flags"} =
               Enum.find(items, &(&1["name"] == "flags.list"))
    end

    test "socket_tokens.create: a 1 h token naming the calling key", c do
      conn = call(:post, "/api/v1/environments/#{c.env}/socket_tokens", c.sk, %{})
      assert conn.status == 200, conn.resp_body
      assert %{"token" => token, "url" => "/socket", "expires_at" => _} = json(conn)

      {:ok, actor} = Keys.authenticate(c.sk, "rest")
      assert {:ok, %{"k" => key_id}} = Keys.verify_socket_token(token)
      assert key_id == actor.key_id
      assert :error = Keys.verify_socket_token(token <> "x")
      assert :error = Keys.verify_socket_token(nil)

      # a key without the rest surface gets none
      assert %{status: 401} =
               call(:post, "/api/v1/environments/#{c.env}/socket_tokens", c.rest_less, %{})
    end

    test "GET /api/v1/me with a member token: the member document and a socket token", c do
      org_id = Tenancy.get_project(c.prj).org_id
      m = Repo.insert!(%Ket.Tenancy.Member{email: "pat@example.com", name: "Pat"})
      Repo.insert!(%Ket.Tenancy.Membership{org_id: org_id, member_id: m.id, role: "admin"})
      exp = DateTime.utc_now() |> DateTime.add(86_400) |> DateTime.truncate(:second)

      {:ok, pat, key} =
        Keys.issue(%{kind: :pat, org_id: org_id, member_id: m.id, name: "p", expires_at: exp})

      conn = call(:get, "/api/v1/me", pat)
      assert conn.status == 200, conn.resp_body
      body = json(conn)

      assert %{"member" => %{"id" => mid}, "credential" => %{"kind" => "pat"}, "orgs" => [_]} =
               body

      assert mid == m.id and body["credential"]["key_id"] == key.id
      refute Map.has_key?(body, "csrf_token")
      assert {:ok, %{"k" => _}} = Keys.verify_socket_token(body["socket_token"])

      # an sk is not a member token; a bad token is 401
      assert %{status: 401} = call(:get, "/api/v1/me", c.sk)
      assert %{status: 401} = call(:get, "/api/v1/me", "ket_pat_nope")
    end

    test "a deprecated call marks the calling key, coalesced by the flush", c do
      {:ok, actor} = Keys.authenticate(c.sk, "rest")
      assert :ok = Keys.note_deprecated(actor, "flags.old_list")
      assert :ok = Keys.note_deprecated(actor, "flags.older_list")
      # a session actor has no key to mark
      assert :ok = Keys.note_deprecated(%Ket.Actor{kind: :member, id: "mem_x"}, "flags.old_list")
      Keys.Cache.flush()

      key = Repo.get!(Keys.Key, actor.key_id)
      assert key.last_deprecated_op == "flags.older_list"
      assert %DateTime{} = key.last_deprecated_call_at

      assert %{last_deprecated_op: "flags.older_list"} = KeySchemas.render(key)
    end
  end
end
