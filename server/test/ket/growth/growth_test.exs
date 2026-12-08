defmodule Ket.GrowthTest do
  # 05 §11.7, §14.1-§14.2 (#119): offers (Ops, the reserved User Store namespace, /f/v1/evaluate include offers,
  # user.offers in KEX), referral programs and codes with the /r/<code> redirect, tracked /l/<slug> links. Shares
  # the key cache, the redirect cache, the edge ETS tables and the in-memory WAL of the node: not async.
  use Ket.RepoCase, async: false

  import Plug.Conn
  import Plug.Test

  alias Ket.{Actor, Error, IngestWALMemory, Keys, Ops, Tenancy, UserKV}
  alias Ket.Audit.Entry
  alias Ket.Fixtures.UserToken
  alias Ket.Flags.Snapshot
  alias Ket.Growth.{Links, Offers, Referrals}
  alias Ket.Ingest.RateLimit

  @sys %Actor{kind: :system, id: "system"}

  setup do
    {:ok, org} = Tenancy.create_org(%{slug: "acme", name: "Acme"})
    {:ok, prj} = Tenancy.create_project(%{org_id: org.id, slug: "app", name: "App"})

    {:ok, env} =
      Tenancy.create_environment(%{
        project_id: prj.id,
        slug: "prod",
        name: "prod",
        kind: :production,
        settings: %{"consent" => %{"enforcement" => "trust_sdk"}}
      })

    {:ok, pk, _} = Keys.issue(%{kind: :pk, org_id: org.id, env_id: env.id, name: "pk"})
    IngestWALMemory.reset()
    :ets.delete_all_objects(RateLimit.table())
    %{prj: prj.id, env: env.id, env_struct: env, pk: pk}
  end

  defp op(name, params), do: Ops.run(name, @sys, params)

  defp call(method, path, headers \\ [], body \\ "") do
    headers
    |> Enum.reduce(conn(method, path, body), fn {k, v}, conn -> put_req_header(conn, k, v) end)
    |> KetWeb.PathDispatch.call(KetWeb.PathDispatch.init([]))
  end

  defp events(env_id, name) do
    for {^env_id, evs} <- IngestWALMemory.appended(),
        {ev, _} <- evs,
        name in Tuple.to_list(ev),
        do: ev |> Tuple.to_list() |> Enum.find_value(&props/1)
  end

  defp props(s) when is_binary(s) do
    case Jason.decode(s) do
      {:ok, %{} = m} -> if(map_size(m) > 0, do: m)
      _ -> nil
    end
  end

  defp props(_), do: nil

  defp offer!(c, attrs \\ %{}) do
    {:ok, o} =
      op(
        "offers.create",
        Map.merge(
          %{
            "project_id" => c.prj,
            "key" => "winback",
            "name" => "Win-back",
            "kind" => "percent_off",
            "constraints" => %{"max" => 30, "default_ttl_ms" => 86_400_000},
            "client_visible" => true
          },
          attrs
        )
      )

    o
  end

  describe "offers" do
    test "definitions validate their kind and constraints", c do
      o = offer!(c)
      assert %{key: "winback", kind: "percent_off", archived: false} = o

      bad = fn attrs ->
        op(
          "offers.create",
          Map.merge(%{"project_id" => c.prj, "key" => "x", "name" => "X"}, attrs)
        )
      end

      assert {:error, %Error{code: :invalid_input}} =
               bad.(%{"kind" => "percent_off", "constraints" => %{"max" => 120}})

      assert {:error, %Error{code: :invalid_input}} =
               bad.(%{"kind" => "trial_days", "constraints" => %{"eligible" => "user.kv.x =="}})

      assert {:error, %Error{code: :conflict}} =
               op("offers.create", %{
                 "project_id" => c.prj,
                 "key" => "winback",
                 "name" => "Again",
                 "kind" => "custom"
               })

      assert {:ok, %{offers: [%{key: "winback"}], next: nil}} =
               op("offers.list", %{"project_id" => c.prj})

      assert {:ok, %{client_visible: false}} =
               op("offers.update", %{
                 "project_id" => c.prj,
                 "id" => "winback",
                 "client_visible" => false
               })

      assert {:ok, %{archived: true}} =
               op("offers.archive", %{"project_id" => c.prj, "id" => o.id})

      assert {:ok, %{offers: []}} = op("offers.list", %{"project_id" => c.prj})

      assert {:error, %Error{code: :not_found}} =
               op("offers.grant", %{
                 "env_id" => c.env,
                 "key" => "winback",
                 "app_user_id" => "u1",
                 "value" => 5
               })
    end

    test "grant, exists, ineligible, list_active, redeem once, revoke; audited", c do
      offer!(c)

      offer!(c, %{
        "key" => "vip",
        "kind" => "custom",
        "constraints" => %{"eligible" => ~s(user.kv.tier == "gold")}
      })

      g = %{"env_id" => c.env, "key" => "winback", "app_user_id" => "u1"}

      assert {:error, %Error{code: :invalid_input}} = op("offers.grant", Map.put(g, "value", 50))

      assert {:ok,
              %{
                status: "granted",
                user_id: "usr_" <> _ = usr,
                grant: %{value: 20, source: "api"} = grant
              }} =
               op("offers.grant", Map.put(g, "value", 20))

      assert grant.expires_at - grant.granted_at == 86_400_000

      assert {:ok, %{status: "exists", grant: %{value: 20}}} =
               op("offers.grant", Map.put(g, "value", 10))

      assert {:ok, %{status: "granted", grant: %{value: 10}}} =
               op("offers.grant", Map.merge(g, %{"value" => 10, "replace" => true}))

      # the eligible expression reads the user's User Store
      vip = %{
        "env_id" => c.env,
        "key" => "vip",
        "app_user_id" => "u1",
        "value" => %{"tier" => "gold"}
      }

      assert {:ok, %{status: "ineligible", grant: nil}} = op("offers.grant", vip)
      {:ok, _} = UserKV.set(@sys, c.env, usr, "tier", "gold")
      assert {:ok, %{status: "granted"}} = op("offers.grant", vip)

      assert {:ok, %{user_id: ^usr, offers: [%{key: "vip"}, %{key: "winback", value: 10}]}} =
               op("offers.list_active", %{"env_id" => c.env, "app_user_id" => "u1"})

      # $offer. keys are Ket's: a plain KV write is refused
      assert {:error, %Error{}} =
               UserKV.set(%Actor{kind: :api_key, id: "key"}, c.env, usr, "$offer.winback", 1)

      r = %{"env_id" => c.env, "key" => "winback", "app_user_id" => "u1", "order_id" => "o1"}
      assert {:ok, %{grant: %{redeemed_at: at, order_id: "o1"}}} = op("offers.redeem", r)
      assert is_integer(at)

      assert {:error, %Error{code: :conflict, details: %{reason: "already_redeemed"}}} =
               op("offers.redeem", r)

      assert {:ok, %{offers: [%{key: "vip"}]}} =
               op("offers.list_active", %{"env_id" => c.env, "app_user_id" => "u1"})

      assert {:ok, %{revoked: true}} =
               op("offers.revoke", %{"env_id" => c.env, "key" => "vip", "user_id" => usr})

      assert {:ok, %{revoked: false}} =
               op("offers.revoke", %{"env_id" => c.env, "key" => "vip", "user_id" => usr})

      assert {:error, %Error{code: :conflict, details: %{reason: "not_granted"}}} =
               op("offers.redeem", %{"env_id" => c.env, "key" => "vip", "user_id" => usr})

      ops = Repo.all(from e in Entry, where: like(e.op, "offers.%"), select: e.op)
      assert Enum.count(ops, &(&1 == "offers.grant")) == 3
      assert "offers.redeem" in ops and "offers.revoke" in ops

      # the events carry the grant's source (offers.stats reads them)
      assert [%{"offer" => "winback", "source" => "api"} | _] = events(c.env, "$offer_granted")
      assert [%{"offer" => "winback", "order_id" => "o1"}] = events(c.env, "$offer_redeemed")
    end

    test "max_active_per_user caps the active offers", c do
      offer!(c, %{"constraints" => %{"max_active_per_user" => 1}})
      offer!(c, %{"key" => "second", "constraints" => %{"max_active_per_user" => 1}})
      g = %{"env_id" => c.env, "app_user_id" => "u2", "value" => 5}
      assert {:ok, %{status: "granted"}} = op("offers.grant", Map.put(g, "key", "winback"))
      assert {:ok, %{status: "ineligible"}} = op("offers.grant", Map.put(g, "key", "second"))
    end

    test "/f/v1/evaluate include offers: client-visible grants of a verified or anonymous caller",
         c do
      offer!(c)
      offer!(c, %{"key" => "hidden", "client_visible" => false})

      for k <- ~w(winback hidden),
          do:
            {:ok, _} =
              op("offers.grant", %{
                "env_id" => c.env,
                "key" => k,
                "app_user_id" => "alice",
                "value" => 5
              })

      {:ok, _} =
        op("offers.grant", %{
          "env_id" => c.env,
          "key" => "winback",
          "user_id" => Ket.ID.derive_user(c.env, :anonymous, "dev-1"),
          "value" => 7
        })

      evaluate = fn body, headers ->
        conn =
          call(
            :post,
            "/f/v1/evaluate",
            [{"authorization", "Bearer " <> c.pk} | headers],
            Jason.encode!(body)
          )

        assert conn.status == 200, conn.resp_body
        Jason.decode!(conn.resp_body)
      end

      alice = %{"context" => %{"user" => %{"appId" => "alice"}}, "include" => ["offers"]}
      token = [{"ket-user-token", UserToken.mint(c.env_struct, "alice")}]
      assert %{"offers" => [%{"key" => "winback", "value" => 5}]} = evaluate.(alice, token)

      if Keys.require_verified_identity?(c.env),
        do: assert(%{"offers" => []} = evaluate.(alice, []))

      anon = %{"context" => %{"user" => %{"anonymousId" => "dev-1"}}, "include" => ["offers"]}
      assert %{"offers" => [%{"key" => "winback", "value" => 7}]} = evaluate.(anon, [])
      refute Map.has_key?(evaluate.(Map.delete(alice, "include"), token), "offers")
    end

    test "user.offers in the flag context", c do
      offer!(c)

      {:ok, %{user_id: usr}} =
        op("offers.grant", %{
          "env_id" => c.env,
          "key" => "winback",
          "app_user_id" => "u3",
          "value" => 15
        })

      %{ctx: ctx} =
        Snapshot.context(c.env, %{"user" => %{"appId" => "u3"}}, trusted: true)

      assert ctx["user"]["id"] == usr
      assert ctx["user"]["offers"] == %{"winback" => 15}
    end
  end

  describe "referrals" do
    setup c do
      {:ok, p} =
        op("referrals.create_program", %{
          "env_id" => c.env,
          "key" => "friends",
          "name" => "Friends",
          "destination_url" => "https://example.com/signup?src=x",
          "conversion_event" => "subscribed",
          "rules" => %{"max_rewards_per_referrer" => 2}
        })

      %{program: p}
    end

    test "programs validate; a user's code is stable; /r/<code> redirects and records a click",
         c do
      assert %{
               key: "friends",
               status: "active",
               rules: %{"window_days" => 30, "max_rewards_per_referrer" => 2}
             } =
               c.program

      assert {:error, %Error{code: :invalid_input}} =
               op("referrals.create_program", %{
                 "env_id" => c.env,
                 "key" => "bad",
                 "destination_url" => "javascript:alert(1)",
                 "conversion_event" => "x"
               })

      assert {:error, %Error{code: :conflict}} =
               op("referrals.create_program", %{
                 "env_id" => c.env,
                 "key" => "friends",
                 "destination_url" => "https://example.com",
                 "conversion_event" => "x"
               })

      args = %{"env_id" => c.env, "program" => "friends", "app_user_id" => "ref1"}
      assert {:ok, %{code: code, created: true, url: url}} = op("referrals.code", args)
      assert code =~ ~r/\A[0-9A-HJKMNP-TV-Z]{8}\z/
      assert String.ends_with?(url, "/r/" <> code)
      assert {:ok, %{code: ^code, created: false}} = op("referrals.code", args)

      conn = call(:get, "/r/" <> String.downcase(code), [{"user-agent", "test"}])
      assert conn.status == 302
      [loc] = get_resp_header(conn, "location")
      assert %{"ket_ref" => ^code, "src" => "x"} = URI.decode_query(URI.parse(loc).query)
      assert [%{"code" => ^code, "program" => "friends"}] = events(c.env, "$referral_click")

      assert call(:get, "/r/ZZZZZZZZ").status == 404

      {:ok, %{status: "paused"}} =
        op("referrals.update_program", %{
          "env_id" => c.env,
          "id" => "friends",
          "status" => "paused"
        })

      assert call(:get, "/r/" <> code).status == 404

      assert {:ok, %{programs: [%{key: "friends"}], next: nil}} =
               op("referrals.list_programs", %{"env_id" => c.env})
    end

    test "new codes are Crockford base32" do
      for _ <- 1..50, do: assert(Referrals.new_code() =~ ~r/\A[0-9A-HJKMNP-TV-Z]{8}\z/)
    end
  end

  describe "tracked links" do
    test "create, /l/<slug> with UTMs, update, archive, expiry, custom slug", c do
      assert {:ok, %{slug: slug, target: target} = l} =
               op("links.create", %{
                 "env_id" => c.env,
                 "destination_url" => "https://example.com/pricing",
                 "utm" => %{"source" => "newsletter", "campaign" => "spring"}
               })

      assert String.length(slug) == 7
      assert target =~ "utm_source=newsletter" and target =~ "utm_campaign=spring"

      conn = call(:get, "/l/" <> slug)
      assert conn.status == 302
      assert get_resp_header(conn, "location") == [target]
      assert [%{"link" => id, "utm_source" => "newsletter"}] = events(c.env, "$link_click")
      assert id == l.id

      assert {:ok, %{destination_url: "https://example.com/b"}} =
               op("links.update", %{
                 "env_id" => c.env,
                 "id" => slug,
                 "destination_url" => "https://example.com/b"
               })

      assert [loc] = get_resp_header(call(:get, "/l/" <> slug), "location")
      assert String.starts_with?(loc, "https://example.com/b?")

      assert {:ok, %{archived_at: %DateTime{}}} =
               op("links.archive", %{"env_id" => c.env, "id" => l.id})

      assert call(:get, "/l/" <> slug).status == 404
      assert {:ok, %{links: []}} = op("links.list", %{"env_id" => c.env})
      assert {:ok, %{links: [_]}} = op("links.list", %{"env_id" => c.env, "archived" => true})

      # a miss is not cached: a custom slug opened before it exists works once created
      assert call(:get, "/l/early").status == 404

      assert {:ok, _} =
               op("links.create", %{
                 "env_id" => c.env,
                 "slug" => "early",
                 "destination_url" => "https://example.com/early"
               })

      assert call(:get, "/l/early").status == 302

      past = DateTime.utc_now() |> DateTime.add(-60) |> DateTime.to_iso8601()

      assert {:ok, %{slug: "promo"}} =
               op("links.create", %{
                 "env_id" => c.env,
                 "slug" => "promo",
                 "destination_url" => "https://example.com",
                 "expires_at" => past
               })

      assert call(:get, "/l/promo").status == 404

      assert {:error, %Error{code: :conflict}} =
               op("links.create", %{
                 "env_id" => c.env,
                 "slug" => "promo",
                 "destination_url" => "https://example.com"
               })

      assert {:error, %Error{code: :invalid_input}} =
               Links.create(c.env, %{destination_url: "ftp://example.com"}, "m")

      assert {:error, %Error{code: :invalid_input}} =
               Links.create(
                 c.env,
                 %{destination_url: "https://example.com", utm: %{"evil" => "x"}},
                 "m"
               )
    end
  end

  test "Offers.wire/2 is the API form of a stored grant" do
    assert %{key: "k", value: 1, redeemed_at: nil} = Offers.wire("k", %{"value" => 1})
  end
end
