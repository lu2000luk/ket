defmodule KetWeb.CV1ScriptsTest do
  # GET /c/v1/compute/{key} and ANY /c/v1/fn/{script}/… (02 §11.2, 03 §6.2) through the real dispatch, runtime and
  # bridge against a stand-in workerd on a unix socket: a handler's behaviour comes from its version key
  # `scv_<mode>:<tag>`. Shares the node's key, computed and compute caches: not async.
  use Ket.RepoCase, async: false

  import Plug.Conn
  import Plug.Test

  alias Ket.{Actor, Computed, Keys, Tenancy}
  alias Ket.Flags.{Snapshot, Store}
  alias Ket.Ingest.{Inflight, RateLimit}
  alias Ket.Scripts.{Bridge, Dispatch, Runtime}
  alias KetWeb.Edge.Compute

  defmodule Verifier do
    @moduledoc false
    # stands in for Ket.Keys.verify_user_token/2: "ok:<env_id>:<app_user_id>" is valid
    def verify_user_token(env_id, "ok:" <> rest) do
      case String.split(rest, ":", parts: 2) do
        [^env_id, sub] -> {:ok, sub}
        _ -> {:error, :malformed}
      end
    end

    def verify_user_token(_env_id, _token), do: {:error, :malformed}
  end

  defmodule Standin do
    @moduledoc false
    @behaviour Plug
    import Plug.Conn

    def init(o), do: o

    def call(%{method: "GET"} = conn, _), do: send_resp(conn, 200, ~s({"boot":"boot"}))

    def call(conn, _) do
      {:ok, body, conn} = read_body(conn)
      ctx = Jason.decode!(body)["ctx"]
      [key] = get_req_header(conn, "ket-version-key")
      [deadline] = get_req_header(conn, "ket-deadline-ms")
      send(Application.fetch_env!(:ket, :c_v1_scripts_test_pid), {:invoked, key, ctx, self()})
      [mode | _] = key |> String.trim_leading("scv_") |> String.split(":")
      reply(conn, mode, key, ctx, String.to_integer(deadline))
    end

    # the host answers 504 at the deadline
    defp reply(conn, "slow", _key, _ctx, ms) do
      receive do
      after
        ms -> send_resp(conn, 504, "")
      end
    end

    defp reply(conn, "block", key, ctx, ms) do
      receive do
        :release -> reply(conn, "val", key, ctx, ms)
      end
    end

    defp reply(conn, "throw", _key, _ctx, _ms),
      do: json(conn, %{error: %{name: "Error", message: "boom"}})

    defp reply(conn, mode, key, ctx, _ms), do: json(conn, %{result: result(mode, key, ctx)})

    defp result("val", key, ctx), do: %{k: key, params: ctx["params"], user: ctx["user"]}
    defp result("nil", _key, _ctx), do: nil
    defp result("bigval", _key, _ctx), do: String.duplicate("a", 70_000)
    defp result("echo", _key, ctx), do: %{status: 200, body: ctx}
    defp result("big", _key, _ctx), do: %{body: String.duplicate("a", 300_000)}
    defp result("bad", _key, _ctx), do: %{foo: 1}
    defp result("b64", _key, _ctx), do: %{status: 200, body_base64: Base.encode64(<<0, 1, 2>>)}

    defp result("hdrs", _key, _ctx),
      do: %{
        status: 201,
        headers: %{
          "Set-Cookie" => "a=b",
          "Connection" => "close",
          "Transfer-Encoding" => "chunked",
          "Access-Control-Allow-Origin" => "https://evil.example",
          "X-Ok" => "1",
          "Cache-Control" => "no-store",
          "x-bad" => "a\r\nb"
        },
        body: "hi"
      }

    defp json(conn, map),
      do: send_resp(conn, 200, Jason.encode!(Map.merge(%{effects: [], logs: []}, map)))
  end

  @script %Actor{kind: :script, id: "scv_test"}

  setup do
    Application.put_env(:ket, Ket.Computed.Auth, verifier: Verifier)
    old_ingest = Application.get_env(:ket, :ingest)

    start_supervised!(Runtime.Watchdog)
    dir = Path.join(System.tmp_dir!(), "ket-cv1s-#{System.unique_integer([:positive])}")
    File.mkdir_p!(dir)
    File.chmod!(dir, 0o700)
    start_supervised!({Bridge, sock: Path.join(dir, "bridge.sock")})
    wd = Path.join(dir, "wd.sock")
    start_supervised!({Bandit, plug: Standin, ip: {:local, wd}, port: 0, startup_log: false})
    start_supervised!({Finch, name: Runtime.Finch})
    :persistent_term.put({Runtime, :max_inflight}, 64)
    :ets.insert(:ket_wd_procs, {{:default, 0}, self(), wd, "boot", :ready, 0})
    start_supervised!({Dispatch, workerd_procs: 1, scripts_max_inflight: 1})
    Application.put_env(:ket, :c_v1_scripts_test_pid, self())
    {:ok, _} = Cachex.clear(:ket_compute)
    :ets.delete_all_objects(RateLimit.table())

    on_exit(fn ->
      File.rm_rf(dir)
      Application.delete_env(:ket, Ket.Computed.Auth)
      Application.delete_env(:ket, :c_v1_scripts_test_pid)
      Application.put_env(:ket, :ingest, old_ingest)
    end)

    {:ok, org} = Tenancy.create_org(%{slug: "acme", name: "Acme"})
    {:ok, prj} = Tenancy.create_project(%{org_id: org.id, slug: "app", name: "App"})

    {:ok, env} =
      Tenancy.create_environment(%{
        project_id: prj.id,
        slug: "prod",
        name: "P",
        kind: :production
      })

    {:ok, pk, _} = Keys.issue(%{kind: :pk, org_id: org.id, env_id: env.id, name: "pk"})
    {:ok, sk, _} = Keys.issue(%{kind: :sk, org_id: org.id, env_id: env.id, name: "sk"})

    for scope <- ~w(global user), vis <- ~w(secret public public_verified) do
      {:ok, _} =
        Computed.define(prj.id, %{key: "#{scope}_#{vis}", scope: scope, visibility: vis})
    end

    %{env: env.id, prj: prj.id, pk: pk, sk: sk}
  end

  defp call(method, path, key, headers \\ [], body \\ "") do
    headers = if key, do: [{"authorization", "Bearer " <> key} | headers], else: headers

    headers
    |> Enum.reduce(conn(method, path, body), fn {k, v}, c -> put_req_header(c, k, v) end)
    |> KetWeb.PathDispatch.call(KetWeb.PathDispatch.init([]))
  end

  defp h(script, key, extra \\ %{}) do
    Map.merge(
      %{
        script: script,
        script_id: "scr_" <> script,
        priority: 0,
        stable: %{
          deployment_id: "dpl_" <> script,
          version_key: key,
          scv_id: "scv_" <> script,
          capabilities: []
        }
      },
      extra
    )
  end

  defp install!(c, hooks) do
    :ok =
      Dispatch.install(c.env, %{
        version: System.unique_integer([:positive, :monotonic]),
        project_id: c.prj,
        org_id: "org_t",
        hooks: hooks
      })
  end

  defp token(c, user), do: [{"ket-user-token", "ok:#{c.env}:#{user}"}]

  defp body(conn), do: Jason.decode!(conn.resp_body)

  defp status(conn) do
    case conn.status do
      s when s in 200..299 -> s
      s -> {s, body(conn)["code"]}
    end
  end

  defp put_ingest(key, value) do
    ingest = Application.get_env(:ket, :ingest) || []
    Application.put_env(:ket, :ingest, Keyword.put(ingest, key, value))
  end

  # every caller of one compute is waiting on the courier's single flight
  defp await_waiters(n) do
    {_cache, flights} = :sys.get_state(:ket_compute_courier)

    case Map.values(flights) do
      [{_worker, waiters}] when length(waiters) == n -> :ok
      _ -> await_waiters(n)
    end
  end

  defp flush_invoked do
    receive do
      {:invoked, _, _, _} -> flush_invoked()
    after
      0 -> :ok
    end
  end

  describe "GET /c/v1/compute/{key}" do
    test "a miss invokes and caches; a repeat is served without an invocation; params key the cache",
         c do
      install!(c, %{
        "computed.compute:global_public" => [h("a", "scv_val:a", %{ttl_ms: 30_000})]
      })

      conn = call(:get, "/c/v1/compute/global_public?sku=1", c.pk)
      assert conn.status == 200

      assert %{
               "key" => "global_public",
               "value" => %{"k" => "scv_val:a", "params" => %{"sku" => "1"}, "user" => nil},
               "stale" => false,
               "expires_at" => exp
             } = body(conn)

      assert is_binary(exp)
      assert [cc] = get_resp_header(conn, "cache-control")
      assert cc =~ ~r/^private, max-age=(29|30)$/
      assert_received {:invoked, "scv_val:a", %{"key" => "global_public"}, _}

      again = call(:get, "/c/v1/compute/global_public?sku=1", c.pk)
      assert body(again)["value"]["params"] == %{"sku" => "1"}
      refute_received {:invoked, _, _, _}

      other = call(:get, "/c/v1/compute/global_public?sku=2", c.pk)
      assert body(other)["value"]["params"] == %{"sku" => "2"}
      assert_received {:invoked, "scv_val:a", %{"params" => %{"sku" => "2"}}, _}
    end

    test "a stampede runs one invocation", c do
      install!(c, %{
        "computed.compute:global_public" => [h("a", "scv_block:a", %{timeout_ms: 2_000})]
      })

      tasks =
        for _ <- 1..5,
            do: Task.async(fn -> call(:get, "/c/v1/compute/global_public?x=1", c.pk) end)

      assert_receive {:invoked, "scv_block:a", _, pid}, 2_000
      await_waiters(5)
      send(pid, :release)

      for conn <- Task.await_many(tasks) do
        assert conn.status == 200
        assert body(conn)["value"]["k"] == "scv_block:a"
      end

      refute_received {:invoked, _, _, _}
    end

    test "a failed compute serves a stale value when kept, else 503 compute_failed", c do
      install!(c, %{
        "computed.compute:global_public" => [h("a", "scv_throw:a")],
        "computed.compute:global_public_verified" => [h("b", "scv_slow:b", %{timeout_ms: 50})],
        "computed.compute:global_secret" => [h("d", "scv_nil:d")]
      })

      # an expired entry of the same (env, key, user, params)
      stale_key = {c.env, "global_public", nil, %{"x" => "1"}}
      {:ok, true} = Cachex.put(:ket_compute, stale_key, {"old", 0})
      conn = call(:get, "/c/v1/compute/global_public?x=1", c.pk)
      assert {200, %{"value" => "old", "stale" => true}} = {conn.status, body(conn)}
      assert get_resp_header(conn, "cache-control") == ["private, max-age=0"]
      assert_received {:invoked, "scv_throw:a", _, _}

      conn = call(:get, "/c/v1/compute/global_public?x=2", c.pk)

      assert {503, %{"code" => "compute_failed", "details" => %{"status" => "error"}}} =
               {conn.status, body(conn)}

      conn = call(:get, "/c/v1/compute/global_public_verified", c.sk)

      assert {503, %{"code" => "compute_failed", "details" => %{"status" => "timeout"}}} =
               {conn.status, body(conn)}

      # no handler defined a value
      assert {404, "not_found"} == status(call(:get, "/c/v1/compute/global_secret", c.sk))

      # a value over 64 KiB is an invalid result
      install!(c, %{"computed.compute:global_public" => [h("e", "scv_bigval:e")]})
      conn = call(:get, "/c/v1/compute/global_public?x=3", c.pk)
      assert {503, %{"details" => %{"status" => "invalid_result"}}} = {conn.status, body(conn)}
    end

    test "without a handler the stored value is served, else 404", c do
      {:ok, _} = Computed.put(@script, c.env, "global_public", "stored")
      alice = Ket.ID.derive_user(c.env, :app_user, "alice")
      {:ok, _} = Computed.put(@script, c.env, "user_public", "mine", user_id: alice)

      assert %{"value" => "stored", "stale" => false} =
               body(call(:get, "/c/v1/compute/global_public", c.pk))

      assert %{"value" => "mine"} =
               body(call(:get, "/c/v1/compute/user_public", c.pk, token(c, "alice")))

      assert {404, "not_found"} ==
               status(call(:get, "/c/v1/compute/user_public", c.pk, token(c, "bob")))

      assert {404, "not_found"} == status(call(:get, "/c/v1/compute/nope", c.sk))
    end

    test "auth and scope: every scope × visibility × caller; a denied read never invokes", c do
      keys = for s <- ~w(global user), v <- ~w(secret public public_verified), do: "#{s}_#{v}"
      install!(c, Map.new(keys, &{"computed.compute:" <> &1, [h("a", "scv_val:a")]}))

      variants = [
        {:pk, c.pk, [], nil},
        {:pk_token, c.pk, token(c, "alice"), "alice"},
        {:pk_bad_token, c.pk, [{"ket-user-token", "garbage"}], nil},
        {:pk_other_user, c.pk, token(c, "bob"), "bob"},
        {:sk, c.sk, [], nil}
      ]

      for scope <- ~w(global user),
          vis <- ~w(secret public public_verified),
          {variant, key, headers, user} <- variants do
        flush_invoked()
        conn = call(:get, "/c/v1/compute/#{scope}_#{vis}", key, headers)
        want = expected(scope, vis, variant)
        assert status(conn) == want, "#{scope}_#{vis} #{variant}"

        if want == 200,
          do: assert(get_in(body(conn), ["value", "user", "appId"]) == user),
          else: refute_received({:invoked, _, _, _})
      end

      assert {401, "unauthenticated"} == status(call(:get, "/c/v1/compute/global_public", nil))

      # an undefined key is secret: computed for an sk, missing for a pk
      install!(c, %{"computed.compute:adhoc" => [h("a", "scv_val:a")]})
      flush_invoked()
      assert {404, "not_found"} == status(call(:get, "/c/v1/compute/adhoc", c.pk))
      refute_received {:invoked, _, _, _}
      assert 200 == status(call(:get, "/c/v1/compute/adhoc", c.sk))
    end

    test "user isolation: one user's value is never served to another", c do
      install!(c, %{"computed.compute:user_public" => [h("a", "scv_val:a")]})
      read = fn user -> body(call(:get, "/c/v1/compute/user_public", c.pk, token(c, user))) end

      assert read.("alice")["value"]["user"]["appId"] == "alice"
      assert read.("bob")["value"]["user"]["appId"] == "bob"
      assert_received {:invoked, _, %{"user" => %{"appId" => "alice"}}, _}
      assert_received {:invoked, _, %{"user" => %{"appId" => "bob"}}, _}

      assert %{"appId" => "alice", "id" => id, "verified" => true} =
               read.("alice")["value"]["user"]

      assert id == Ket.ID.derive_user(c.env, :app_user, "alice")

      refute_received {:invoked, _, _, _}
    end

    test "params limits", c do
      install!(c, %{"computed.compute:global_public" => [h("a", "scv_val:a")]})
      many = Enum.map_join(1..33, "&", &"p#{&1}=1")

      for q <- [many, "a[b]=1", "q=" <> String.duplicate("x", 4100)] do
        assert {400, "invalid_input"} ==
                 status(call(:get, "/c/v1/compute/global_public?" <> q, c.sk))
      end

      refute_received {:invoked, _, _, _}
    end
  end

  # the compute auth matrix: the /c/v1 read matrix, plus a user-scoped key needs a verified user
  defp expected(scope, vis, variant) do
    cond do
      vis == "secret" and variant != :sk -> {404, "not_found"}
      scope == "user" and variant in [:sk, :pk, :pk_bad_token] -> {403, "identity_unverified"}
      vis == "public_verified" and variant in [:pk, :pk_bad_token] -> {403, "identity_unverified"}
      true -> 200
    end
  end

  describe "ANY /c/v1/fn/{script}/{path}" do
    test "route matching: method, literal over param, params, script scoping; no route is 404",
         c do
      install!(c, %{
        "http.route:GET /items/:id" => [
          h("shop", "scv_echo:id", %{auth: :pk}),
          h("other", "scv_echo:other", %{auth: :pk})
        ],
        "http.route:GET /items/new" => [h("shop", "scv_echo:new", %{auth: :pk})],
        "http.route:POST /items" => [h("shop", "scv_echo:post", %{auth: :pk})],
        "http.route:GET /a/:x/b/:y" => [h("shop", "scv_echo:ab", %{auth: :pk})]
      })

      for {method, path, want, params} <- [
            {:get, "/c/v1/fn/shop/items/42", "scv_echo:id", %{"id" => "42"}},
            {:get, "/c/v1/fn/shop/items/new", "scv_echo:new", %{}},
            {:post, "/c/v1/fn/shop/items", "scv_echo:post", %{}},
            {:get, "/c/v1/fn/other/items/7", "scv_echo:other", %{"id" => "7"}},
            {:get, "/c/v1/fn/shop/a/1/b/two%20x", "scv_echo:ab", %{"x" => "1", "y" => "two x"}}
          ] do
        conn = call(method, path, c.pk)
        assert conn.status == 200, path
        assert body(conn)["params"] == params
        assert_received {:invoked, ^want, _, _}
        refute_received {:invoked, _, _, _}
      end

      # another method on a matching path is 405 with the methods the caller may use
      conn = call(:delete, "/c/v1/fn/shop/items/42", c.sk)
      assert {405, "method_not_allowed"} == status(conn)
      assert get_resp_header(conn, "allow") == ["GET, HEAD"]

      for {method, path} <- [
            {:get, "/c/v1/fn/shop/nope"},
            {:get, "/c/v1/fn/shop/items/1/extra"},
            {:get, "/c/v1/fn/shop"},
            {:get, "/c/v1/fn/ghost/items/1"}
          ] do
        assert {404, "not_found"} == status(call(method, path, c.sk)), path
      end

      refute_received {:invoked, _, _, _}
    end

    test "branch routing: auth is the routed branch handler's declaration, not the env set's",
         c do
      sys = %Actor{kind: :system, id: "system"}

      {:ok, _} =
        Store.create(
          c.prj,
          %{
            key: "pay-route",
            name: "pay-route",
            value_type: "branch",
            branch_scope: ["pay"],
            branch_priority: 1,
            variants: [%{key: "off", value: nil}, %{key: "on", value: "v2"}]
          },
          sys
        )

      {:ok, _} =
        Store.patch(
          c.env,
          "pay-route",
          %{enabled: true, default_serve: %{"variant" => "on"}},
          sys
        )

      Snapshot.recheck()
      hook = "http.route:GET /pay"

      :ok =
        Dispatch.install(c.env, %{
          version: System.unique_integer([:positive, :monotonic]) + 1_000_000_000,
          project_id: c.prj,
          org_id: "org_t",
          hooks: %{hook => [h("pay", "scv_echo:env", %{auth: :pk})]},
          routing: %{
            hook => %{
              "pay" => %{
                flags: ["pay-route"],
                branches: %{"v2" => h("pay", "scv_echo:v2", %{auth: :sk})}
              }
            }
          }
        })

      # the pk caller is routed to v2, whose route is sk-only: invisible to a pk
      assert {404, "not_found"} == status(call(:get, "/c/v1/fn/pay/pay", c.pk))
      refute_received {:invoked, _, _, _}

      conn = call(:get, "/c/v1/fn/pay/pay", c.sk)
      assert conn.status == 200, conn.resp_body
      assert_received {:invoked, "scv_echo:v2", _, _}
    end

    test "the request ctx: method, path, query, header allowlist, body, auth and user", c do
      install!(c, %{"http.route:POST /items" => [h("shop", "scv_echo:post", %{auth: :pk})]})

      headers =
        [{"x-custom", "1"}, {"cookie", "s=1"}, {"content-type", "application/json"}] ++
          token(c, "alice")

      conn = call(:post, "/c/v1/fn/shop/items?a=1&a=2", c.pk, headers, ~s({"n":1}))
      assert conn.status == 200
      assert get_resp_header(conn, "content-type") == ["application/json"]
      ctx = body(conn)

      assert %{"method" => "POST", "path" => "/items", "body" => ~s({"n":1}), "headers" => hs} =
               ctx["request"]

      assert hs == %{"x-custom" => "1", "content-type" => "application/json"}
      assert ctx["query"] == "a=1&a=2"
      assert %{"kind" => "pk", "keyId" => "key_" <> _} = ctx["auth"]
      assert ctx["user"]["appId"] == "alice"

      # a non-UTF-8 body travels as base64
      conn = call(:post, "/c/v1/fn/shop/items", c.pk, [], <<255, 0, 1>>)
      assert body(conn)["request"]["body_base64"] == Base.encode64(<<255, 0, 1>>)
    end

    test "response: status, header allowlist, content type; limits and failures are 500 script_error",
         c do
      install!(c, %{
        "http.route:GET /hdrs" => [h("shop", "scv_hdrs:1", %{auth: :pk})],
        "http.route:GET /big" => [h("shop", "scv_big:1", %{auth: :pk})],
        "http.route:GET /bad" => [h("shop", "scv_bad:1", %{auth: :pk})],
        "http.route:GET /throw" => [h("shop", "scv_throw:1", %{auth: :pk})],
        "http.route:GET /slow" => [h("shop", "scv_slow:1", %{auth: :pk, timeout_ms: 50})],
        "http.route:GET /none" => [h("shop", "scv_nil:1", %{auth: :pk})],
        "http.route:POST /in" => [h("shop", "scv_echo:1", %{auth: :pk})]
      })

      conn = call(:get, "/c/v1/fn/shop/hdrs", c.pk)
      assert {conn.status, conn.resp_body} == {201, "hi"}
      assert get_resp_header(conn, "x-ok") == ["1"]
      assert get_resp_header(conn, "cache-control") == ["no-store"]
      assert get_resp_header(conn, "content-type") == ["text/plain; charset=utf-8"]
      assert get_resp_header(conn, "access-control-allow-origin") == ["*"]

      for name <- ~w(set-cookie connection transfer-encoding x-bad),
          do: assert(get_resp_header(conn, name) == [], name)

      for {path, why} <- [
            {"big", "invalid_result"},
            {"bad", "invalid_result"},
            {"throw", "error"},
            {"slow", "timeout"}
          ] do
        conn = call(:get, "/c/v1/fn/shop/" <> path, c.pk)

        assert {500, %{"code" => "script_error", "details" => %{"status" => ^why}}} =
                 {conn.status, body(conn)},
               path

        assert ["application/problem+json" <> _] = get_resp_header(conn, "content-type")
      end

      assert call(:get, "/c/v1/fn/shop/none", c.pk).status == 204

      flush_invoked()
      big = String.duplicate("a", 128 * 1024 + 1)
      assert {413, "payload_too_large"} == status(call(:post, "/c/v1/fn/shop/in", c.pk, [], big))
      refute_received {:invoked, _, _, _}
    end

    test "auth per route: sk by default (hidden from a pk), pk_verified needs a token", c do
      install!(c, %{
        "http.route:GET /sk" => [h("shop", "scv_echo:sk")],
        "http.route:GET /v" => [h("shop", "scv_echo:v", %{auth: :pk_verified})]
      })

      assert {404, "not_found"} == status(call(:get, "/c/v1/fn/shop/sk", c.pk))
      assert 200 == status(call(:get, "/c/v1/fn/shop/sk", c.sk))
      assert {401, "unauthenticated"} == status(call(:get, "/c/v1/fn/shop/sk", nil))

      assert {403, "identity_unverified"} == status(call(:get, "/c/v1/fn/shop/v", c.pk))

      assert {403, "identity_unverified"} ==
               status(call(:get, "/c/v1/fn/shop/v", c.pk, [{"ket-user-token", "garbage"}]))

      conn = call(:get, "/c/v1/fn/shop/v", c.pk, token(c, "alice"))
      assert body(conn)["user"]["appId"] == "alice"
      assert 200 == status(call(:get, "/c/v1/fn/shop/v", c.sk))
    end

    test "HEAD runs the GET route without a body; 405 never reveals an sk-only route to a pk",
         c do
      install!(c, %{
        "http.route:GET /h" => [h("shop", "scv_echo:h", %{auth: :pk})],
        "http.route:POST /h" => [h("shop", "scv_echo:p", %{auth: :pk})],
        "http.route:GET /secret" => [h("shop", "scv_echo:s")]
      })

      conn = call(:head, "/c/v1/fn/shop/h", c.pk)
      assert conn.status == 200 and conn.resp_body == ""
      assert_received {:invoked, "scv_echo:h", %{"request" => %{"method" => "HEAD"}}, _}

      conn = call(:put, "/c/v1/fn/shop/h", c.pk)
      assert {405, "method_not_allowed"} == status(conn)
      assert get_resp_header(conn, "allow") == ["GET, HEAD, POST"]

      assert {404, "not_found"} == status(call(:post, "/c/v1/fn/shop/secret", c.pk))
      assert {405, _} = status(call(:post, "/c/v1/fn/shop/secret", c.sk))
      refute_received {:invoked, _, _, _}
    end

    test "binary bodies both ways: body_base64 in the ctx and in the result", c do
      install!(c, %{"http.route:POST /bin" => [h("shop", "scv_b64:1", %{auth: :pk})]})
      conn = call(:post, "/c/v1/fn/shop/bin", c.pk, [], <<255, 0>>)
      assert conn.status == 200 and conn.resp_body == <<0, 1, 2>>
      assert get_resp_header(conn, "content-type") == ["application/octet-stream"]

      assert_received {:invoked, "scv_b64:1",
                       %{
                         "request" => %{
                           "body_base64" => "/wA=",
                           "url" => "http://www.example.com/c/v1/fn/shop/bin"
                         }
                       }, _}
    end

    test "route CORS: the listed Origin is echoed with vary; others get no CORS grant", c do
      cors = %{origins: ["https://app.example"], credentials: true, expose: ["x-total"]}
      install!(c, %{"http.route:GET /c" => [h("shop", "scv_echo:c", %{auth: :pk, cors: cors})]})

      ok = call(:get, "/c/v1/fn/shop/c", c.pk, [{"origin", "https://app.example"}])
      assert ok.status == 200
      assert get_resp_header(ok, "access-control-allow-origin") == ["https://app.example"]
      assert get_resp_header(ok, "access-control-allow-credentials") == ["true"]
      assert get_resp_header(ok, "access-control-expose-headers") == ["x-total"]
      assert "origin" in get_resp_header(ok, "vary")

      evil = call(:get, "/c/v1/fn/shop/c", c.pk, [{"origin", "https://evil.example"}])
      assert evil.status == 200
      assert get_resp_header(evil, "access-control-allow-origin") == []

      # a route without cors keeps the edge's *
      install!(c, %{"http.route:GET /open" => [h("shop", "scv_echo:o", %{auth: :pk})]})
      open = call(:get, "/c/v1/fn/shop/open", c.pk, [{"origin", "https://evil.example"}])
      assert get_resp_header(open, "access-control-allow-origin") == ["*"]
    end

    test "a route's rate limit: per IP by default, per key or per verified user", c do
      install!(c, %{
        "http.route:GET /ip" => [
          h("shop", "scv_echo:ip", %{auth: :pk, rate_limit: %{rate: 1, burst: 1}})
        ],
        "http.route:GET /user" => [
          h("shop", "scv_echo:u", %{auth: :pk, rate_limit: %{rate: 1, burst: 1, by: :user}})
        ]
      })

      assert 200 == status(call(:get, "/c/v1/fn/shop/ip", c.pk))
      conn = call(:get, "/c/v1/fn/shop/ip", c.sk)
      assert {429, "rate_limited"} == status(conn)
      assert [_] = get_resp_header(conn, "retry-after")

      assert 200 == status(call(:get, "/c/v1/fn/shop/user", c.pk, token(c, "alice")))
      assert 200 == status(call(:get, "/c/v1/fn/shop/user", c.pk, token(c, "bob")))
      assert {429, _} = status(call(:get, "/c/v1/fn/shop/user", c.pk, token(c, "alice")))
    end

    test "ctx.user is the HookUser snapshot: profile props and counts, flag overrides", c do
      install!(c, %{"http.route:GET /me" => [h("shop", "scv_echo:me", %{auth: :pk_verified})]})
      alice = Ket.ID.derive_user(c.env, :app_user, "alice")
      {:ok, _} = Ket.UserKV.put_reserved(c.env, alice, "$flags.beta", %{"variant" => "on"})

      {:ok, _} =
        Ket.UserKV.put_reserved(c.env, alice, "$flags.old", %{
          "variant" => "x",
          "expiresAt" => System.os_time(:millisecond) - 1
        })

      user = body(call(:get, "/c/v1/fn/shop/me", c.pk, token(c, "alice")))["user"]

      assert %{
               "id" => ^alice,
               "appId" => "alice",
               "verified" => true,
               "flags" => %{"beta" => "on"}
             } = user

      assert is_boolean(user["propsLoaded"]) and is_map(user["props"]) and is_map(user["counts"])
    end

    test "a dripped body is cut off at the body deadline and its in-flight slot released", c do
      install!(c, %{"http.route:POST /drip" => [h("shop", "scv_echo:drip", %{auth: :pk})]})

      Application.put_env(
        :ket,
        :ingest,
        Keyword.put(Application.get_env(:ket, :ingest, []), :body_deadline_ms, 200)
      )

      pid =
        start_supervised!(KetWeb.PathDispatch.child_spec(port: 0, roles: [:edge], acceptors: 2))

      {:ok, {_, port}} = ThousandIsland.listener_info(pid)
      {:ok, s} = :gen_tcp.connect(~c"127.0.0.1", port, [:binary, active: false])

      :ok =
        :gen_tcp.send(
          s,
          "POST /c/v1/fn/shop/drip HTTP/1.1\r\nhost: x\r\nauthorization: Bearer #{c.pk}\r\n" <>
            "transfer-encoding: chunked\r\n\r\n"
        )

      closed =
        Enum.find_value(1..100, fn _ ->
          _ = :gen_tcp.send(s, "1\r\na\r\n")
          match?({:error, :closed}, :gen_tcp.recv(s, 0, 50))
        end)

      assert closed
      assert Inflight.inflight() == 0
      refute_received {:invoked, "scv_echo:drip", _, _}
    end

    test "CORS preflight reflects the Origin and the requested headers on script routes" do
      conn =
        call(:options, "/c/v1/fn/shop/items", nil, [
          {"origin", "https://app.example"},
          {"access-control-request-headers", "authorization, x-client-version"}
        ])

      assert conn.status == 204
      assert get_resp_header(conn, "access-control-allow-origin") == ["https://app.example"]
      assert get_resp_header(conn, "access-control-allow-credentials") == ["true"]

      assert get_resp_header(conn, "access-control-allow-headers") == [
               "authorization, x-client-version"
             ]
    end

    test "CORS preflight allows every route method" do
      conn = call(:options, "/c/v1/fn/shop/items", nil)
      assert conn.status == 204
      assert [methods] = get_resp_header(conn, "access-control-allow-methods")
      for m <- ~w(GET POST PUT PATCH DELETE), do: assert(methods =~ m)
    end
  end

  describe "compute extras" do
    test "a parameterless result is written through: /c/v1/values and Ket.Computed see it", c do
      install!(c, %{"computed.compute:global_public" => [h("a", "scv_val:a", %{ttl_ms: 30_000})]})
      Phoenix.PubSub.subscribe(Ket.PubSub, Computed.topic(c.env))

      assert 200 == status(call(:get, "/c/v1/compute/global_public", c.pk))
      assert_receive {:computed_changed, %{key: "global_public", version: v}}

      assert {:ok, %{value: %{"k" => "scv_val:a"}, version: ^v, expires_at: %DateTime{}}} =
               Computed.get(c.env, "global_public")

      assert %{"value" => %{"k" => "scv_val:a"}} =
               body(call(:get, "/c/v1/values/global_public", c.pk))

      # with params it is not the key's value: nothing is written
      assert 200 == status(call(:get, "/c/v1/compute/global_public?x=1", c.pk))
      refute_receive {:computed_changed, _}, 50

      # a user-scoped key is written for its verified user only
      install!(c, %{"computed.compute:user_public" => [h("a", "scv_val:a")]})
      assert 200 == status(call(:get, "/c/v1/compute/user_public", c.pk, token(c, "alice")))
      alice = Ket.ID.derive_user(c.env, :app_user, "alice")

      assert {:ok, %{value: %{"user" => %{"appId" => "alice"}}}} =
               Computed.get(c.env, "user_public", alice)
    end

    test "no result is remembered for a few seconds (negative caching)", c do
      install!(c, %{"computed.compute:global_public" => [h("a", "scv_nil:a")]})
      assert {404, "not_found"} == status(call(:get, "/c/v1/compute/global_public?q=1", c.pk))
      assert_received {:invoked, "scv_nil:a", _, _}
      assert {404, "not_found"} == status(call(:get, "/c/v1/compute/global_public?q=1", c.pk))
      refute_received {:invoked, _, _, _}
    end

    test "POST /c/v1/compute:batch computes each item, in order, with per-item errors", c do
      install!(c, %{
        "computed.compute:global_public" => [h("a", "scv_val:a")],
        "computed.compute:global_secret" => [h("b", "scv_val:b")]
      })

      items = [
        %{key: "global_public", params: %{"sku" => "1"}},
        %{key: "global_secret"},
        %{key: "global_public", params: %{"sku" => "2"}}
      ]

      conn = call(:post, "/c/v1/compute:batch", c.pk, [], Jason.encode!(%{items: items}))
      assert conn.status == 200

      assert [
               %{
                 "key" => "global_public",
                 "params" => %{"sku" => "1"},
                 "value" => %{"k" => "scv_val:a"},
                 "stale" => false
               },
               %{"key" => "global_secret", "error" => %{"code" => "not_found"}},
               %{"params" => %{"sku" => "2"}, "value" => %{"params" => %{"sku" => "2"}}}
             ] = body(conn)["items"]

      # the sk reads the secret key
      conn =
        call(
          :post,
          "/c/v1/compute:batch",
          c.sk,
          [],
          Jason.encode!(%{items: [%{key: "global_secret"}]})
        )

      assert [%{"value" => %{"k" => "scv_val:b"}}] = body(conn)["items"]

      for bad <- [
            %{items: []},
            %{items: List.duplicate(%{key: "k"}, 21)},
            %{items: [%{key: 1}]},
            %{nope: 1}
          ] do
        assert {400, "invalid_input"} ==
                 status(call(:post, "/c/v1/compute:batch", c.pk, [], Jason.encode!(bad)))
      end
    end

    test "a stream subscribing to a missing value with compute handlers computes it and pushes it",
         c do
      install!(c, %{"computed.compute:global_public" => [h("a", "scv_val:a")]})
      Phoenix.PubSub.subscribe(Ket.PubSub, Computed.topic(c.env))
      assert :ok = Compute.refresh(c.env, "global_public", nil)
      assert_receive {:invoked, "scv_val:a", %{"params" => %{}}, _}, 2_000
      assert_receive {:computed_changed, %{key: "global_public"}}, 2_000

      # the wrong scope (a user for a global key) or no handlers: nothing runs
      assert :ok = Compute.refresh(c.env, "global_public", "alice")
      assert :ok = Compute.refresh(c.env, "user_public", nil)
      refute_receive {:invoked, _, _, _}, 100
    end
  end

  test "admission: the in-flight bound and the key's rate bucket apply to both", c do
    install!(c, %{
      "computed.compute:global_public" => [h("a", "scv_val:a")],
      "http.route:GET /x" => [h("shop", "scv_echo:x", %{auth: :pk})]
    })

    put_ingest(:max_inflight, 0)

    for path <- ["/c/v1/compute/global_public", "/c/v1/fn/shop/x"] do
      conn = call(:get, path, c.pk)
      assert {503, "unavailable"} == status(conn)
      assert get_resp_header(conn, "retry-after") == ["1"]
    end

    refute_received {:invoked, _, _, _}
    put_ingest(:max_inflight, 4096)
    put_ingest(:rates, %{pk: {1, 1}})
    assert 200 == status(call(:get, "/c/v1/fn/shop/x", c.pk))
    conn = call(:get, "/c/v1/fn/shop/x", c.pk)
    assert {429, "rate_limited"} == status(conn)
    assert [_] = get_resp_header(conn, "retry-after")
  end
end
