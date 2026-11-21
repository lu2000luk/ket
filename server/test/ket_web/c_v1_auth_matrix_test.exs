defmodule KetWeb.CV1AuthMatrixTest do
  # 02 §11.2: every /c/v1 route × {no key, pk, pk + token, pk + bad token, sk}, plus ETag polling (02 §11.3).
  # Shares the key and computed caches of the node: not async.
  use Ket.RepoCase, async: false

  import Plug.Conn
  import Plug.Test

  alias Ket.{Actor, Computed, Keys, Tenancy, UserKV}
  alias Ket.Fixtures.UserToken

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

  @script %Actor{kind: :script, id: "scv_test"}

  setup do
    Application.put_env(:ket, Ket.Computed.Auth, verifier: Verifier)
    on_exit(fn -> Application.delete_env(:ket, Ket.Computed.Auth) end)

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
    alice = Ket.ID.derive_user(env.id, :app_user, "alice")

    for scope <- ~w(global user), vis <- ~w(secret public public_verified) do
      key = "#{scope}_#{vis}"
      {:ok, _} = Computed.define(prj.id, %{key: key, scope: scope, visibility: vis})
      opts = if scope == "user", do: [user_id: alice], else: []
      {:ok, _} = Computed.put(@script, env.id, key, "v:#{key}", opts)
    end

    {:ok, _} = UserKV.set(@script, env.id, alice, "plan", "pro")

    %{org: org.id, env_struct: env, env: env.id, prj: prj.id, pk: pk, sk: sk, alice: alice}
  end

  defp call(method, path, key, headers \\ [], body \\ "") do
    headers = if key, do: [{"authorization", "Bearer " <> key} | headers], else: headers

    headers
    |> Enum.reduce(conn(method, path, body), fn {k, v}, c -> put_req_header(c, k, v) end)
    |> KetWeb.PathDispatch.call(KetWeb.PathDispatch.init([]))
  end

  defp body(%{resp_body: ""}), do: nil
  defp body(conn), do: Jason.decode!(conn.resp_body)

  # the auth variants of a pk request: {name, key, extra headers}
  defp variants(c) do
    [
      {:pk, c.pk, []},
      {:pk_token, c.pk, [{"ket-user-token", "ok:#{c.env}:alice"}]},
      {:pk_bad_token, c.pk, [{"ket-user-token", "garbage"}]},
      {:pk_other_user, c.pk, [{"ket-user-token", "ok:#{c.env}:bob"}]},
      {:sk, c.sk, []}
    ]
  end

  # expected status per visibility and variant; a global public_verified value takes a valid token of any user
  defp expected(scope, vis, variant) do
    case {vis, variant} do
      {_, :sk} -> 200
      {"public", _} -> 200
      # a pk reads a secret key like an undefined one, so secret key names do not leak
      {"secret", _} -> :hidden
      {"public_verified", :pk_token} -> 200
      {"public_verified", :pk_other_user} when scope == "global" -> 200
      {"public_verified", _} -> {403, "identity_unverified"}
    end
  end

  defp status(conn) do
    case conn.status do
      200 -> 200
      s -> {s, body(conn)["code"]}
    end
  end

  test "no key, a bad key and a key of another kind are 401", c do
    {:ok, vk, _} = Keys.issue(%{kind: :vk, org_id: c.org, env_id: c.env, name: "vk"})

    for key <- [nil, "ket_sk_nope", vk],
        path <- ["/c/v1/values/global_public", "/c/v1/users/alice/kv?keys=plan"] do
      assert {401, "unauthenticated"} == status(call(:get, path, key)), "#{inspect(key)} #{path}"
    end
  end

  test "GET /c/v1/values/{key}", c do
    for vis <- ~w(secret public public_verified), {variant, key, headers} <- variants(c) do
      conn = call(:get, "/c/v1/values/global_#{vis}", key, headers)
      want = with :hidden <- expected("global", vis, variant), do: {404, "not_found"}
      assert status(conn) == want, "#{vis} #{variant}"

      if conn.status == 200,
        do: assert(%{"value" => "v:global_" <> _, "version" => 1} = body(conn))
    end

    # a user key on the global route, an unknown key, a missing value
    assert {404, "not_found"} == status(call(:get, "/c/v1/values/user_public", c.sk))
    assert {404, "not_found"} == status(call(:get, "/c/v1/values/nope", c.sk))
    {:ok, true} = Computed.delete(@script, c.env, "global_public")
    assert {404, "not_found"} == status(call(:get, "/c/v1/values/global_public", c.pk))
  end

  test "GET /c/v1/users/{app_user_id}/values", c do
    for vis <- ~w(secret public public_verified), {variant, key, headers} <- variants(c) do
      conn = call(:get, "/c/v1/users/alice/values?keys=user_#{vis},undefined", key, headers)
      want = expected("user", vis, variant)

      if want == :hidden do
        assert %{"user_secret" => nil, "undefined" => nil} == body(conn)["values"]
      else
        assert status(conn) == want, "#{vis} #{variant}"
      end

      if conn.status == 200 and want != :hidden do
        assert body(conn)["values"] == %{
                 "user_#{vis}" => body(conn)["values"]["user_#{vis}"],
                 "undefined" => nil
               }

        assert %{"value" => "v:user_" <> _, "version" => 1} = body(conn)["values"]["user_#{vis}"]
      end
    end

    # bob has no value; a global key in a user read is null
    assert %{"values" => %{"user_public" => nil, "global_public" => nil}} =
             body(call(:get, "/c/v1/users/bob/values?keys=user_public,global_public", c.pk))

    # one unreadable key fails the whole read
    assert {403, "identity_unverified"} ==
             status(
               call(:get, "/c/v1/users/alice/values?keys=user_public,user_public_verified", c.pk)
             )

    # a pk cannot tell a secret key from an undefined one
    assert {404, "not_found"} == status(call(:get, "/c/v1/values/global_secret", c.pk))
    assert {404, "not_found"} == status(call(:get, "/c/v1/values/undefined", c.pk))

    assert {400, "invalid_input"} == status(call(:get, "/c/v1/users/alice/values", c.sk))
    many = Enum.map_join(1..101, ",", &"k#{&1}")

    assert {400, "invalid_input"} ==
             status(call(:get, "/c/v1/users/alice/values?keys=#{many}", c.sk))
  end

  test "POST /c/v1/values:batch_get", c do
    for vis <- ~w(secret public public_verified), {variant, key, headers} <- variants(c) do
      items = %{items: [%{key: "user_#{vis}", user: "alice"}, %{key: "global_public"}]}
      conn = call(:post, "/c/v1/values:batch_get", key, headers, Jason.encode!(items))
      want = expected("user", vis, variant)

      if want == :hidden do
        assert [
                 %{"key" => "user_secret", "value" => nil, "version" => nil},
                 %{"value" => "v:global_public"}
               ] =
                 body(conn)["items"]
      else
        assert status(conn) == want, "#{vis} #{variant}"
      end

      if conn.status == 200 and want != :hidden do
        assert %{
                 "items" => [
                   %{
                     "key" => "user_" <> _,
                     "user" => "alice",
                     "value" => "v:user_" <> _,
                     "version" => 1
                   },
                   %{"key" => "global_public", "user" => nil, "value" => "v:global_public"}
                 ]
               } = body(conn)
      end
    end

    for bad <- [
          "[]",
          ~s({"items": []}),
          ~s({"items": [{"key": 1}]}),
          ~s({"items": [{"key": "a", "x": 1}]}),
          "nope"
        ] do
      assert {400, "invalid_input"} ==
               status(call(:post, "/c/v1/values:batch_get", c.sk, [], bad)),
             bad
    end
  end

  test "GET and PUT /c/v1/users/{app_user_id}/kv: secret key only", c do
    for {variant, key, headers} <- variants(c), variant != :sk do
      assert {403, "forbidden"} ==
               status(call(:get, "/c/v1/users/alice/kv?keys=plan", key, headers))

      assert {403, "forbidden"} ==
               status(call(:put, "/c/v1/users/alice/kv/plan", key, headers, ~s({"value": 1})))
    end

    assert %{
             "values" => %{
               "plan" => %{"value" => "pro", "version" => v},
               "$flags.x" => nil,
               "nope" => nil
             }
           } =
             body(call(:get, "/c/v1/users/alice/kv?keys=plan,$flags.x,nope", c.sk))

    put =
      call(
        :put,
        "/c/v1/users/alice/kv/plan",
        c.sk,
        [{"if-match", ~s("#{v}")}],
        ~s({"value": "max"})
      )

    assert %{"key" => "plan", "value" => "max", "version" => v2} = body(put)
    assert get_resp_header(put, "etag") == [~s("#{v2}")]
    assert {:ok, %{value: "max"}} = UserKV.get(c.env, c.alice, "plan")

    # stale If-Match, reserved key, bad body
    assert {409, "conflict"} ==
             status(
               call(
                 :put,
                 "/c/v1/users/alice/kv/plan",
                 c.sk,
                 [{"if-match", "#{v}"}],
                 ~s({"value": 1})
               )
             )

    assert {400, "invalid_input"} ==
             status(call(:put, "/c/v1/users/alice/kv/$x", c.sk, [], ~s({"value": 1})))

    assert {400, "invalid_input"} ==
             status(call(:put, "/c/v1/users/alice/kv/plan", c.sk, [], ~s({"v": 1})))
  end

  test "the default verifier accepts a real Ket user token", c do
    Application.delete_env(:ket, Ket.Computed.Auth)
    path = "/c/v1/users/alice/values?keys=user_public_verified"
    token = fn sub -> [{"ket-user-token", UserToken.mint(c.env_struct, sub)}] end

    assert 200 == status(call(:get, path, c.pk, token.("alice")))
    assert {403, "identity_unverified"} == status(call(:get, path, c.pk, token.("bob")))

    assert {403, "identity_unverified"} ==
             status(call(:get, path, c.pk, [{"ket-user-token", "ok:#{c.env}:alice"}]))
  end

  test "a malformed percent-encoded path is a 404, not a crash", c do
    assert {404, "not_found"} == status(call(:get, "/c/v1/values/%zz", c.sk))
  end

  test "require_verified_identity off: a pk reads public_verified without a token", c do
    Application.delete_env(:ket, Ket.Computed.Auth)
    path = "/c/v1/users/alice/values?keys=user_public_verified"
    assert {403, "identity_unverified"} == status(call(:get, path, c.pk))

    {:ok, _} = Tenancy.set_require_verified_identity(c.env_struct, false)
    assert 200 == status(call(:get, path, c.pk))
    assert 200 == status(call(:get, "/c/v1/values/global_public_verified", c.pk))
  end

  test "unknown /c/v1 routes are 404", c do
    assert {404, "not_found"} == status(call(:get, "/c/v1/nope", c.sk))
    assert {404, "not_found"} == status(call(:delete, "/c/v1/values/global_public", c.sk))
  end

  describe "ETag polling" do
    test "a single value: strong version ETag, If-None-Match is a 304, a write changes it", c do
      conn = call(:get, "/c/v1/values/global_public", c.pk)
      assert get_resp_header(conn, "etag") == [~s("1")]
      assert get_resp_header(conn, "cache-control") == ["private, max-age=60"]

      for inm <- [~s("1"), ~s(W/"1"), ~s("0", "1"), "*"] do
        conn = call(:get, "/c/v1/values/global_public", c.pk, [{"if-none-match", inm}])
        assert {conn.status, conn.resp_body} == {304, ""}, inm
        assert get_resp_header(conn, "etag") == [~s("1")]
      end

      {:ok, _} = Computed.put(@script, c.env, "global_public", "new", ttl_ms: 10_000)
      conn = call(:get, "/c/v1/values/global_public", c.pk, [{"if-none-match", ~s("1")}])
      assert conn.status == 200
      assert %{"value" => "new", "version" => 2} = body(conn)
      assert get_resp_header(conn, "etag") == [~s("2")]
      assert ["private, max-age=" <> age] = get_resp_header(conn, "cache-control")
      assert String.to_integer(age) in 8..10
    end

    test "a list: the digest changes when a version or a key's presence changes", c do
      path = "/c/v1/users/alice/values?keys=user_public,later"
      [etag] = get_resp_header(call(:get, path, c.pk), "etag")

      assert {304, ""} ==
               then(call(:get, path, c.pk, [{"if-none-match", etag}]), &{&1.status, &1.resp_body})

      {:ok, _} = Computed.put(@script, c.env, "later", 1, user_id: c.alice, public: true)
      conn = call(:get, path, c.pk, [{"if-none-match", etag}])
      assert conn.status == 200
      [etag2] = get_resp_header(conn, "etag")
      assert etag2 != etag

      {:ok, _} = Computed.put(@script, c.env, "user_public", 2, user_id: c.alice)
      [etag3] = get_resp_header(call(:get, path, c.pk), "etag")
      refute etag3 in [etag, etag2]

      items = Jason.encode!(%{items: [%{key: "user_public", user: "alice"}]})
      [b] = get_resp_header(call(:post, "/c/v1/values:batch_get", c.pk, [], items), "etag")

      assert 304 ==
               call(:post, "/c/v1/values:batch_get", c.pk, [{"if-none-match", b}], items).status
    end
  end
end
