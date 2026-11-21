defmodule KetWeb.OFREPTest do
  # 05 §6.2: the OFREP routes through the real edge (KetWeb.PathDispatch -> KetWeb.Edge.Router), over the same
  # snapshot, key cache, rate table and in-memory WAL as /f/v1: not async.
  use Ket.RepoCase, async: false

  import Plug.Conn
  import Plug.Test

  alias Ket.{Actor, IngestWALMemory, Keys, Tenancy, UserKV}
  alias Ket.Fixtures.UserToken
  alias Ket.Flags.{Snapshot, Store}
  alias Ket.Ingest.RateLimit

  @sys %Actor{kind: :system}

  setup do
    {:ok, org} = Tenancy.create_org(%{slug: "acme", name: "Acme"})
    {:ok, prj} = Tenancy.create_project(%{org_id: org.id, slug: "app", name: "App"})
    settings = %{"consent" => %{"enforcement" => "trust_sdk"}}

    env = fn slug ->
      {:ok, e} =
        Tenancy.create_environment(%{
          project_id: prj.id,
          slug: slug,
          name: slug,
          kind: :production,
          settings: settings
        })

      e
    end

    {prod, stg} = {env.("prod"), env.("stg")}
    {:ok, pk, _} = Keys.issue(%{kind: :pk, org_id: org.id, env_id: prod.id, name: "pk"})
    {:ok, sk, _} = Keys.issue(%{kind: :sk, org_id: org.id, env_id: prod.id, name: "sk"})
    {:ok, stg_pk, _} = Keys.issue(%{kind: :pk, org_id: org.id, env_id: stg.id, name: "pk"})

    IngestWALMemory.reset()
    :ets.delete_all_objects(RateLimit.table())
    old_ingest = Application.get_env(:ket, :ingest)
    on_exit(fn -> Application.put_env(:ket, :ingest, old_ingest) end)

    %{org: org.id, prj: prj.id, env_struct: prod, env: prod.id, pk: pk, sk: sk, stg_pk: stg_pk}
  end

  defp create!(c, key, attrs \\ %{}) do
    {:ok, _} =
      Store.create(c.prj, Map.merge(%{key: key, name: key, value_type: "boolean"}, attrs), @sys)
  end

  defp put!(c, key, attrs), do: {:ok, _} = Store.update(c.env, key, attrs, @sys)

  defp post(path, key, body, headers \\ []) do
    headers = if key, do: [{"authorization", "Bearer " <> key} | headers], else: headers
    body = if is_binary(body), do: body, else: Jason.encode!(body)

    headers
    |> Enum.reduce(conn(:post, path, body), fn {k, v}, conn -> put_req_header(conn, k, v) end)
    |> KetWeb.PathDispatch.call(KetWeb.PathDispatch.init([]))
  end

  defp one(key, flag, ctx \\ %{}, headers \\ []),
    do: post("/ofrep/v1/evaluate/flags/" <> flag, key, %{context: ctx}, headers)

  defp bulk(key, ctx \\ %{}, headers \\ []),
    do: post("/ofrep/v1/evaluate/flags", key, %{context: ctx}, headers)

  defp res(conn), do: {conn.status, Jason.decode!(conn.resp_body)}

  defp ok!(conn) do
    assert conn.status == 200, conn.resp_body
    Jason.decode!(conn.resp_body)
  end

  defp by_key(conn), do: Map.new(ok!(conn)["flags"], &{&1["key"], &1})
  defp token(c, sub), do: [{"ket-user-token", UserToken.mint(c.env_struct, sub)}]

  defp exposed(env_id) do
    # WAL entries are `{event, columns}` once enriched
    for {^env_id, events} <- IngestWALMemory.appended(),
        entry <- events,
        ev = if(match?({_, %{}}, entry), do: elem(entry, 0), else: entry),
        do: Jason.decode!(elem(ev, 8))["$flag"]
  end

  defp put_ingest(key, value) do
    ingest = Application.get_env(:ket, :ingest) || []
    Application.put_env(:ket, :ingest, Keyword.put(ingest, key, value))
  end

  test "every value type, single and bulk (R-14), with OFREP reasons and Ket metadata", c do
    create!(c, "b")
    create!(c, "s", %{value_type: "string", variants: [%{key: "a", value: "A"}]})
    create!(c, "n", %{value_type: "number", variants: [%{key: "a", value: 1.5}]})
    create!(c, "i", %{value_type: "integer", variants: [%{key: "a", value: 3.0}]})
    create!(c, "j", %{value_type: "json", variants: [%{key: "a", value: %{"x" => [1]}}]})

    create!(c, "e", %{
      value_type: "enum",
      enum_values: ["small", "large"],
      variants: [%{key: "a", value: "small"}, %{key: "b", value: "large"}]
    })

    for k <- ~w(b s n i j e), do: {:ok, _} = Store.toggle(c.env, k, true, @sys)
    put!(c, "b", %{default_serve: %{"variant" => "on"}})
    put!(c, "e", %{rules: [%{"expr" => ~s(user.props.plan == "pro"), "serve" => "b"}]})

    # a plain OFREP attribute lands in user.props
    ctx = %{"targetingKey" => "u1", "plan" => "pro"}

    assert %{
             "key" => "b",
             "value" => true,
             "variant" => "on",
             "reason" => "UNKNOWN",
             "metadata" => %{"reason" => "DEFAULT", "fv" => 3, "id" => "flg_" <> _} = meta
           } = ok!(one(c.sk, "b", ctx))

    assert Enum.all?(Map.values(meta), &(is_binary(&1) or is_number(&1) or is_boolean(&1)))
    assert ok!(one(c.sk, "s", ctx))["value"] === "A"
    assert ok!(one(c.sk, "n", ctx))["value"] === 1.5
    i = one(c.sk, "i", ctx)
    assert ok!(i)["value"] === 3
    # an integer is a JSON number without a fraction on the wire
    assert i.resp_body =~ ~s("value":3) and not (i.resp_body =~ "3.0")
    assert ok!(one(c.sk, "j", ctx))["value"] == %{"x" => [1]}

    assert %{
             "value" => "large",
             "variant" => "b",
             "reason" => "TARGETING_MATCH",
             "metadata" => %{"ruleId" => "r1"} = em
           } = ok!(one(c.sk, "e", ctx))

    refute Map.has_key?(em, "enum")

    conn = bulk(c.sk, ctx)
    assert %{"flags" => flags, "metadata" => %{"version" => v}} = ok!(conn)
    assert is_integer(v)
    assert Enum.map(flags, & &1["key"]) == ~w(b e i j n s)
    f = by_key(conn)
    assert {f["i"]["value"], f["n"]["value"], f["e"]["value"]} === {3, 1.5, "large"}
    assert f["b"] == ok!(one(c.sk, "b", ctx))
  end

  test "a pk sees only client-visible flags; an invisible flag answers like a missing one", c do
    create!(c, "pub")
    create!(c, "hidden", %{client_visible: false})

    hidden = one(c.pk, "hidden")
    assert {404, %{"key" => "hidden", "errorCode" => "FLAG_NOT_FOUND"}} = res(hidden)
    nope = one(c.pk, "nope")
    assert nope.status == 404
    assert hidden.resp_body == String.replace(nope.resp_body, "nope", "hidden")
    assert ok!(one(c.sk, "hidden"))["reason"] == "DISABLED"
    assert Map.keys(by_key(bulk(c.pk))) == ["pub"]
    assert Map.keys(by_key(bulk(c.sk))) == ["hidden", "pub"]
  end

  test "identity (01 §4.7): targetingKey is user.appId; overrides need a token for it", c do
    create!(c, "ovr")
    {:ok, _} = Store.toggle(c.env, "ovr", true, @sys)
    put!(c, "ovr", %{allow_user_overrides: true})
    alice = Ket.ID.derive_user(c.env, :app_user, "alice")
    {:ok, _} = UserKV.put_reserved(c.env, alice, "$flags.ovr", %{"variant" => "on"})
    ctx = %{"targetingKey" => "alice"}

    for {name, key, headers, want} <- [
          {:pk, c.pk, [], :unverified},
          {:pk_token, c.pk, token(c, "alice"), :verified},
          {:pk_other_user, c.pk, token(c, "bob"), :unverified},
          {:sk, c.sk, [], :verified}
        ] do
      for r <- [ok!(one(key, "ovr", ctx, headers)), by_key(bulk(key, ctx, headers))["ovr"]] do
        case want do
          :verified ->
            assert %{"value" => true, "reason" => "TARGETING_MATCH"} = r, "#{name}"
            assert r["metadata"]["reasonDetail"] == "OVERRIDE", "#{name}"

          :unverified ->
            assert %{"value" => false, "reason" => "UNKNOWN"} = r, "#{name}"
            assert r["metadata"]["reason"] == "UNVERIFIED", "#{name}"
        end
      end
    end

    # targetingKey wins over a claimed user.appId
    spoof = %{"targetingKey" => "bob", "user" => %{"appId" => "alice"}}
    assert %{"value" => false} = ok!(one(c.pk, "ovr", spoof, token(c, "alice")))
  end

  test "error mapping", c do
    create!(c, "f")
    path = "/ofrep/v1/evaluate/flags/f"

    assert {401, %{"code" => "unauthenticated"}} = res(post(path, nil, %{context: %{}}))
    assert {401, _} = res(post(path, "ket_pk_nope", %{context: %{}}))
    assert {401, _} = res(post("/ofrep/v1/evaluate/flags", nil, %{context: %{}}))

    assert {400, %{"key" => "f", "errorCode" => "PARSE_ERROR"}} = res(post(path, c.sk, "nope"))

    assert {400, %{"errorCode" => "PARSE_ERROR"} = b} =
             res(post("/ofrep/v1/evaluate/flags", c.sk, "[]"))

    refute Map.has_key?(b, "key")

    for bad <- [[], "x", %{"targetingKey" => 5}, %{"user" => "x"}, %{"user" => %{"props" => 1}}] do
      assert {400, %{"key" => "f", "errorCode" => "INVALID_CONTEXT"}} =
               res(post(path, c.sk, %{context: bad})),
             inspect(bad)

      assert {400, %{"errorCode" => "INVALID_CONTEXT"}} =
               res(post("/ofrep/v1/evaluate/flags", c.sk, %{context: bad}))
    end

    # a missing context is the empty one; a missing targetingKey is fine
    assert ok!(post(path, c.sk, %{}))["reason"] == "DISABLED"
    assert {404, %{"errorCode" => "FLAG_NOT_FOUND"}} = res(one(c.sk, "nope"))
    # other methods and paths under /ofrep stay 404
    assert 404 == KetWeb.PathDispatch.call(conn(:get, path), KetWeb.PathDispatch.init([])).status

    put_ingest(:rates, %{flags_pk: {1, 1}})
    assert 200 == one(c.pk, "f").status
    conn = bulk(c.pk)
    assert {429, %{"code" => "rate_limited"}} = res(conn)
    assert [_] = get_resp_header(conn, "retry-after")
  end

  test "the key may come in x-api-key (OFREP's API-key scheme)", c do
    create!(c, "f")
    assert ok!(post("/ofrep/v1/evaluate/flags/f", nil, %{}, [{"x-api-key", c.sk}]))["key"] == "f"

    assert 401 ==
             post("/ofrep/v1/evaluate/flags/f", nil, %{}, [{"x-api-key", "ket_sk_nope"}]).status
  end

  test "bulk ETag and If-None-Match -> 304; it follows the results", c do
    create!(c, "f")
    ctx = %{"targetingKey" => "u1"}
    conn = bulk(c.pk, ctx)
    [etag] = get_resp_header(conn, "etag")
    assert get_resp_header(one(c.pk, "f", ctx), "etag") == []

    for inm <- [etag, "W/" <> etag, ~s("x", #{etag}), "*"] do
      conn = bulk(c.pk, ctx, [{"if-none-match", inm}])
      assert {conn.status, conn.resp_body} == {304, ""}, inm
      assert get_resp_header(conn, "etag") == [etag]
    end

    assert bulk(c.pk, ctx, [{"if-none-match", ~s("other")}]).status == 200

    {:ok, _} = Snapshot.payload(c.env)
    Phoenix.PubSub.subscribe(Ket.PubSub, Snapshot.topic(c.env))
    {:ok, _} = Store.toggle(c.env, "f", true, @sys)
    assert_receive {:flags_snapshot, _, _}, 2000

    conn = bulk(c.pk, ctx, [{"if-none-match", etag}])
    assert conn.status == 200
    assert get_resp_header(conn, "etag") != [etag]
  end

  test "exposures: a single evaluation records one, bulk none", c do
    create!(c, "a")
    create!(c, "b")
    ctx = %{"targetingKey" => "u1"}

    ok!(bulk(c.sk, ctx))
    assert exposed(c.env) == []
    ok!(one(c.sk, "a", ctx))
    assert exposed(c.env) == ["a"]
  end

  test "environments are isolated", c do
    create!(c, "f")
    {:ok, _} = Store.toggle(c.env, "f", true, @sys)
    put!(c, "f", %{default_serve: %{"variant" => "on"}})

    assert %{"value" => true} = ok!(one(c.pk, "f"))
    assert %{"value" => false, "reason" => "DISABLED"} = ok!(one(c.stg_pk, "f"))

    {:ok, other} = Tenancy.create_project(%{org_id: c.org, slug: "o", name: "O"})

    {:ok, oenv} =
      Tenancy.create_environment(%{project_id: other.id, slug: "p", name: "P", kind: :production})

    {:ok, opk, _} = Keys.issue(%{kind: :pk, org_id: c.org, env_id: oenv.id, name: "pk"})
    assert {404, %{"errorCode" => "FLAG_NOT_FOUND"}} = res(one(opk, "f"))
    assert ok!(bulk(opk))["flags"] == []
  end
end
