defmodule Ket.Compliance.ConsentTest do
  # cookieless salts are app DB rows; the config cache is a node-wide ETS table
  use Ket.RepoCase, async: false

  import Bitwise

  alias Ket.{Actor, Ops, Tenancy}
  alias Ket.Compliance.{Consent, Cookieless}
  alias Ket.Tenancy.{Member, ProjectGrant}

  @analytics 0x01
  @marketing 0x02
  @all 0x1F
  @present 0x4000
  @cookieless 0x8000

  setup do
    {:ok, org} = Tenancy.create_org(%{slug: "acme", name: "Acme"})
    {:ok, prj} = Tenancy.create_project(%{org_id: org.id, slug: "app", name: "App"})

    {:ok, env} =
      Tenancy.create_environment(%{
        project_id: prj.id,
        slug: "prod",
        name: "P",
        kind: :production
      })

    %{env: env, org: org, prj: prj}
  end

  defp ev(name, consent, props \\ %{}, set \\ nil, set_once \\ nil) do
    enc = &(&1 && IO.iodata_to_binary(:json.encode(&1)))

    {name, 1_700_000_000_000, "anon-1", "user-1", <<1::128>>, nil, consent, <<2::128>>,
     enc.(props), enc.(set), enc.(set_once), [], [], true}
  end

  defp meta(env, extra),
    do:
      Map.merge(
        %{env_id: env.id, key_kind: :pk, region: nil, ip: "203.0.113.7", user_agent: "UA/1"},
        extra
      )

  defp enforce(events, env, config \\ %{}, meta \\ %{}),
    do: Consent.enforce(List.wrap(events), Map.merge(Consent.default(), config), meta(env, meta))

  defp props(ev), do: :json.decode(elem(ev, 8))

  describe "region map (auto, OD-20/OD-21)" do
    test "EEA, CH, GB and BR are opt_in; the US (any state) and the rest opt_out; unknown is opt_in" do
      map = Consent.default_region_map()

      for r <- ~w(DE FR IE PL SE NO IS LI CH GB BR DE-BY UK RE GP AX JE GG IM EU) do
        assert Consent.region_mode(map, r) == :opt_in, r
      end

      for r <- ~w(US US-CA US-TX US-NY CA JP AU IN),
          do: assert(Consent.region_mode(map, r) == :opt_out, r)

      assert Consent.region_mode(map, nil) == :opt_in
    end

    test "no region maps to cookieless by default" do
      refute :cookieless in Map.values(Consent.default_region_map())
    end

    test "env overrides: an exact subdivision wins over its country, then `*`" do
      map =
        Map.merge(Consent.default_region_map(), %{
          "GB" => :opt_out,
          "US-CA" => :opt_in,
          "*" => :cookieless
        })

      assert Consent.region_mode(map, "GB") == :opt_out
      assert Consent.region_mode(map, "US-CA") == :opt_in
      assert Consent.region_mode(map, "US-TX") == :cookieless
      assert Consent.region_mode(map, "DE") == :opt_in
    end

    test "server keys under auto are :server; explicit modes apply to every key" do
      assert Consent.mode(Consent.default(), %{key_kind: :sk, region: "DE"}) == :server
      assert Consent.mode(Consent.default(), %{key_kind: :pk, region: "DE"}) == :opt_in
      assert Consent.mode(%{Consent.default() | mode: :opt_in}, %{key_kind: :sk}) == :opt_in
    end
  end

  describe "no consent state (PRESENT unset) per region" do
    test "EEA, UK and unknown regions drop the events, counted as consent_dropped", %{env: env} do
      for region <- ["DE", "GB", nil] do
        assert {[], %{consent_dropped: 2}} ==
                 enforce([ev("a", 0), ev("b", 0)], env, %{}, %{region: region})
      end
    end

    test "US and other regions keep them with every purpose granted", %{env: env} do
      for region <- ["US", "US-CA", "JP"] do
        assert {[e], %{}} = enforce(ev("a", 0), env, %{}, %{region: region})
        assert elem(e, 6) == @all
        assert {elem(e, 2), elem(e, 3)} == {"anon-1", "user-1"}
      end
    end

    test "explicit env modes", %{env: env} do
      assert {[], %{consent_dropped: 1}} =
               enforce(ev("a", 0), env, %{mode: :opt_in}, %{region: "US"})

      assert {[e], _} = enforce(ev("a", 0), env, %{mode: :opt_out}, %{region: "DE"})
      assert elem(e, 6) == @all
      assert elem(e, 13) == true
    end
  end

  describe "a recorded consent state (PRESENT set)" do
    test "every purpose combination: kept iff analytics, stored as sent", %{env: env} do
      for bits <- 0..@all, region <- ["DE", "US"] do
        sent = bits ||| @present

        result =
          enforce(ev("a", sent, %{"$current_url" => "https://a.io/?utm_source=x"}), env, %{}, %{
            region: region
          })

        if band(bits, @analytics) == 0 do
          assert result == {[], %{consent_dropped: 1}}
        else
          {[e], %{}} = result
          assert elem(e, 6) == sent

          url = props(e)["$current_url"]

          if band(bits, @marketing) == 0,
            do: assert(url == "https://a.io/"),
            else: assert(url =~ "utm_source")
        end
      end
    end

    test "$consent is always kept, $flag_exposure is dropped without analytics", %{env: env} do
      consent = ev("$consent", @present, %{"purposes" => %{"analytics" => false}})

      assert {[kept], %{consent_dropped: 1}} =
               enforce([consent, ev("$flag_exposure", @present)], env)

      assert {elem(kept, 2), elem(kept, 3), elem(kept, 6)} == {"anon-1", "user-1", @present}
      assert props(kept) == %{"purposes" => %{"analytics" => false}, "mode" => "opt_in"}
      assert :json.decode(elem(kept, 9)) == %{"$marketing_opt_out" => true}
    end

    test "$consent carries only the record fields: the name is no bypass", %{env: env} do
      props = %{
        "source" => "banner",
        "policy_version" => "3",
        "$current_url" => "https://a.io/?gclid=1&email=a@b.c",
        "utm_source" => "x",
        "plan" => "pro"
      }

      {[e], %{}} =
        enforce(ev("$consent", @present, props, %{"email" => "a@b.c"}, %{"x" => 1}), env, %{}, %{
          region: "DE"
        })

      # the edge stamps the region and mode it applied; a client cannot set them
      assert props(e) == %{
               "source" => "banner",
               "policy_version" => "3",
               "region" => "DE",
               "mode" => "opt_in"
             }

      assert :json.decode(elem(e, 9)) == %{"$marketing_opt_out" => true}
      assert {elem(e, 10), elem(e, 11), elem(e, 12)} == {nil, [], []}
    end

    test "a $consent that grants marketing clears the profile flag", %{env: env} do
      {[e], %{}} = enforce(ev("$consent", @present ||| @all), env)
      assert :json.decode(elem(e, 9)) == %{"$marketing_opt_out" => false}
    end

    test "trust_sdk passes everything through", %{env: env} do
      events = [ev("a", 0), ev("b", @present)]
      assert {^events, %{}} = enforce(events, env, %{enforcement: :trust_sdk})
    end
  end

  describe "marketing denied" do
    test "strips campaign fields one by one and flags the user", %{env: env} do
      props = %{
        "utm_source" => "x",
        "$utm_campaign" => "y",
        "$initial_utm_medium" => "z",
        "gclid" => "g",
        "$fbclid" => "f",
        "msclkid" => "m",
        "ttclid" => "t",
        "plan" => "pro",
        "$referrer" => "https://ref.io/p?q=1&utm_source=x",
        "$current_url" => "https://a.io/p?utm_source=x&id=3&GCLID=y&utm_term#h",
        "$initial_current_url" => "https://a.io/?fbclid=1",
        "$host" => "a.io"
      }

      set = %{"utm_source" => "x", "name" => "Ann"}
      once = %{"$initial_utm_source" => "x", "$initial_referrer" => "https://r.io/?a=1"}

      {[e], %{}} = enforce(ev("view", @present ||| @analytics, props, set, once), env)

      assert props(e) == %{
               "plan" => "pro",
               "$referrer" => "https://ref.io/p",
               "$current_url" => "https://a.io/p?id=3#h",
               "$initial_current_url" => "https://a.io/",
               "$host" => "a.io"
             }

      assert :json.decode(elem(e, 9)) == %{"name" => "Ann", "$marketing_opt_out" => true}
      assert :json.decode(elem(e, 10)) == %{"$initial_referrer" => "https://r.io/"}
      assert {elem(e, 2), elem(e, 3)} == {"anon-1", "user-1"}
    end

    test "Sec-GPC denies marketing even when the SDK granted it", %{env: env} do
      {[e], %{}} =
        enforce(ev("view", 0, %{"utm_source" => "x"}), env, %{}, %{region: "US-CA", gpc: true})

      assert elem(e, 6) == band(@all, bnot(@marketing))
      assert props(e) == %{}
      assert :json.decode(elem(e, 9)) == %{"$marketing_opt_out" => true}
    end
  end

  describe "server keys" do
    test "under auto without a recorded state: analytics only, marketing stripped, no flag", %{
      env: env
    } do
      {[e], %{}} =
        enforce(ev("a", 0, %{"utm_source" => "x", "k" => 1}), env, %{}, %{key_kind: :sk})

      assert elem(e, 6) == @analytics
      assert props(e) == %{"k" => 1}
      assert elem(e, 9) == nil
    end

    test "a recorded state is used as sent", %{env: env} do
      {[e], %{}} = enforce(ev("a", @present ||| @all), env, %{}, %{key_kind: :sk})
      assert elem(e, 6) == (@present ||| @all)
    end

    test "cookieless keeps the identity a backend already knows", %{env: env} do
      {[e], %{}} =
        enforce(ev("a", 0, %{"$device_id" => "d"}, %{"n" => 1}), env, %{mode: :cookieless}, %{
          key_kind: :sk
        })

      assert {elem(e, 2), elem(e, 3)} == {"anon-1", "user-1"}
      assert props(e) == %{"$device_id" => "d"}
      assert :json.decode(elem(e, 9)) == %{"n" => 1}
      assert elem(e, 6) == (@cookieless ||| @analytics)
    end
  end

  describe "keep_identifiers?/3 (crash and feedback)" do
    test "cookieless strips them for publishable keys, a server key keeps them like its events",
         %{
           env: env
         } do
      config = %{Consent.default() | mode: :cookieless}
      refute Consent.keep_identifiers?(nil, config, meta(env, %{key_kind: :pk}))
      assert Consent.keep_identifiers?(nil, config, meta(env, %{key_kind: :sk}))

      assert Consent.keep_identifiers?(
               @cookieless,
               Consent.default(),
               meta(env, %{key_kind: :sk})
             )

      refute Consent.keep_identifiers?(@cookieless, Consent.default(), meta(env, %{}))
    end
  end

  describe "cookieless" do
    test "the SDK flag: daily id, no app user, device id or person properties, only analytics", %{
      env: env
    } do
      p = %{"$current_url" => "https://shop.io/x", "$device_id" => "d1", "k" => 1}

      {[a, b], %{}} =
        enforce(
          [
            ev("a", @cookieless, p, %{"email" => "a@b.c"}, %{"x" => 1}),
            ev("b", @cookieless ||| @present ||| @all, p)
          ],
          env,
          %{},
          %{region: "US"}
        )

      assert "ck_" <> rest = elem(a, 2)
      assert byte_size(rest) == 20
      assert elem(a, 2) == elem(b, 2)
      assert {elem(a, 3), elem(b, 3)} == {nil, nil}
      assert {elem(a, 13), elem(b, 13)} == {false, false}
      assert props(a) == %{"$current_url" => "https://shop.io/x", "k" => 1}
      # derived: analytics; recorded: marketing/personalization/replay/ai_logging removed
      assert elem(a, 6) == (@cookieless ||| @analytics)
      assert elem(b, 6) == (@cookieless ||| @present ||| @analytics)
      assert {elem(a, 9), elem(a, 10), elem(b, 9)} == {nil, nil, nil}
    end

    test "the env mode applies without the SDK flag, and a denial still drops", %{env: env} do
      {[e], %{consent_dropped: 1}} =
        enforce([ev("a", 0), ev("b", @present)], env, %{mode: :cookieless}, %{region: "DE"})

      assert "ck_" <> _ = elem(e, 2)
      assert band(elem(e, 6), @cookieless) != 0
    end

    test "cookieless is not consent-free: EEA without a choice is still dropped", %{env: env} do
      assert {[], %{consent_dropped: 1}} =
               enforce(ev("a", @cookieless), env, %{}, %{region: "FR"})
    end

    test "ids differ by visitor, host and day; salts older than yesterday are deleted", %{
      env: env
    } do
      today = ~D[2026-11-21]
      {:ok, id} = Cookieless.anonymous_id(env.id, "1.1.1.1", "UA", "a.io", today)
      assert {:ok, ^id} = Cookieless.anonymous_id(env.id, "1.1.1.1", "UA", "a.io", today)

      for {ip, ua, host, day} <- [
            {"1.1.1.2", "UA", "a.io", today},
            {"1.1.1.1", "UB", "a.io", today},
            {"1.1.1.1", "UA", "b.io", today},
            {"1.1.1.1", "UA", "a.io", Date.add(today, 1)}
          ] do
        assert {:ok, other} = Cookieless.anonymous_id(env.id, ip, ua, host, day)
        refute other == id
      end

      days = fn -> Repo.all(from s in Cookieless.Salt, select: s.day, order_by: s.day) end
      assert days.() == ["2026-11-21", "2026-11-22"]
      {:ok, _} = Cookieless.anonymous_id(env.id, "x", "y", "z", Date.add(today, 3))
      # new traffic deletes nothing: the RotateSalts cron does, traffic or not
      assert days.() == ["2026-11-21", "2026-11-22", "2026-11-24"]
      assert :ok = Cookieless.prune(Date.add(today, 3))
      assert days.() == ["2026-11-24"]
      assert :ok = Cookieless.prune(Date.add(today, 5))
      assert days.() == []
      assert :ets.lookup(:ket_cookieless_salts, {env.id, "2026-11-24"}) == []
    end

    test "RotateSalts is on the jobs crontab and prunes", %{env: env} do
      alias Ket.Compliance.Jobs.RotateSalts
      assert {_, RotateSalts} = RotateSalts.cron()
      assert RotateSalts.cron() in Ket.Compliance.jobs()[:crontab]
      assert Ket.Compliance.jobs() in Ket.Application.jobs()

      {:ok, _} = Cookieless.anonymous_id(env.id, "x", "y", "z", ~D[2020-01-01])
      assert :ok = RotateSalts.perform(%Oban.Job{})
      assert Repo.aggregate(Cookieless.Salt, :count) == 0
    end

    test "a failed salt read is cached briefly, not retried per event", %{env: env} do
      key = {env.id, "2026-11-21"}
      later = System.monotonic_time(:millisecond) + 60_000
      :ets.insert(:ket_cookieless_salts, {key, {:error, later}})
      assert :error = Cookieless.anonymous_id(env.id, "x", "y", "z", ~D[2026-11-21])
      assert Repo.aggregate(Cookieless.Salt, :count) == 0

      :ets.insert(:ket_cookieless_salts, {key, {:error, System.monotonic_time(:millisecond) - 1}})
      assert {:ok, _} = Cookieless.anonymous_id(env.id, "x", "y", "z", ~D[2026-11-21])
    end
  end

  describe "env config and the consent_configs Ops" do
    setup %{org: org, prj: prj} do
      mem = Repo.insert!(%Member{email: "a@b.c"})
      Repo.insert!(%ProjectGrant{project_id: prj.id, member_id: mem.id, role: "project_admin"})

      %{
        admin: %Actor{kind: :system, id: "system", org_id: org.id},
        member: %Actor{kind: :member, id: mem.id, org_id: org.id}
      }
    end

    test "a new env is auto, strict, with the default map", %{env: env, member: member} do
      assert Consent.config(env.id) == Consent.default()

      assert {:ok, %{mode: "auto", enforcement: "strict", region_overrides: %{}, region_map: map}} =
               Ops.run("consent_configs.get", member, %{"env_id" => env.id})

      assert {map["DE"], map["US-CA"], map["*"]} == {"opt_in", nil, "opt_out"}
    end

    test "update changes the edge config at once and is audited", %{env: env, admin: admin} do
      assert Consent.config(env.id).region_map["GB"] == :opt_in

      assert {:ok, %{region_overrides: %{"GB" => "opt_out"}, region_map: %{"GB" => "opt_out"}}} =
               Ops.run("consent_configs.update", admin, %{
                 "env_id" => env.id,
                 "region_overrides" => %{"GB" => "opt_out"}
               })

      assert %{mode: :auto, region_map: %{"GB" => :opt_out, "DE" => :opt_in}} =
               Consent.config(env.id)

      assert {:ok, %{mode: "opt_in", region_overrides: %{"GB" => "opt_out"}}} =
               Ops.run("consent_configs.update", admin, %{"env_id" => env.id, "mode" => "opt_in"})

      assert Consent.config(env.id).mode == :opt_in

      assert Repo.aggregate(
               from(a in "audit_entries", where: a.op == "consent_configs.update"),
               :count
             ) == 2
    end

    test "invalid regions are rejected; members need compliance:admin to update",
         %{env: env, admin: admin, member: member} do
      assert {:error, %{code: :invalid_input}} =
               Ops.run("consent_configs.update", admin, %{
                 "env_id" => env.id,
                 "region_overrides" => %{"Germany" => "opt_in"}
               })

      assert {:error, %{code: :invalid_input}} =
               Ops.run("consent_configs.update", admin, %{
                 "env_id" => env.id,
                 "region_overrides" => %{"DE" => "auto"}
               })

      assert {:error, %{code: :forbidden}} =
               Ops.run("consent_configs.update", member, %{
                 "env_id" => env.id,
                 "mode" => "opt_out"
               })
    end

    test "update re-reads the env: a settings key written after the target was loaded survives",
         %{env: env, admin: admin} do
      alias Ket.Ops.ConsentConfigs.Update
      {:ok, _} = Tenancy.set_require_verified_identity(env, false)
      input = %Update.Input{env_id: env.id, mode: "opt_out"}
      # `env` is the stale struct the Op target resolved before the identity write
      assert {:ok, _, _} = Update.run(admin, input, target: %{env: env})

      settings = Tenancy.get_environment(env.id).settings

      assert {settings["require_verified_identity"], settings["consent"]["mode"]} ==
               {false, "opt_out"}
    end

    test "agents always need approval" do
      {:ok, op} = Ops.fetch("consent_configs.update")
      assert {op.confirm, op.permission} == {:always, "compliance:admin"}
    end
  end
end
