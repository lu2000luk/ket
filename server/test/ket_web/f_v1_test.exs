defmodule KetWeb.FV1Test do
  # 05 §6.2: /f/v1/evaluate, /rules, /exposures over the snapshot (§6.1), plus the flags.evaluate/explain Ops.
  # Shares the key cache, the flag snapshot, the edge ETS tables and the in-memory WAL of the node: not async.
  use Ket.RepoCase, async: false

  import Plug.Conn
  import Plug.Test

  alias Ket.{Actor, IngestWALMemory, Keys, Ops, Tenancy, UserKV}
  alias Ket.Fixtures.UserToken
  alias Ket.Flags.{Snapshot, Store}
  alias Ket.Ingest.{RateLimit, Rows}

  @sys %Actor{kind: :system}

  setup do
    {:ok, org} = Tenancy.create_org(%{slug: "acme", name: "Acme"})
    {:ok, prj} = Tenancy.create_project(%{org_id: org.id, slug: "app", name: "App"})
    # these suites test the flag path; consent enforcement has its own tests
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

    %{
      org: org.id,
      prj: prj.id,
      env_struct: prod,
      env: prod.id,
      stg: stg.id,
      pk: pk,
      sk: sk,
      stg_pk: stg_pk
    }
  end

  defp create!(c, key, attrs \\ %{}) do
    {:ok, _} =
      Store.create(c.prj, Map.merge(%{key: key, name: key, value_type: "boolean"}, attrs), @sys)
  end

  defp put!(c, key, attrs), do: {:ok, _} = Store.update(c.env, key, attrs, @sys)

  defp call(method, path, key, headers \\ [], body \\ "") do
    headers = if key, do: [{"authorization", "Bearer " <> key} | headers], else: headers

    headers
    |> Enum.reduce(conn(method, path, body), fn {k, v}, conn -> put_req_header(conn, k, v) end)
    |> KetWeb.PathDispatch.call(KetWeb.PathDispatch.init([]))
  end

  defp evaluate(key, body \\ %{}, headers \\ []),
    do: call(:post, "/f/v1/evaluate", key, headers, Jason.encode!(body))

  defp flags(key, body \\ %{}, headers \\ []) do
    conn = evaluate(key, body, headers)
    assert conn.status == 200, conn.resp_body
    Jason.decode!(conn.resp_body)["flags"]
  end

  defp alice(ctx \\ %{}), do: %{"context" => Map.merge(%{"user" => %{"appId" => "alice"}}, ctx)}
  defp token(c, sub), do: [{"ket-user-token", UserToken.mint(c.env_struct, sub)}]

  defp exposures(env_id) do
    # the WAL rows are `{event, enrichment columns}`
    for {^env_id, events} <- IngestWALMemory.appended(), {ev, _} <- events, do: ev
  end

  defp exposed_keys(env_id),
    do: env_id |> exposures() |> Enum.map(&Jason.decode!(elem(&1, 8))["$flag"]) |> Enum.sort()

  # loads the env's snapshot, runs `fun` (a store write) and waits for the reload it causes
  defp reloaded(env_id, fun) do
    {:ok, _} = Snapshot.payload(env_id)
    Phoenix.PubSub.subscribe(Ket.PubSub, Snapshot.topic(env_id))
    fun.()
    assert_receive {:flags_snapshot, ^env_id, version}, 2000
    Phoenix.PubSub.unsubscribe(Ket.PubSub, Snapshot.topic(env_id))
    version
  end

  test "store -> payload -> snapshot -> evaluate keeps every value type (R-14)", c do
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

    f = flags(c.sk, %{context: %{"user" => %{"appId" => "u1", "props" => %{"plan" => "pro"}}}})

    assert %{
             "value" => true,
             "variant" => "on",
             "reason" => "DEFAULT",
             "fv" => 3,
             "id" => "flg_" <> _
           } =
             f["b"]

    refute Map.has_key?(f["b"], "experimentId")

    # a json flag tracks no exposures by default (05 §9): the SDKs read `track: false` from the result
    assert f["j"]["track"] == false
    refute Map.has_key?(f["b"], "track")
    assert f["s"]["value"] === "A"
    assert f["n"]["value"] === 1.5
    # an integer flag stays an integer on the wire (3.0 was stored as 3)
    assert f["i"]["value"] === 3
    assert f["j"]["value"] == %{"x" => [1]}

    assert %{
             "value" => "large",
             "variant" => "b",
             "reason" => "TARGETING_MATCH",
             "ruleId" => "r1",
             "fv" => 3,
             "enum" => ["small", "large"]
           } = f["e"]

    assert flags(c.sk, %{keys: ["e"]})["e"]["value"] == "small"
    assert {:ok, %{payload: %{"flags" => sdk}}} = Snapshot.payload(c.env)
    assert %{"type" => "enum", "enum" => ["small", "large"]} = Enum.find(sdk, &(&1["key"] == "e"))
  end

  test "a pk sees only client_visible flags; an invisible key reads like an unknown one", c do
    create!(c, "pub")
    create!(c, "hidden", %{client_visible: false})

    assert Map.keys(flags(c.pk)) == ["pub"]
    assert Map.keys(flags(c.pk, %{keys: ["hidden", "nope", "pub"]})) == ["pub"]
    assert flags(c.pk, %{keys: ["hidden"]}) == %{}
    assert flags(c.pk, %{keys: ["hidden"]}) == flags(c.pk, %{keys: ["nope"]})
    assert Map.keys(flags(c.sk)) == ["hidden", "pub"]
    assert Map.keys(flags(c.sk, %{keys: ["hidden"]})) == ["hidden"]

    # SSR bootstrap: an sk asks for the client set and stays trusted; a pk cannot widen its set
    put!(c, "pub", %{allow_user_overrides: true})

    assert %{"pub" => %{"reason" => "DISABLED"}} =
             flags(c.sk, %{client_only: true, context: %{"user" => %{"appId" => "u"}}})

    assert Map.keys(flags(c.sk, %{client_only: true})) == ["pub"]
    assert Map.keys(flags(c.pk, %{client_only: false})) == ["pub"]
    assert {400, "invalid_input"} == status(evaluate(c.sk, %{client_only: "yes"}))
  end

  describe "identity (01 §4.7)" do
    setup c do
      create!(c, "local")
      create!(c, "ovr")
      create!(c, "geo")
      for k <- ~w(local ovr geo), do: {:ok, _} = Store.toggle(c.env, k, true, @sys)
      put!(c, "ovr", %{allow_user_overrides: true})
      put!(c, "geo", %{rules: [%{"expr" => ~s(geo.country == "IT"), "serve" => "on"}]})
      alice = Ket.ID.derive_user(c.env, :app_user, "alice")
      {:ok, _} = UserKV.put_reserved(c.env, alice, "$flags.ovr", %{"variant" => "on"})
      :ok
    end

    test "the auth matrix: overrides and server flags need a token for context.user.appId", c do
      variants = [
        {:pk, c.pk, [], :unverified},
        {:pk_token, c.pk, token(c, "alice"), :verified},
        {:pk_bad_token, c.pk, [{"ket-user-token", "garbage"}], :unverified},
        {:pk_other_user, c.pk, token(c, "bob"), :unverified},
        {:sk, c.sk, [], :verified}
      ]

      for {name, key, headers, want} <- variants do
        f = flags(key, alice(), headers)
        # a local flag is the same for everyone
        assert %{"value" => false, "reason" => "DEFAULT"} = f["local"], "#{name}"

        case want do
          :verified ->
            assert %{"value" => true, "reasonDetail" => "OVERRIDE"} = f["ovr"], "#{name}"
            assert %{"value" => false, "reason" => "DEFAULT"} = f["geo"], "#{name}"

          :unverified ->
            assert %{"value" => false, "variant" => "off", "reason" => "UNVERIFIED", "fv" => 3} =
                     f["ovr"],
                   "#{name}"

            assert %{"reason" => "UNVERIFIED"} = f["geo"], "#{name}"
        end
      end

      # no appId: nothing to verify against
      assert %{"reason" => "UNVERIFIED"} = flags(c.pk, %{}, token(c, "alice"))["ovr"]
    end

    test "a pk cannot supply server-only context (user.kv, user.id, geo)", c do
      spoof = %{
        "user" => %{
          "appId" => "bob",
          "id" => Ket.ID.derive_user(c.env, :app_user, "alice"),
          "kv" => %{"$flags.ovr" => %{"variant" => "on"}}
        },
        "geo" => %{"country" => "IT"}
      }

      f = flags(c.pk, %{context: spoof}, token(c, "bob"))
      assert %{"value" => false, "reason" => "DEFAULT"} = f["ovr"]
      assert %{"value" => false, "reason" => "DEFAULT"} = f["geo"]
      # a secret key is trusted with it
      assert %{"value" => true} = flags(c.sk, %{context: spoof})["geo"]
    end

    test "require_verified_identity off: a pk is trusted with the claimed appId", c do
      {:ok, _} = Tenancy.set_require_verified_identity(c.env_struct, false)
      assert %{"value" => true, "reasonDetail" => "OVERRIDE"} = flags(c.pk, alice())["ovr"]
    end

    test "an expired override is ignored", c do
      alice = Ket.ID.derive_user(c.env, :app_user, "alice")
      past = System.os_time(:millisecond) - 1000

      {:ok, _} =
        UserKV.put_reserved(c.env, alice, "$flags.ovr", %{"variant" => "on", "expiresAt" => past})

      assert %{"value" => false, "reason" => "DEFAULT"} = flags(c.sk, alice())["ovr"]
    end
  end

  test "propagation: a store write reaches evaluate and changes the rules etag", c do
    create!(c, "f")
    [etag] = get_resp_header(call(:get, "/f/v1/rules", c.sk), "etag")
    assert %{"value" => false} = flags(c.pk)["f"]

    version = reloaded(c.env, fn -> {:ok, _} = Store.toggle(c.env, "f", true, @sys) end)
    assert version == Tenancy.get_environment(c.env).config_version

    assert %{"version" => ^version, "flags" => %{"f" => %{"reason" => "DEFAULT"}}} =
             Jason.decode!(evaluate(c.pk).resp_body)

    put = fn -> put!(c, "f", %{default_serve: %{"variant" => "on"}}) end
    reloaded(c.env, put)
    assert %{"value" => true} = flags(c.pk)["f"]

    conn = call(:get, "/f/v1/rules", c.sk, [{"if-none-match", etag}])
    assert conn.status == 200
    assert get_resp_header(conn, "etag") != [etag]
  end

  test "GET /f/v1/rules: sk only, gzip, ETag and 304", c do
    create!(c, "f")
    create!(c, "srv", %{client_visible: false})
    put!(c, "srv", %{bucket_by: "usr"})

    assert {403, "forbidden"} == status(call(:get, "/f/v1/rules", c.pk))
    assert {401, "unauthenticated"} == status(call(:get, "/f/v1/rules", nil))

    conn = call(:get, "/f/v1/rules", c.sk)
    assert conn.status == 200
    assert get_resp_header(conn, "content-encoding") == ["gzip"]
    [etag] = get_resp_header(conn, "etag")
    p = conn.resp_body |> :zlib.gunzip() |> Jason.decode!()
    assert %{"v" => 1, "env" => env, "version" => _, "flags" => [f, srv]} = p
    assert env == c.env

    assert %{"key" => "f", "locality" => "local", "variants" => [["off", false], ["on", true]]} =
             f

    # server-locality flags are stubs for SDKs
    assert srv == %{
             "key" => "srv",
             "type" => "boolean",
             "fv" => 2,
             "locality" => "server",
             "clientVisible" => false
           }

    for inm <- [etag, "W/" <> etag, ~s("x", #{etag}), "*"] do
      conn = call(:get, "/f/v1/rules", c.sk, [{"if-none-match", inm}])
      assert {conn.status, conn.resp_body} == {304, ""}, inm
      assert get_resp_header(conn, "etag") == [etag]
    end

    plain = call(:get, "/f/v1/rules", c.sk, [{"accept-encoding", "identity"}])
    assert get_resp_header(plain, "content-encoding") == []

    assert Map.delete(Jason.decode!(plain.resp_body), "generatedAt") ==
             Map.delete(p, "generatedAt")
  end

  test "environments are isolated", c do
    create!(c, "f")
    {:ok, _} = Store.toggle(c.env, "f", true, @sys)
    put!(c, "f", %{default_serve: %{"variant" => "on"}})

    assert %{"value" => true} = flags(c.pk)["f"]
    assert %{"value" => false, "reason" => "DISABLED"} = flags(c.stg_pk)["f"]

    {:ok, other} = Tenancy.create_project(%{org_id: c.org, slug: "o", name: "O"})

    {:ok, oenv} =
      Tenancy.create_environment(%{project_id: other.id, slug: "p", name: "P", kind: :production})

    {:ok, opk, _} =
      Keys.issue(%{kind: :pk, org_id: c.org, env_id: oenv.id, name: "pk"})

    assert flags(opk) == %{}
  end

  describe "exposures" do
    setup c do
      create!(c, "a")
      create!(c, "b")
      create!(c, "cfg", %{value_type: "json", variants: [%{key: "x", value: 1}]})
      :ok
    end

    test "evaluate: none, auto (only requested keys) and all; tracked flags only; deduplicated",
         c do
      user = %{"user" => %{"appId" => "u1", "anonymousId" => "an1"}}

      flags(c.sk, %{context: user, exposures: "none"})
      flags(c.sk, %{context: user})
      flags(c.sk, %{context: user, keys: ["a", "b"], exposures: "none"})
      assert exposures(c.env) == []

      flags(c.sk, %{context: user, keys: ["a"]})
      assert exposed_keys(c.env) == ["a"]

      # cfg is a json flag: no exposures by default (05 §9)
      flags(c.sk, %{context: user, exposures: "all"})
      assert exposed_keys(c.env) == ["a", "b"]

      # the same (unit, flag, variant) again within the hour: nothing new
      flags(c.sk, %{context: user, exposures: "all"})
      assert exposed_keys(c.env) == ["a", "b"]

      [ev | _] = exposures(c.env)

      assert {"$flag_exposure", _, "an1", "u1", nil, nil, 0, _, props, nil, nil, [], [], true} =
               ev

      assert %{
               "$flag" => "a",
               "$variant" => "off",
               "$reason" => "DISABLED",
               "$flag_version" => 1,
               "$unit" => "u1",
               "$eval_source" => "remote",
               "$flag_id" => "flg_" <> _
             } = Jason.decode!(props)

      assert [row] = Rows.rows(:flag_exposures, c.env, ev)
      cols = Rows.columns(:flag_exposures) |> Enum.zip(row) |> Map.new()
      assert %{"flag_key" => "a", "variant" => "off", "flag_version" => 1} = cols
    end

    test "evaluate: UNVERIFIED and no-id contexts record nothing", c do
      put!(c, "a", %{allow_user_overrides: true})
      flags(c.pk, %{context: %{"user" => %{"appId" => "u1"}}, exposures: "all"})
      assert exposed_keys(c.env) == ["b"]
      [ev] = exposures(c.env)
      # a pk caller without a token: unverified
      assert elem(ev, 13) == false

      IngestWALMemory.reset()
      flags(c.sk, %{exposures: "all"})
      assert exposures(c.env) == []
    end

    test "POST /f/v1/exposures: valid items appended after the WAL ack, deduplicated", c do
      {:ok, _} = Store.update_definition(c.prj, "b", %{client_visible: false}, @sys)
      ts = System.os_time(:millisecond) - 60_000

      body = %{
        context: %{"user" => %{"anonymousId" => "an1"}},
        exposures: [
          %{
            key: "a",
            variant: "on",
            ruleId: "r1",
            reason: "TARGETING_MATCH",
            fv: 7,
            ts: ts
          },
          %{key: "a", variant: "nope"},
          # track_exposures false (a json flag's default): never recorded, not even when sent
          %{key: "cfg", variant: "x"},
          %{key: "nope", variant: "on"},
          %{key: "b", variant: "on"}
        ]
      }

      post = &call(:post, "/f/v1/exposures", &1, [], Jason.encode!(&2))
      assert Jason.decode!(post.(c.pk, body).resp_body) == %{"accepted" => 1}
      assert [ev] = exposures(c.env)
      assert elem(ev, 1) == ts

      assert %{
               "$flag" => "a",
               "$variant" => "on",
               "$rule_id" => "r1",
               "$flag_version" => 7,
               "$eval_source" => "sdk"
             } =
               Jason.decode!(elem(ev, 8))

      assert Jason.decode!(post.(c.pk, body).resp_body) == %{"accepted" => 1}
      assert length(exposures(c.env)) == 1

      # an sk may expose an invisible flag
      assert Jason.decode!(post.(c.sk, body).resp_body) == %{"accepted" => 2}
      assert exposed_keys(c.env) == ["a", "b"]

      for bad <- [%{}, %{exposures: []}, %{exposures: [%{key: "a"}]}, %{exposures: "x"}] do
        assert {400, "invalid_input"} == status(post.(c.sk, bad)), inspect(bad)
      end
    end
  end

  test "POST /f/v1/exposures drops an unverified caller's rule id on a server-locality flag", c do
    create!(c, "g")
    put!(c, "g", %{allow_user_overrides: true})

    body = %{
      context: %{"user" => %{"anonymousId" => "an1"}},
      exposures: [%{key: "g", variant: "on", ruleId: "$fallthrough:r1"}]
    }

    assert call(:post, "/f/v1/exposures", c.pk, [], Jason.encode!(body)).status == 200
    assert [ev] = exposures(c.env)
    props = Jason.decode!(elem(ev, 8))
    assert props["$flag"] == "g"
    refute Map.has_key?(props, "$rule_id")
  end

  test "POST /f/v1/exposures applies the batch bounds to client ts and ids", c do
    create!(c, "a")
    create!(c, "b")
    create!(c, "d")
    now = System.os_time(:millisecond)
    post = &call(:post, "/f/v1/exposures", c.pk, [], Jason.encode!(&1))

    body = %{
      context: %{"user" => %{"anonymousId" => "an1"}},
      exposures: [
        %{key: "a", variant: "on", ts: now + 10 * 86_400_000},
        %{key: "b", variant: "on", ts: 1}
      ]
    }

    assert post.(body).status == 200
    # the future ts becomes now, the one older than retention is dropped
    assert [ev] = exposures(c.env)
    assert Jason.decode!(elem(ev, 8))["$flag"] == "a"
    assert elem(ev, 1) in now..(now + 60_000)

    long = %{
      context: %{"user" => %{"anonymousId" => String.duplicate("x", 201)}},
      exposures: [%{key: "d", variant: "on"}]
    }

    assert post.(long).status == 200
    assert length(exposures(c.env)) == 1
  end

  test "POST /f/v1/exposures: an unverified caller cannot forge explore units or long labels",
       c do
    create!(c, "a")
    create!(c, "b")
    post = &call(:post, "/f/v1/exposures", &1, [], Jason.encode!(&2))

    forged = %{
      context: %{"user" => %{"anonymousId" => "an1"}},
      exposures: [
        %{key: "a", variant: "on", reason: "SPLIT", ruleId: "pol_x#explore"},
        %{key: "b", variant: "on", reason: String.duplicate("R", 129), ruleId: "r1"}
      ]
    }

    assert post.(c.pk, forged).status == 200

    props =
      Map.new(
        exposures(c.env),
        &{Jason.decode!(elem(&1, 8))["$flag"], Jason.decode!(elem(&1, 8))}
      )

    assert props["a"]["$reason"] == "SPLIT"
    refute Map.has_key?(props["a"], "$rule_id")
    assert props["b"]["$rule_id"] == "r1"
    refute Map.has_key?(props["b"], "$reason")

    # a secret key is trusted
    sk = put_in(forged, [:context, "user", "anonymousId"], "an2")
    assert post.(c.sk, sk).status == 200

    assert Enum.any?(exposures(c.env), fn ev ->
             Jason.decode!(elem(ev, 8))["$rule_id"] == "pol_x#explore"
           end)
  end

  test "a result of an untracked flag says track: false", c do
    create!(c, "a")
    create!(c, "cfg", %{value_type: "json", variants: [%{key: "x", value: 1}]})
    f = flags(c.sk, alice())
    assert f["cfg"]["track"] == false
    refute Map.has_key?(f["a"], "track")
  end

  test "bad requests", c do
    assert {401, "unauthenticated"} == status(evaluate(nil))
    assert {400, "invalid_input"} == status(evaluate(c.sk, %{exposures: "some"}))
    assert {400, "invalid_input"} == status(evaluate(c.sk, %{keys: "a"}))
    assert {400, "invalid_input"} == status(evaluate(c.sk, %{context: []}))
    assert {400, "invalid_input"} == status(call(:post, "/f/v1/evaluate", c.sk, [], "nope"))
    assert {404, "not_found"} == status(call(:get, "/f/v1/nope", c.sk))
  end

  test "Ops flags.evaluate and flags.explain", c do
    create!(c, "f", %{client_visible: false})
    {:ok, _} = Store.toggle(c.env, "f", true, @sys)
    put!(c, "f", %{allow_user_overrides: true})
    alice = Ket.ID.derive_user(c.env, :app_user, "alice")
    {:ok, _} = UserKV.put_reserved(c.env, alice, "$flags.f", %{"variant" => "on"})

    assert {:ok, %{version: v, flags: %{"f" => %{"value" => true, "reasonDetail" => "OVERRIDE"}}}} =
             Ops.run("flags.evaluate", @sys, %{
               "env_id" => c.env,
               "context" => %{"user" => %{"appId" => "alice"}}
             })

    assert is_integer(v)

    assert {:ok, %{flags: %{"f" => %{"value" => false}}}} =
             Ops.run("flags.evaluate", @sys, %{"env_id" => c.env, "keys" => ["f", "x"]})

    assert {:ok, %{key: "f", value: true, reason_detail: "OVERRIDE", unit: "alice", track: true}} =
             Ops.run("flags.explain", @sys, %{
               "env_id" => c.env,
               "key" => "f",
               "app_user_id" => "alice"
             })

    assert {:ok, %{reason: "ERROR", error_code: "FLAG_NOT_FOUND"}} =
             Ops.run("flags.explain", @sys, %{"env_id" => c.env, "key" => "x"})
  end

  defp status(conn) do
    case conn.status do
      200 -> 200
      s -> {s, Jason.decode!(conn.resp_body)["code"]}
    end
  end

  defp put_rates(rates),
    do:
      Application.put_env(
        :ket,
        :ingest,
        Keyword.put(Application.get_env(:ket, :ingest) || [], :rates, rates)
      )

  describe "completeness pass" do
    setup do
      old = Application.get_env(:ket, :ingest)
      on_exit(fn -> Application.put_env(:ket, :ingest, old) end)
      :ok
    end

    test "evaluation has its own rate bucket, apart from event ingest", c do
      create!(c, "a")
      put_rates(%{pk: {1, 1}})
      for _ <- 1..3, do: assert(evaluate(c.pk).status == 200)

      put_rates(%{flags_pk: {1, 1}})
      :ets.delete_all_objects(RateLimit.table())
      assert evaluate(c.pk).status == 200
      conn = evaluate(c.pk)
      assert conn.status == 429
      assert [_] = get_resp_header(conn, "retry-after")
    end

    test "POST /f/v1/overrides (setUserOverride): sk only, audited as the key, served at once",
         c do
      create!(c, "a")
      {:ok, _} = Store.toggle(c.env, "a", true, @sys)
      put!(c, "a", %{allow_user_overrides: true})

      # an Op holds the (sandbox) connection, so the user's shard owner must not need the DB meanwhile
      UserKV.get(c.env, Ket.ID.derive_user(c.env, :app_user, "alice"), "$flags.a")

      body = %{user: %{appId: "alice"}, key: "a", variant: "on", ttlMs: 60_000}
      conn = call(:post, "/f/v1/overrides", c.sk, [], Jason.encode!(body))
      assert conn.status == 200, conn.resp_body

      assert %{"key" => "a", "variant" => "on", "expiresAt" => exp} =
               Jason.decode!(conn.resp_body)

      assert is_integer(exp)

      assert %{"variant" => "on", "reasonDetail" => "OVERRIDE"} = flags(c.sk, alice())["a"]

      assert [%{actor_kind: "api_key", changes: %{"variant" => [nil, "on"]}}] =
               Repo.all(from e in Ket.Audit.Entry, where: e.op == "flags.set_user_override")

      clear = %{user: %{appId: "alice"}, key: "a", variant: nil}
      assert call(:post, "/f/v1/overrides", c.sk, [], Jason.encode!(clear)).status == 200
      assert %{"variant" => "off"} = flags(c.sk, alice())["a"]

      assert call(:post, "/f/v1/overrides", c.pk, [], Jason.encode!(body)).status == 403
      assert call(:post, "/f/v1/overrides", c.sk, [], ~s({"key": "a"})).status == 400

      assert call(:post, "/f/v1/overrides", c.sk, [], Jason.encode!(%{body | variant: "zz"})).status ==
               400
    end
  end
end
