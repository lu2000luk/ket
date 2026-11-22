defmodule Ket.Scripts.NetFetchTest do
  # net.fetch egress (03 §5.5), secrets in the bridge and log redaction (03 §11), through the real bridge listener.
  use Ket.RepoCase, async: false

  import ExUnit.CaptureLog

  alias Ket.{Actor, Ops, Secrets, Tenancy}
  alias Ket.Scripts.{Bridge, EgressPolicy}

  @tok "s3cr3t-token-value"

  defmodule Upstream do
    @moduledoc false
    @behaviour Plug
    import Plug.Conn
    def init(o), do: o

    def call(conn, _) do
      {:ok, body, conn} = read_body(conn)
      pid = Application.fetch_env!(:ket, :net_fetch_test_pid)

      send(
        pid,
        {:upstream, conn.method, conn.host, conn.request_path, Map.new(conn.req_headers), body}
      )

      route(conn, conn.request_path, body)
    end

    defp route(conn, "/r/same", _), do: redirect(conn, 302, "/final?from=same")

    defp route(conn, "/r/cross", _),
      do: redirect(conn, 302, "http://localhost:#{conn.port}/final")

    defp route(conn, "/r/303", _), do: redirect(conn, 303, "/final")
    defp route(conn, "/r/307", _), do: redirect(conn, 307, "/final")
    defp route(conn, "/r/loop", _), do: redirect(conn, 302, "/r/loop")

    defp route(conn, "/r/meta", _),
      do: redirect(conn, 302, "http://169.254.169.254/latest/meta-data")

    defp route(conn, "/r/ftp", _), do: redirect(conn, 302, "ftp://127.0.0.1/x")
    defp route(conn, "/big", _), do: send_resp(conn, 200, :binary.copy("b", 4_000))

    defp route(conn, "/echo", _) do
      auth = conn |> get_req_header("authorization") |> List.first() || ""
      conn |> put_resp_header("x-echo", auth) |> send_resp(200, "echoed")
    end

    # echoes the request's credentials in the body, and reports the raw query string
    defp route(conn, "/echo-body", _) do
      send(Application.fetch_env!(:ket, :net_fetch_test_pid), {:query, conn.query_string})
      auth = conn |> get_req_header("authorization") |> List.first() || ""
      send_resp(conn, 200, "you sent " <> auth)
    end

    # never answers in time: the caller's timeout ends it (the handler dies with the test)
    defp route(conn, "/slow", _) do
      receive do
        :never -> conn
      after
        1_000 -> send_resp(conn, 200, "late")
      end
    end

    defp route(conn, _, body), do: send_resp(conn, 201, "ok:" <> body)

    defp redirect(conn, status, to),
      do: conn |> put_resp_header("location", to) |> send_resp(status, "")
  end

  setup do
    start_supervised!(Ket.Scripts.Runtime.Watchdog)
    dir = Path.join(System.tmp_dir!(), "ket-nf-#{System.unique_integer([:positive])}")
    File.mkdir_p!(dir)
    File.chmod!(dir, 0o700)
    on_exit(fn -> File.rm_rf(dir) end)
    sock = Path.join(dir, "bridge.sock")
    start_supervised!({Bridge, sock: sock})
    start_supervised!({Finch, name: __MODULE__.Finch})

    bandit =
      start_supervised!({Bandit, plug: Upstream, port: 0, ip: :loopback, startup_log: false})

    {:ok, {_, port}} = ThousandIsland.listener_info(bandit)

    boot = Application.get_env(:ket, :boot, [])
    Application.put_env(:ket, :boot, Keyword.put(boot, :scripts_allow_http, true))
    Application.put_env(:ket, Bridge.NetFetch, allow_hosts: ["127.0.0.1", "localhost"])
    Application.put_env(:ket, :net_fetch_test_pid, self())

    on_exit(fn ->
      Application.put_env(:ket, :boot, boot)
      Application.delete_env(:ket, Bridge.NetFetch)
      Application.delete_env(:ket, :net_fetch_test_pid)
    end)

    {:ok, org} = Tenancy.create_org(%{slug: "acme", name: "Acme"})
    {:ok, p} = Tenancy.create_project(%{org_id: org.id, slug: "app", name: "App"})

    {:ok, env} =
      Tenancy.create_environment(%{project_id: p.id, slug: "prod", name: "P", kind: :production})

    {:ok, stg} =
      Tenancy.create_environment(%{project_id: p.id, slug: "stg", name: "S", kind: :staging})

    {:ok, _} =
      Secrets.create(
        %{org_id: org.id, project_id: p.id},
        %{name: "TOK", values: %{env.id => @tok}},
        "test"
      )

    base = "http://127.0.0.1:#{port}"
    hook = base <> "/hooked/very-secret-path"

    {:ok, _} =
      Secrets.create(
        %{org_id: org.id, project_id: p.id},
        %{name: "HOOK", values: %{env.id => hook, stg.id => "https://hooks.example/staging"}},
        "test"
      )

    {:ok, _} =
      Secrets.create(
        %{org_id: org.id, project_id: p.id},
        %{name: "WH", values: %{env.id => "whsec_" <> Base.encode64("signing-key-bytes")}},
        "test"
      )

    %{sock: sock, base: base, hook: hook, org: org, p: p, env: env, stg: stg}
  end

  defp invocation(c, opts \\ []) do
    inv = Ket.ID.generate("inv")
    deadline = System.monotonic_time(:millisecond) + 10_000

    :ets.insert(
      :ket_inflight,
      {inv, {:default, 0}, "boot", deadline, "scv_x:000000000001:00000001", :running}
    )

    env = Keyword.get(opts, :env, c.env)

    Bridge.put_context(
      inv,
      Map.merge(
        %{env_id: env.id, project_id: c.p.id, org_id: c.org.id, scv_id: Ket.ID.generate("scv")},
        Map.new(Keyword.delete(opts, :env))
      )
    )

    inv
  end

  defp request(c, path, inv, body, headers \\ []) do
    raw = if is_binary(body), do: body, else: Jason.encode!(body)
    hs = [{"content-type", "application/json"}, {"ket-invocation", inv} | headers]

    {:ok, resp} =
      Finch.build(:post, "http://bridge" <> path, hs, raw, unix_socket: c.sock)
      |> Finch.request(__MODULE__.Finch)

    resp
  end

  defp op(c, inv, op, args) do
    resp = request(c, "/bridge/v1/" <> op, inv, %{args: args})
    {resp.status, Jason.decode!(resp.body)}
  end

  defp fetch(c, inv, args), do: op(c, inv, "net.fetch", args)

  defp ref(name), do: "https://ket-secret.invalid/" <> name

  describe "secret refs" do
    test "substituted at egress in the URL (prefix position) and headers, masked in what comes back",
         c do
      inv = invocation(c)

      assert {200, %{"data" => %{"status" => 200, "headers" => h, "url" => url}}} =
               fetch(c, inv, %{
                 url_ref: c.base <> "/echo",
                 headers: %{"Authorization" => "Bearer " <> ref("TOK")}
               })

      assert_received {:upstream, "GET", _, "/echo", %{"authorization" => "Bearer " <> @tok}, _}
      # the upstream echoed the token: the script gets the ref back
      assert h["x-echo"] == "Bearer " <> ref("TOK")
      assert url == c.base <> "/echo"

      # a URL that is a ref plus a path: substituted, then parsed and sent; the reply shows the ref again
      assert {200, %{"data" => %{"status" => 201, "url" => url}}} =
               fetch(c, inv, %{url_ref: ref("HOOK") <> "/extra"})

      assert_received {:upstream, "GET", _, "/hooked/very-secret-path/extra", _, _}
      assert url == ref("HOOK") <> "/extra"
    end

    test "a ref past the start of the URL is not filled in; an echoed secret is masked in the body",
         c do
      inv = invocation(c)

      # e.g. fetch(endUserAvatarUrl) with `?k=<ref>` planted by the end user: sent as it is
      assert {200, %{"data" => %{"status" => 200, "body_b64" => b64}}} =
               fetch(c, inv, %{
                 url_ref: c.base <> "/echo-body?k=" <> ref("HOOK"),
                 headers: %{"authorization" => "Bearer " <> ref("TOK")}
               })

      assert_received {:upstream, "GET", _, "/echo-body", %{"authorization" => "Bearer " <> @tok},
                       _}

      assert_received {:query, q}
      assert URI.decode_query(q) == %{"k" => ref("HOOK")}
      refute q =~ "very-secret-path"
      assert Base.decode64!(b64) == "you sent Bearer " <> ref("TOK")

      # an unknown name past the start is not looked up either (no not_found oracle)
      assert {200, _} = fetch(c, inv, %{url_ref: c.base <> "/x?k=" <> ref("MISSING")})
    end

    @tag :capture_log
    test "log lines are scrubbed before they are cut and redacted", c do
      inv = invocation(c)
      assert {200, _} = op(c, inv, "secrets.get", %{name: "TOK"})

      log =
        capture_log([level: :debug], fn ->
          assert {200, _} =
                   op(c, inv, "log.flush", %{
                     lines: [%{lvl: "error", msg: String.duplicate("a", 4_090) <> @tok}]
                   })
        end)

      refute log =~ String.slice(@tok, 0, 6)
    end

    @tag :capture_log
    test "app DB down: the last cached policy stays, none cached is unavailable (fail closed)",
         c do
      down = fn _ -> raise DBConnection.ConnectionError, "pool exhausted" end
      EgressPolicy.invalidate(c.p.id)
      assert {:error, %{code: :unavailable}} = EgressPolicy.rules(c.p.id, down)

      strict = %{block_private: true, allow: [], deny: [{:cidr, {10, 20, 0, 0}, 16}]}
      # an expired entry: the load fails, so it is kept instead of the permissive defaults
      :ets.insert(EgressPolicy.table(), {c.p.id, strict, 0})
      assert EgressPolicy.rules(c.p.id, down) == strict
      EgressPolicy.invalidate(c.p.id)
    end

    test "a registry that cannot record the values refuses instead of crashing with them", c do
      inv = invocation(c)
      :sys.suspend(Bridge.Registry)

      try do
        assert {:error, %Ket.Error{code: :unavailable}} =
                 Bridge.Registry.track_secrets(inv, %{"TOK" => @tok})
      after
        :sys.resume(Bridge.Registry)
      end
    end

    test "per environment: staging gets staging values; unknown names are not_found", c do
      inv = invocation(c, env: c.stg)

      assert {404, %{"code" => "not_found", "details" => %{"reason" => "secret"}}} =
               fetch(c, inv, %{url_ref: c.base <> "/x", headers: %{"x-t" => ref("TOK")}})

      refute_received {:upstream, _, _, _, _, _}

      assert {404, _} = fetch(c, invocation(c), %{url_ref: ref("MISSING")})

      assert {200, %{"data" => %{"value" => "https://hooks.example/staging"}}} =
               op(c, inv, "secrets.get", %{name: "HOOK"})
    end

    test "sign adds Standard Webhooks headers computed from the named secret", c do
      inv = invocation(c)
      body = ~s({"a":1})

      assert {200, %{"data" => %{"status" => 201}}} =
               fetch(c, inv, %{
                 url_ref: c.base <> "/hook",
                 method: "POST",
                 body_b64: Base.encode64(body),
                 sign: %{secret: "WH", id: "msg_fixed"}
               })

      assert_received {:upstream, "POST", _, "/hook", h, ^body}
      assert h["webhook-id"] == "msg_fixed"

      expected =
        Ket.Webhooks.sign(
          "whsec_" <> Base.encode64("signing-key-bytes"),
          "msg_fixed",
          h["webhook-timestamp"],
          body
        )

      assert h["webhook-signature"] == expected

      assert {400, _} = fetch(c, inv, %{url_ref: c.base <> "/hook", sign: %{nope: 1}})
      assert {404, _} = fetch(c, inv, %{url_ref: c.base <> "/hook", sign: %{secret: "MISSING"}})
    end

    @tag :capture_log
    test "secret values never reach the logs: log.flush, late errors, handler crashes, invoke responses",
         c do
      inv = invocation(c)
      assert {200, %{"data" => %{"value" => @tok}}} = op(c, inv, "secrets.get", %{name: "TOK"})
      # a value only substituted (never handed to JS) is scrubbed too
      assert {200, _} = fetch(c, inv, %{url_ref: c.base <> "/x", headers: %{"x" => ref("HOOK")}})

      log =
        capture_log([level: :debug], fn ->
          assert {200, _} =
                   op(c, inv, "log.flush", %{
                     lines: [%{lvl: "error", msg: "token is #{@tok} and hook #{c.hook}"}]
                   })

          assert {200, _} =
                   op(c, inv, "invocation.complete", %{
                     logs: [%{lvl: "error", msg: "again #{@tok}"}],
                     errors: [%{name: "Error", message: "failed with #{@tok}"}]
                   })
        end)

      assert log =~ "token is [secret:TOK] and hook [secret:HOOK]"
      assert log =~ "again [secret:TOK]"
      assert log =~ "failed with [secret:TOK]"
      refute log =~ @tok
      refute log =~ "very-secret-path"

      # what #57 captures and the invoke response's logs/error go through the same scrub
      resp = %{
        "logs" => [%{"msg" => "x #{@tok}"}],
        "error" => %{"message" => @tok},
        "result" => @tok
      }

      assert Bridge.scrub(inv, resp) == %{
               "logs" => [%{"msg" => "x [secret:TOK]"}],
               "error" => %{"message" => "[secret:TOK]"},
               "result" => "[secret:TOK]"
             }

      # another invocation that never saw the secret is left alone (and costs no registry call)
      assert Bridge.scrub(invocation(c), "x #{@tok}") == "x #{@tok}"
    end
  end

  describe "redirects" do
    test "followed and re-checked; same origin keeps credentials", c do
      inv = invocation(c)

      assert {200, %{"data" => %{"status" => 201, "redirected" => true, "url" => url}}} =
               fetch(c, inv, %{
                 url_ref: c.base <> "/r/same",
                 headers: %{"authorization" => "Bearer " <> ref("TOK")}
               })

      assert url == c.base <> "/final?from=same"
      assert_received {:upstream, "GET", _, "/r/same", _, _}
      assert_received {:upstream, "GET", _, "/final", %{"authorization" => "Bearer " <> @tok}, _}
    end

    test "a hop to another origin drops credentials and every header that carried a secret", c do
      inv = invocation(c)

      assert {200, %{"data" => %{"status" => 201}}} =
               fetch(c, inv, %{
                 url_ref: c.base <> "/r/cross",
                 headers: %{
                   "authorization" => "Bearer x",
                   "cookie" => "a=b",
                   "x-key" => ref("TOK"),
                   "x-plain" => "keep"
                 }
               })

      assert_received {:upstream, "GET", "127.0.0.1", "/r/cross", first, _}
      assert first["x-key"] == @tok
      assert_received {:upstream, "GET", "localhost", "/final", h, _}
      refute Map.has_key?(h, "authorization")
      refute Map.has_key?(h, "cookie")
      refute Map.has_key?(h, "x-key")
      assert h["x-plain"] == "keep"
    end

    test "303 becomes GET without a body, 307 keeps method and body", c do
      inv = invocation(c)
      body = Base.encode64("payload")

      assert {200, _} =
               fetch(c, inv, %{url_ref: c.base <> "/r/303", method: "POST", body_b64: body})

      assert_received {:upstream, "POST", _, "/r/303", _, "payload"}
      assert_received {:upstream, "GET", _, "/final", _, ""}

      assert {200, %{"data" => %{"body_b64" => b}}} =
               fetch(c, inv, %{url_ref: c.base <> "/r/307", method: "POST", body_b64: body})

      assert Base.decode64!(b) == "ok:payload"
      assert_received {:upstream, "POST", _, "/final", _, "payload"}
    end

    test "manual and error modes, the hop limit, and hops into blocked targets", c do
      inv =
        invocation(c,
          limits: %{bridge_calls: 100, net_fetch: 100, appdb_query: 1, response_bytes: 8_000_000}
        )

      assert {200,
              %{
                "data" => %{
                  "status" => 302,
                  "headers" => %{"location" => "/final?from=same"},
                  "redirected" => false
                }
              }} =
               fetch(c, inv, %{url_ref: c.base <> "/r/same", redirect: "manual"})

      assert {502, %{"detail" => d}} =
               fetch(c, inv, %{url_ref: c.base <> "/r/same", redirect: "error"})

      assert d =~ "redirect"
      assert {400, _} = fetch(c, inv, %{url_ref: c.base <> "/r/same", redirect: "sideways"})

      assert {502, %{"detail" => d}} = fetch(c, inv, %{url_ref: c.base <> "/r/loop"})
      assert d =~ "10 redirects"
      for _ <- 1..11, do: assert_received({:upstream, "GET", _, "/r/loop", _, _})
      refute_received {:upstream, "GET", _, "/r/loop", _, _}

      # the metadata address is refused on the hop, before any connection
      assert {403, %{"details" => %{"reason" => "egress_blocked"}}} =
               fetch(c, inv, %{url_ref: c.base <> "/r/meta"})

      assert {400, _} = fetch(c, inv, %{url_ref: c.base <> "/r/ftp"})
    end

    test "the raw form follows unless the shim's ket-redirect says manual", c do
      raw = fn path, extra ->
        {:ok, resp} =
          Finch.build(
            :get,
            "http://bridge/bridge/v1/net.fetch",
            [{"ket-invocation", invocation(c)}, {"ket-target-url", c.base <> path} | extra],
            nil,
            unix_socket: c.sock
          )
          |> Finch.request(__MODULE__.Finch)

        resp
      end

      assert %{status: 201} = raw.("/r/same", [])
      assert %{status: 302} = raw.("/r/same", [{"ket-redirect", "manual"}])
      assert_received {:upstream, _, _, "/final", h, _}
      refute Map.has_key?(h, "ket-redirect")
    end
  end

  describe "limits" do
    test "a body over max_bytes, 8 MiB or the invocation's remaining bytes is refused, not cut",
         c do
      inv = invocation(c)

      assert {429,
              %{
                "code" => "quota_exceeded",
                "details" => %{"reason" => "response_too_large", "max_bytes" => 1000}
              }} =
               fetch(c, inv, %{url_ref: c.base <> "/big", max_bytes: 1000})

      assert {200, %{"data" => %{"body_b64" => b}}} =
               fetch(c, inv, %{url_ref: c.base <> "/big", max_bytes: 4000})

      assert byte_size(Base.decode64!(b)) == 4000

      small =
        invocation(c,
          limits: %{bridge_calls: 10, net_fetch: 10, appdb_query: 1, response_bytes: 2_000}
        )

      assert {429, %{"details" => %{"max_bytes" => 2000}}} =
               fetch(c, small, %{url_ref: c.base <> "/big"})

      assert {400, _} = fetch(c, inv, %{url_ref: c.base <> "/big", max_bytes: 0})
    end

    test "timeout_ms ends a request that does not answer", c do
      assert {408, %{"code" => "deadline_exceeded"}} =
               fetch(c, invocation(c), %{url_ref: c.base <> "/slow", timeout_ms: 200})
    end
  end

  defp admin(c) do
    mem = Repo.insert!(%Ket.Tenancy.Member{email: "a#{System.unique_integer([:positive])}@b.c"})

    Repo.insert!(%Ket.Tenancy.ProjectGrant{
      project_id: c.p.id,
      member_id: mem.id,
      role: "project_admin"
    })

    %Actor{kind: :member, id: mem.id, org_id: c.org.id}
  end

  defp policy(c, attrs),
    do: {:ok, _} = Ops.run("script_egress.update", admin(c), Map.put(attrs, "project_id", c.p.id))

  describe "the project's egress policy" do
    test "deny_hosts and allow_hosts apply to the target and to every redirect hop", c do
      inv =
        invocation(c,
          limits: %{bridge_calls: 100, net_fetch: 100, appdb_query: 1, response_bytes: 8_000_000}
        )

      policy(c, %{"deny_hosts" => ["localhost"]})

      assert {403, %{"details" => %{"reason" => "egress_denied"}, "detail" => d}} =
               fetch(c, inv, %{url_ref: c.base <> "/r/cross"})

      assert d =~ "localhost"
      assert_received {:upstream, _, "127.0.0.1", "/r/cross", _, _}
      refute_received {:upstream, _, "localhost", _, _, _}

      policy(c, %{"deny_hosts" => [], "allow_hosts" => ["api.example.com"]})

      assert {403, %{"details" => %{"reason" => "egress_not_allowed"}}} =
               fetch(c, inv, %{url_ref: c.base <> "/x"})

      policy(c, %{"allow_hosts" => ["127.0.0.0/8"]})
      assert {200, _} = fetch(c, inv, %{url_ref: c.base <> "/x"})
      # localhost may resolve to ::1 too, which 127.0.0.0/8 does not cover: allow it by name
      policy(c, %{"allow_hosts" => ["127.0.0.1", "localhost"]})

      assert {200, %{"data" => %{"status" => 201}}} =
               fetch(c, inv, %{url_ref: c.base <> "/r/cross"})
    end

    test "private networks: reachable by default (OD-29), refused with block_private_network",
         c do
      inv = invocation(c)
      url = "http://10.255.255.1:9/x"

      # default: the guard lets it through; nothing listens, so it fails or times out upstream instead
      assert {status, %{"code" => code}} = fetch(c, inv, %{url_ref: url, timeout_ms: 300})
      assert status in [408, 502] and code in ["deadline_exceeded", "upstream_error"]

      policy(c, %{"block_private_network" => true})

      assert {403, %{"details" => %{"reason" => "egress_blocked"}, "detail" => d}} =
               fetch(c, inv, %{url_ref: url})

      assert d =~ "block_private_network"

      # an allowlisted private target is the per-target override
      policy(c, %{"allow_hosts" => ["10.255.0.0/16"]})
      assert {status, _} = fetch(c, inv, %{url_ref: url, timeout_ms: 300})
      assert status in [408, 502]

      # loopback and metadata stay blocked whatever the policy says (no allow_hosts test bypass here)
      Application.delete_env(:ket, Bridge.NetFetch)
      policy(c, %{"block_private_network" => false, "allow_hosts" => ["0.0.0.0/0"]})
      assert {403, _} = fetch(c, inv, %{url_ref: c.base <> "/x"})
      assert {403, _} = fetch(c, inv, %{url_ref: "http://169.254.169.254/latest"})
    end
  end
end
