defmodule Ket.Compliance.ConsentRecordsTest do
  # #92: the banner config, the SDK bootstrap per region, consent transitions per region and the proof ledger
  # (`$consent` → consent_records → `consent_records.list`) against a real ClickHouse. The consent config cache, the
  # key cache and the boot env are node-global: not async.
  use Ket.AnalyticsCase, repo: true

  import Bitwise
  import Plug.Conn
  import Plug.Test

  alias Ket.{Actor, Keys, Ops, Tenancy}
  alias Ket.Compliance.{Banner, Consent, Records}
  alias Ket.Ingest.{RateLimit, Rows}
  alias Ket.QueryFixture, as: F
  alias Ket.Tenancy.{Member, ProjectGrant}
  alias KetWeb.PathDispatch

  @analytics 0x01
  @marketing 0x02
  @all 0x1F
  @present 0x4000
  @host System.get_env("KET_DEPS_HOST", "127.0.0.1")

  defmodule FakeRegion do
    @moduledoc false
    # the request runs in the test process (Plug.Test): the region comes from its dictionary
    def lookup(_ip), do: Process.get(:fake_region)
  end

  setup_all do
    fx = F.setup_db()
    boot = Application.get_env(:ket, :boot, [])

    Application.put_env(
      :ket,
      :boot,
      Keyword.put(boot, :ch_url, "http://ket:ket@#{@host}:18123/#{fx.db}")
    )

    on_exit(fn ->
      Application.put_env(:ket, :boot, boot)
      F.drop(fx)
    end)

    %{fx: fx}
  end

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

    {:ok, pk, _} = Keys.issue(%{kind: :pk, org_id: org.id, env_id: env.id, name: "pk"})
    {:ok, sk, _} = Keys.issue(%{kind: :sk, org_id: org.id, env_id: env.id, name: "sk"})
    mem = Repo.insert!(%Member{email: "a@b.c"})
    Repo.insert!(%ProjectGrant{project_id: prj.id, member_id: mem.id, role: "project_admin"})

    :ets.delete_all_objects(RateLimit.table())
    Consent.invalidate(env.id)
    old = Application.get_env(:ket, :ingest)
    Application.put_env(:ket, :ingest, Keyword.put(old, :region_lookup, FakeRegion))
    on_exit(fn -> Application.put_env(:ket, :ingest, old) end)

    %{
      env: env,
      pk: pk,
      sk: sk,
      admin: %Actor{kind: :system, id: "system", org_id: org.id},
      member: %Actor{kind: :member, id: mem.id, org_id: org.id}
    }
  end

  defp bootstrap(key, region, opts \\ []) do
    Process.put(:fake_region, region)

    conn =
      :get
      |> conn("/f/v1/bootstrap" <> Keyword.get(opts, :query, ""))
      |> put_req_header("authorization", "Bearer " <> key)
      |> then(&if(opts[:gpc], do: put_req_header(&1, "sec-gpc", "1"), else: &1))
      |> PathDispatch.call(PathDispatch.init([]))

    assert conn.status == 200, conn.resp_body
    Jason.decode!(conn.resp_body)
  end

  defp configure(admin, env, params),
    do: Ops.run("consent_configs.update", admin, Map.put(params, "env_id", env.id))

  defp ev(name, consent, props \\ %{}, anon \\ "anon-1", ts \\ 1_763_632_800_000) do
    {name, ts, anon, nil, <<1::128>>, nil, consent, :crypto.strong_rand_bytes(16),
     Jason.encode!(props), nil, nil, [], [], false}
  end

  defp enforce(events, env, region),
    do:
      Consent.enforce(events, Consent.config(env.id), %{
        env_id: env.id,
        key_kind: :pk,
        region: region,
        ip: "203.0.113.7",
        user_agent: "UA/1"
      })

  describe "banner config" do
    test "defaults, validation and a derived version" do
      b = Banner.default()

      assert {b.layout, b.purposes, b.reprompt_days, b.show_only_opt_in} ==
               {"bar", ~w(analytics marketing personalization), 365, false}

      assert {:ok, clean} =
               Banner.validate(%{
                 "layout" => "modal",
                 "purposes" => ["marketing", "analytics"],
                 "texts" => %{
                   "de" => %{"title" => "Datenschutz"},
                   "pt-BR" => %{"save" => "Salvar"}
                 },
                 "links" => %{"privacy_policy" => "https://a.io/privacy"},
                 "policy_version" => "3",
                 "reprompt_days" => 180
               })

      # purposes are kept in bit order
      assert clean["purposes"] == ["analytics", "marketing"]
      refute Banner.version(clean) == Banner.version(Map.put(clean, "layout", "bar"))
      assert Banner.version(clean) == Banner.version(clean)

      for bad <- [
            %{"layout" => "popup"},
            %{"purposes" => ["necessary"]},
            %{"texts" => %{"Deutsch" => %{"title" => "x"}}},
            %{"texts" => %{"de" => %{"headline" => "x"}}},
            %{"links" => %{"privacy_policy" => "javascript:alert(1)"}},
            %{"reprompt_days" => 0},
            %{"colour" => "red"}
          ] do
        assert {:error, %{code: :invalid_input}} = Banner.validate(bad), inspect(bad)
      end
    end

    test "consent_configs.update stores the banner, get returns it, invalid input is rejected",
         %{env: env, admin: admin, member: member} do
      assert {:ok, %{banner: %{layout: "box", policy_version: "7", version: v}}} =
               configure(admin, env, %{"banner" => %{"layout" => "box", "policy_version" => "7"}})

      assert {:ok, %{banner: %{layout: "box", version: ^v}}} =
               Ops.run("consent_configs.get", member, %{"env_id" => env.id})

      assert Consent.config(env.id).banner.layout == "box"

      assert {:error, %{code: :invalid_input}} =
               configure(admin, env, %{"banner" => %{"links" => %{"privacy_policy" => "ftp://x"}}})

      # other fields keep the banner
      assert {:ok, %{mode: "opt_in", banner: %{layout: "box"}}} =
               configure(admin, env, %{"mode" => "opt_in"})
    end
  end

  describe "GET /f/v1/bootstrap per region" do
    test "auto: EEA, CH, GB and BR opt_in; US states and the rest opt_out; unknown opt_in", %{
      pk: pk
    } do
      for {region, mode} <- [
            {"DE", "opt_in"},
            {"FR", "opt_in"},
            {"CH", "opt_in"},
            {"GB", "opt_in"},
            {"BR", "opt_in"},
            {"US-CA", "opt_out"},
            {"US", "opt_out"},
            {"JP", "opt_out"},
            {nil, "opt_in"}
          ] do
        assert %{"consent_region" => ^region, "consent_mode" => ^mode, "banner" => banner} =
                 bootstrap(pk, region)

        assert banner["show"] == true and banner["layout"] == "bar"
      end
    end

    test "overrides, show_only_opt_in, cookieless and GPC", %{env: env, pk: pk, admin: admin} do
      {:ok, _} =
        configure(admin, env, %{
          "region_overrides" => %{"GB" => "opt_out", "NL" => "cookieless"},
          "banner" => %{"show_only_opt_in" => true}
        })

      assert %{"consent_mode" => "opt_out", "banner" => %{"show" => false}} = bootstrap(pk, "GB")

      assert %{"consent_mode" => "cookieless", "banner" => %{"show" => false}} =
               bootstrap(pk, "NL")

      assert %{"consent_mode" => "opt_in", "banner" => %{"show" => true}} = bootstrap(pk, "DE")
      assert %{"gpc" => true} = bootstrap(pk, "US-CA", gpc: true)
      assert %{"gpc" => false} = bootstrap(pk, "US-CA")

      {:ok, _} = configure(admin, env, %{"mode" => "opt_out"})
      assert %{"consent_mode" => "opt_out"} = bootstrap(pk, "DE")
    end

    test "a server key names the end user's region (SSR); its own IP is never looked up", %{
      sk: sk
    } do
      assert %{"consent_region" => "DE", "consent_mode" => "opt_in"} =
               bootstrap(sk, "US", query: "?region=de")

      assert %{"consent_region" => nil, "consent_mode" => "opt_in"} = bootstrap(sk, "US")
    end

    test "every install serves the banner's shadcn registry item" do
      conn = :get |> conn("/r/consent-banner.json") |> PathDispatch.call(PathDispatch.init([]))
      assert conn.status == 200

      assert %{"name" => "consent-banner", "files" => [%{"content" => src}]} =
               Jason.decode!(conn.resp_body)

      assert src =~ "export function ConsentBanner"

      assert :get
             |> conn("/r/other.json")
             |> PathDispatch.call(PathDispatch.init([]))
             |> Map.get(:status) == 404
    end

    test "a key is required" do
      conn = :get |> conn("/f/v1/bootstrap") |> PathDispatch.call(PathDispatch.init([]))
      assert conn.status == 401
    end
  end

  describe "consent transitions per region" do
    test "opt_in region: nothing before a decision, analytics after a grant, nothing after a revoke",
         %{env: env} do
      assert {[], %{consent_dropped: 1}} = enforce([ev("a", 0)], env, "DE")

      grant = @present ||| @analytics

      assert {[c, a], %{}} =
               enforce([ev("$consent", grant), ev("a", grant, %{"utm_source" => "x"})], env, "DE")

      assert Jason.decode!(elem(c, 8)) == %{"region" => "DE", "mode" => "opt_in"}
      # marketing was not granted: campaign fields are stripped
      assert {elem(a, 6), Jason.decode!(elem(a, 8))} == {grant, %{}}

      assert {[_consent], %{consent_dropped: 1}} =
               enforce([ev("$consent", @present), ev("b", @present)], env, "DE")
    end

    test "opt_out region: everything until denied; a marketing-only revoke keeps analytics", %{
      env: env
    } do
      assert {[a], %{}} = enforce([ev("a", 0, %{"utm_source" => "x"})], env, "US-CA")
      assert {elem(a, 6), Jason.decode!(elem(a, 8))} == {@all, %{"utm_source" => "x"}}

      partial = @present ||| band(@all, bnot(@marketing))

      assert {[c, b], %{}} =
               enforce(
                 [ev("$consent", partial), ev("b", partial, %{"gclid" => "g"})],
                 env,
                 "US-CA"
               )

      assert Jason.decode!(elem(c, 8))["mode"] == "opt_out"
      assert Jason.decode!(elem(b, 8)) == %{}

      assert {[_], %{consent_dropped: 1}} =
               enforce([ev("$consent", @present), ev("c", @present)], env, "US-CA")
    end

    test "cookieless region: analytics with a daily id, nothing else", %{env: env, admin: admin} do
      {:ok, _} = configure(admin, env, %{"region_overrides" => %{"NL" => "cookieless"}})
      assert {[a], %{}} = enforce([ev("a", @present ||| @all)], env, "NL")
      assert "ck_" <> _ = elem(a, 2)
      assert band(elem(a, 6), @all) == @analytics
    end
  end

  describe "consent_records (ClickHouse) and consent_records.list" do
    defp record!(fx, env, consent, props, anon, region, ts \\ 1_763_632_800_000) do
      {[rec], %{}} = enforce([ev("$consent", consent, props, anon, ts)], env, region)
      assert {1, _} = Rows.encode(:events, env.id, [rec])
      {1, data} = Rows.encode(:consent_records, env.id, [rec])

      :ok =
        Ket.Analytics.insert_encoded("#{fx.db}.consent_records", data,
          columns: Rows.columns(:consent_records),
          conn: fx.w,
          settings: [insert_deduplicate: 0]
        )

      elem(rec, 7)
    end

    defp list(fx, actor, env, params),
      do: Ops.run("consent_records.list", actor, Map.put(params, "env_id", env.id), conn: fx.r)

    test "rows carry the record; list pages, filters and masks without pii:read",
         %{fx: fx, env: env, admin: admin, member: member} do
      props = %{
        "purposes" => %{"analytics" => "granted", "marketing" => "denied"},
        "policy_version" => "3",
        "banner_version" => "abc",
        "source" => "banner",
        "gpc" => true,
        "tcf" => "CPx",
        "plan" => "dropped"
      }

      record!(fx, env, @present ||| @analytics, props, "anon-1", "DE")

      record!(
        fx,
        env,
        @present ||| @all,
        %{"source" => "api"},
        "anon-2",
        "US-CA",
        1_763_632_900_000
      )

      assert {:ok, %{records: [r2, r1], next: nil}} = list(fx, admin, env, %{})

      assert %{
               distinct_id: "anon-1",
               anonymous_id: "anon-1",
               app_user_id: nil,
               consent: 0x4001,
               granted: ["analytics"],
               purposes: %{"analytics" => "granted", "marketing" => "denied"},
               policy_version: "3",
               banner_version: "abc",
               source: "banner",
               gpc: true,
               tcf: "CPx",
               region: "DE",
               mode: "opt_in"
             } = r1

      # GPC was not on the request: the edge kept the sent marketing grant
      assert {r2.region, r2.mode, r2.source, length(r2.granted)} == {"US-CA", "opt_out", "api", 5}

      # project_admin reads the compliance center with pii:read; without it the ids are masked
      assert {:ok, %{records: [%{distinct_id: "anon-1"}]}} =
               list(fx, member, env, %{"user" => "anon-1"})

      assert {:ok, %{records: [%{distinct_id: nil, anonymous_id: nil, user_id: uid}]}} =
               Records.list(env.id, %{region: "DE"},
                 conn: fx.r,
                 database: fx.db,
                 mask_pii: true
               )

      assert uid == r1.user_id

      assert {:ok, %{records: [only], next: next}} = list(fx, admin, env, %{"limit" => 1})
      assert only.id == r2.id
      assert {:ok, %{records: [^r1], next: nil}} = list(fx, admin, env, %{"after" => next})
      assert {:ok, %{records: [^r2]}} = list(fx, admin, env, %{"source" => "api"})
      assert {:ok, %{records: [^r1]}} = list(fx, admin, env, %{"region" => "DE"})
      assert {:error, %{code: :invalid_input}} = list(fx, admin, env, %{"after" => "nope"})
    end

    test "without pii:read the Op masks ids and refuses the user filter",
         %{fx: fx, env: env, admin: admin} do
      record!(fx, env, @present ||| @analytics, %{}, "anon-m", "DE")
      # compliance:read without pii:read
      sk = %Actor{
        kind: :api_key,
        key_kind: :sk,
        id: "key_x",
        org_id: admin.org_id,
        scopes: ["compliance:read"]
      }

      assert {:ok, %{records: [r]}} = list(fx, sk, env, %{})
      assert {r.distinct_id, r.anonymous_id, r.app_user_id} == {nil, nil, nil}
      assert {:error, %{code: :forbidden}} = list(fx, sk, env, %{"user" => "anon-m"})
    end

    test "a TCF string cut at 8 KiB stays valid UTF-8", %{fx: fx, env: env, admin: admin} do
      tcf = String.duplicate("a", 8191) <> "é"
      record!(fx, env, @present, %{"tcf" => tcf}, "anon-t", "DE")
      assert {:ok, %{records: [r]}} = list(fx, admin, env, %{})
      assert r.tcf == String.duplicate("a", 8191)
      assert Jason.encode!(r)
    end

    test "a Sec-GPC request records gpc true over the client property", %{env: env} do
      meta = %{env_id: env.id, key_kind: :pk, region: "US-CA", ip: "203.0.113.7", gpc: true}
      ev = ev("$consent", @present ||| @all, %{"gpc" => false})
      assert {[rec], %{}} = Consent.enforce([ev], Consent.config(env.id), meta)
      assert %{"gpc" => true} = Jason.decode!(elem(rec, 8))
    end

    test "rows keep the 5-year proof retention, not the event retention", %{fx: fx, env: env} do
      record!(fx, env, @present, %{}, "anon-9", "FR")

      %{rows: [[days]]} =
        F.exec!(
          fx,
          "SELECT retention_days FROM #{fx.db}.consent_records WHERE distinct_id = 'anon-9'"
        )

      assert days == 1825
    end
  end
end
