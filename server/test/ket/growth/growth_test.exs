defmodule Ket.GrowthTest do
  # 05 §11.7, §14.1-§14.2 (#119): offers (Ops, the reserved User Store namespace, /f/v1/evaluate include offers,
  # user.offers in KEX), referral programs and codes with the /r/<code> redirect, tracked /l/<slug> links. Shares
  # the key cache, the redirect cache, the edge ETS tables and the in-memory WAL of the node: not async.
  use Ket.RepoCase, async: false

  import Plug.Conn
  import Plug.Test

  alias Ket.{Actor, Error, IngestWALMemory, Keys, Ops, Tenancy, UserKV}
  alias Ket.Audit.Entry
  alias Ket.Compliance.Cookieless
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

  # a value of an appended WAL row: the event (the anonymous id) or its promoted columns (the referrer)
  defp appended?(value) do
    Enum.any?(IngestWALMemory.appended(), fn {_, evs} ->
      Enum.any?(evs, fn {ev, cols} ->
        value in Tuple.to_list(ev) or (is_map(cols) and value in Map.values(cols))
      end)
    end)
  end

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

  describe "self-hosted redirects" do
    setup c do
      # every test makes slug "spring" in a fresh env: drop the node's redirect cache of an earlier test's link
      :ets.delete_all_objects(:ket_growth_redirects)

      {:ok, link} =
        op("links.create", %{
          "env_id" => c.env,
          "slug" => "spring",
          "destination_url" => "https://example.com/pricing",
          "utm" => %{"source" => "newsletter"}
        })

      {:ok, _} =
        op("referrals.create_program", %{
          "env_id" => c.env,
          "key" => "friends",
          "destination_url" => "https://example.com/signup",
          "conversion_event" => "subscribed"
        })

      {:ok, %{code: code}} =
        op("referrals.code", %{"env_id" => c.env, "program" => "friends", "app_user_id" => "ref1"})

      visitor = %{
        "env_id" => c.env,
        "ip" => "203.0.113.7",
        "user_agent" => "Mozilla/5.0",
        "referrer" => "https://news.example.org/",
        "host" => "go.example.com"
      }

      %{link: link, code: code, visitor: visitor}
    end

    test "redirects.resolve answers the location and records the click of the forwarded visitor",
         c do
      assert {:ok,
              %{
                kind: "link",
                location: loc,
                status: 302,
                cache_control: "private, no-store",
                recorded: true
              }} = op("redirects.resolve", Map.put(c.visitor, "slug", "spring"))

      assert loc == c.link.target

      assert [%{"link" => id, "slug" => "spring", "utm_source" => "newsletter"}] =
               events(c.env, "$link_click")

      assert appended?("https://news.example.org/")

      assert id == c.link.id

      # the same cookieless visitor id Ket's edge computes for this ip, user agent and host
      {:ok, anon} =
        Cookieless.anonymous_id(
          c.env,
          "203.0.113.7",
          "Mozilla/5.0",
          "go.example.com"
        )

      assert appended?(anon)

      code = c.code

      assert {:ok, %{kind: "referral", location: rloc, recorded: true}} =
               op("redirects.resolve", Map.put(c.visitor, "code", String.downcase(code)))

      assert %{"ket_ref" => ^code} = URI.decode_query(URI.parse(rloc).query)
      assert [%{"code" => ^code, "program" => "friends"}] = events(c.env, "$referral_click")

      # record: false resolves without a click
      assert {:ok, %{recorded: false}} =
               op(
                 "redirects.resolve",
                 Map.merge(c.visitor, %{"slug" => "spring", "record" => false})
               )

      assert length(events(c.env, "$link_click")) == 1
    end

    test "redirects.resolve: not found, another env's link, bad input", c do
      assert {:error, %Error{code: :not_found}} =
               op("redirects.resolve", Map.put(c.visitor, "slug", "nope"))

      assert {:error, %Error{code: :not_found}} =
               op("redirects.resolve", Map.put(c.visitor, "code", "ZZZZZZZZ"))

      {:ok, other} =
        Tenancy.create_environment(%{project_id: c.prj, slug: "stg", name: "stg", kind: :staging})

      assert {:error, %Error{code: :not_found}} =
               op(
                 "redirects.resolve",
                 %{c.visitor | "env_id" => other.id} |> Map.put("slug", "spring")
               )

      for bad <- [
            c.visitor,
            Map.merge(c.visitor, %{"slug" => "spring", "code" => c.code}),
            Map.merge(c.visitor, %{"slug" => "spring", "ip" => "not-an-ip"}),
            Map.merge(c.visitor, %{"slug" => "spring", "ip" => "1.2.3.4, 5.6.7.8"}),
            c.visitor |> Map.delete("ip") |> Map.put("slug", "spring"),
            Map.merge(c.visitor, %{
              "slug" => "spring",
              "user_agent" => String.duplicate("a", 1025)
            }),
            Map.merge(c.visitor, %{"slug" => "spring", "referrer" => String.duplicate("a", 2049)})
          ] do
        assert {:error, %Error{code: :invalid_input}} = op("redirects.resolve", bad), inspect(bad)
      end

      assert events(c.env, "$link_click") == []
    end

    test "the REST endpoint takes a server key with events:write only", c do
      org_id = Tenancy.get_project(c.prj).org_id

      {:ok, sk, _} =
        Keys.issue(%{
          kind: :sk,
          org_id: org_id,
          env_id: c.env,
          name: "redirector",
          scopes: ["events:write"]
        })

      rest = fn key ->
        :post
        |> conn(
          "/api/v1/environments/#{c.env}/redirects/resolve",
          Jason.encode!(%{slug: "spring", ip: "2001:DB8::1", user_agent: "curl/8"})
        )
        |> put_req_header("content-type", "application/json")
        |> put_req_header("authorization", "Bearer " <> key)
        |> KetWeb.PathDispatch.call(KetWeb.PathDispatch.init([]))
      end

      conn = rest.(sk)
      assert conn.status == 200
      assert %{"location" => loc, "status" => 302} = Jason.decode!(conn.resp_body)
      assert loc == c.link.target
      assert rest.(c.pk).status == 403
    end

    test "links.settings_update shows short and referral links under the env's own base", c do
      assert {:ok, %{links_base_url: nil, referrals_base_url: nil}} =
               op("links.settings_get", %{"env_id" => c.env})

      assert {:ok, %{links_base_url: "https://go.example.com", referrals_base_url: nil}} =
               op("links.settings_update", %{
                 "env_id" => c.env,
                 "links_base_url" => "https://go.example.com/"
               })

      assert {:ok, %{url: "https://go.example.com/spring"}} =
               op("links.get", %{"env_id" => c.env, "id" => "spring"})

      assert {:ok, %{referrals_base_url: "https://example.com/r"}} =
               op("links.settings_update", %{
                 "env_id" => c.env,
                 "referrals_base_url" => "https://example.com/r"
               })

      code = c.code
      args = %{"env_id" => c.env, "program" => "friends", "app_user_id" => "ref1"}
      assert {:ok, %{code: ^code, url: url}} = op("referrals.code", args)
      assert url == "https://example.com/r/" <> code

      for bad <- ["ftp://go.example.com", "https://go.example.com/?x=1", "go.example.com", 5] do
        assert {:error, %Error{code: :invalid_input}} =
                 op("links.settings_update", %{"env_id" => c.env, "links_base_url" => bad})
      end

      assert {:ok, %{links_base_url: nil, referrals_base_url: "https://example.com/r"}} =
               op("links.settings_update", %{"env_id" => c.env, "links_base_url" => nil})

      assert {:ok, %{url: url}} = op("links.get", %{"env_id" => c.env, "id" => "spring"})
      assert String.ends_with?(url, "/l/spring")
      # Ket's own redirect keeps working
      assert call(:get, "/l/spring").status == 302
    end
  end

  # the cache drop of an update travels through PubSub to the Ket.Growth process: let it land
  defp sync, do: :sys.get_state(Ket.Growth)

  defp resolve(c, key, ua, ip \\ "198.51.100.1"),
    do:
      op(
        "redirects.resolve",
        Map.merge(%{"env_id" => c.env, "ip" => ip, "user_agent" => ua}, key)
      )

  describe "click filters" do
    setup c do
      :ets.delete_all_objects(:ket_growth_redirects)

      {:ok, link} =
        op("links.create", %{
          "env_id" => c.env,
          "slug" => "spring",
          "destination_url" => "https://example.com/pricing"
        })

      {:ok, _} =
        op("referrals.create_program", %{
          "env_id" => c.env,
          "key" => "friends",
          "destination_url" => "https://example.com/signup",
          "conversion_event" => "subscribed"
        })

      {:ok, %{code: code}} =
        op("referrals.code", %{"env_id" => c.env, "program" => "friends", "app_user_id" => "ref1"})

      {:ok, _} =
        op("links.settings_update", %{
          "env_id" => c.env,
          "filters" => %{
            "presets_block" => ["ai_crawlers"],
            "ua_block" => ["/^curl\\//"],
            "ip_allow" => ["203.0.113.0/24"]
          }
        })

      sync()
      %{link: link, code: code}
    end

    test "settings round-trip, validation and clearing", c do
      assert {:ok, %{filters: f}} = op("links.settings_get", %{"env_id" => c.env})

      assert f == %{
               ua_block: ["/^curl\\//"],
               ua_allow: [],
               ip_block: [],
               ip_allow: ["203.0.113.0/24"],
               presets_block: ["ai_crawlers"],
               presets_allow: []
             }

      # omitted lists are kept
      assert {:ok, %{filters: %{ua_allow: ["Pingdom"], presets_block: ["ai_crawlers"]}}} =
               op("links.settings_update", %{
                 "env_id" => c.env,
                 "filters" => %{"ua_allow" => ["Pingdom"]}
               })

      for bad <- [
            %{"ua_block" => ["/(/"]},
            %{"ip_block" => ["300.1.1.1"]},
            %{"presets_block" => ["unknown"]},
            %{"nope" => []}
          ] do
        assert {:error, %Error{code: :invalid_input}} =
                 op("links.settings_update", %{"env_id" => c.env, "filters" => bad}),
               inspect(bad)
      end

      empty = Map.new(~w(ua_block ua_allow ip_allow presets_block), &{&1, []})
      assert {:ok, _} = op("links.settings_update", %{"env_id" => c.env, "filters" => empty})
      refute Map.has_key?(Tenancy.get_environment(c.env).settings, "link_filters")
    end

    test "a filtered visit still redirects and is stored as the filtered event", c do
      conn = call(:get, "/l/spring", [{"user-agent", "curl/8.4.0"}])
      assert conn.status == 302
      assert get_resp_header(conn, "location") == [c.link.target]
      assert events(c.env, "$link_click") == []

      assert [%{"link" => id, "filter_type" => "ua", "filter_value" => "/^curl\\//"}] =
               events(c.env, "$link_click_filtered")

      assert id == c.link.id

      assert call(:get, "/l/spring", [{"user-agent", "Mozilla/5.0"}]).status == 302
      assert [%{"slug" => "spring"}] = events(c.env, "$link_click")
    end

    test "redirects.resolve reports recorded: false with the reason and rule", c do
      gpt = "Mozilla/5.0 (compatible; GPTBot/1.2; +https://openai.com/gptbot)"

      assert {:ok,
              %{
                kind: "link",
                status: 302,
                location: loc,
                recorded: false,
                reason: "filtered",
                rule: %{list: "block", type: "ua", value: "GPTBot", preset: "ai_crawlers"}
              }} = resolve(c, %{"slug" => "spring"}, gpt)

      assert loc == c.link.target

      assert [%{"filter_preset" => "ai_crawlers", "filter_value" => "GPTBot"}] =
               events(c.env, "$link_click_filtered")

      # the allowlist wins over the blocklist
      assert {:ok, %{recorded: true, reason: nil, rule: nil}} =
               resolve(c, %{"slug" => "spring"}, gpt, "203.0.113.7")

      # referral links go through the same filters
      assert {:ok, %{kind: "referral", recorded: false, reason: "filtered"}} =
               resolve(c, %{"code" => c.code}, "curl/8")

      assert [%{"program" => "friends", "filter_type" => "ua"}] =
               events(c.env, "$referral_click_filtered")

      assert {:ok, %{recorded: false, reason: "not_requested", rule: nil}} =
               op(
                 "redirects.resolve",
                 %{
                   "env_id" => c.env,
                   "ip" => "198.51.100.1",
                   "slug" => "spring",
                   "record" => false
                 }
               )
    end

    test "a link with click_filters off counts every visit", c do
      assert {:ok, %{click_filters: true}} =
               op("links.get", %{"env_id" => c.env, "id" => "spring"})

      assert {:ok, %{click_filters: false}} =
               op("links.update", %{"env_id" => c.env, "id" => "spring", "click_filters" => false})

      sync()
      assert {:ok, %{recorded: true}} = resolve(c, %{"slug" => "spring"}, "curl/8")

      assert {:ok, %{counted: true, rule: nil, link_filters: false}} =
               op("links.filter_test", %{
                 "env_id" => c.env,
                 "user_agent" => "curl/8",
                 "link" => "spring"
               })

      assert {:ok, %{click_filters: false}} =
               op("links.create", %{
                 "env_id" => c.env,
                 "destination_url" => "https://example.com",
                 "click_filters" => false
               })
    end

    test "links.filter_test says whether a visit counts and which rule matched", c do
      t = &op("links.filter_test", Map.put(&1, "env_id", c.env))

      assert {:ok,
              %{
                counted: false,
                rule: %{list: "block", value: "/^curl\\//"},
                overridden: nil,
                link_filters: true
              }} = t.(%{"user_agent" => "curl/8", "ip" => "198.51.100.1"})

      assert {:ok,
              %{
                counted: true,
                rule: %{list: "allow", type: "ip", value: "203.0.113.0/24"},
                overridden: %{list: "block"}
              }} = t.(%{"user_agent" => "curl/8", "ip" => "203.0.113.5"})

      assert {:ok, %{counted: true, rule: nil, overridden: nil}} =
               t.(%{"user_agent" => "Mozilla/5.0"})

      # draft lists instead of the saved ones
      assert {:ok, %{counted: false, rule: %{value: "", preset: "non_browser"}}} =
               t.(%{"filters" => %{"presets_block" => ["non_browser"]}})

      assert {:error, %Error{code: :invalid_input}} = t.(%{"ip" => "nope"})

      assert {:error, %Error{code: :invalid_input}} =
               t.(%{"filters" => %{"presets_block" => ["nope"]}})

      assert {:error, %Error{code: :not_found}} = t.(%{"link" => "missing"})
    end

    test "links.filter_presets lists the shipped presets", c do
      assert {:ok, %{presets: presets}} = op("links.filter_presets", %{"env_id" => c.env})

      assert Enum.map(presets, & &1.id) ==
               ~w(known_bots search_engines ai_crawlers social_previews non_browser monitoring security_scanners)

      assert %{version: 1, ua: ua} = Enum.find(presets, &(&1.id == "ai_crawlers"))
      assert "ClaudeBot" in ua and "GPTBot" in ua
    end
  end

  test "Offers.wire/2 is the API form of a stored grant" do
    assert %{key: "k", value: 1, redeemed_at: nil} = Offers.wire("k", %{"value" => 1})
  end
end
