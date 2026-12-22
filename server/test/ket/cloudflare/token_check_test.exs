defmodule Ket.Cloudflare.TokenCheckTest do
  # #579 (28 §3, §7, §8.3, §24): the client, the token check per permission set, connect and status, the `cloudflare`
  # kind's health, against Ket.Test.FakeCloudflare. Node-global app env: not async.
  use Ket.RepoCase, async: false

  import ExUnit.CaptureLog

  alias Ket.{Actor, Error, Integrations, Ops, Tenancy}
  alias Ket.Audit.Entry
  alias Ket.Cloudflare.{Client, Destinations, Kind, TokenCheck}
  alias Ket.Integrations.Integration
  alias Ket.Obs.Federation
  alias Ket.Tenancy.{Member, Membership}
  alias Ket.Test.FakeCloudflare

  setup do
    saved = Application.get_env(:ket, Ket.Cloudflare, [])
    fake = FakeCloudflare.start()

    Application.put_env(
      :ket,
      Ket.Cloudflare,
      Keyword.merge(saved, api_url: fake.url <> "/", allow_hosts: ["127.0.0.1"])
    )

    on_exit(fn ->
      FakeCloudflare.stop(fake)
      Application.put_env(:ket, Ket.Cloudflare, saved)
    end)

    # a limit is kept per token on the node: every test has its own
    token = "cfut_" <> Base.encode16(:crypto.strong_rand_bytes(20), case: :lower)
    FakeCloudflare.put_token(fake, token)

    {:ok, org} = Tenancy.create_org(%{slug: "acme", name: "Acme"})
    {:ok, prj} = Tenancy.create_project(%{org_id: org.id, slug: "app", name: "App"})

    {:ok, env} =
      Tenancy.create_environment(%{project_id: prj.id, slug: "prod", name: "P", kind: :custom})

    m = Repo.insert!(%Member{email: "o@b.c"})
    Repo.insert!(%Membership{org_id: org.id, member_id: m.id, role: "owner"})

    %{
      fake: fake,
      token: token,
      org: org.id,
      prj: prj.id,
      env: env.id,
      owner: %Actor{kind: :member, id: m.id, org_id: org.id, request_id: "r1"}
    }
  end

  defp op(c, name, input),
    do: Ops.run("cloudflare." <> name, c.owner, Map.put(input, "org_id", c.org))

  describe "client" do
    test "one bearer token, percent-encoded segments, the envelope and the request id", c do
      assert {:ok, [%{"id" => "shop-api"}], %{request_id: "8f3a1c2d4e5f0-AMS"}} =
               Client.request(c.token, "GET", ["accounts", "acc-1", "workers", "scripts"])

      assert {:error, %Error{code: :forbidden}} =
               Client.request(c.token, "GET", ["accounts", "../zones", "workers", "scripts"])

      assert [_, %{path: ["accounts", "..%2Fzones" | _]}] =
               c.fake |> FakeCloudflare.calls() |> decoded()

      assert %{remaining: 1198, reset_at: %DateTime{}, paused_until: nil} = Client.limits(c.token)
      assert Client.limits("other") == nil
    end

    # path_info is decoded by the server; the raw path is not kept
    defp decoded(calls),
      do:
        Enum.map(calls, fn m -> %{m | path: Enum.map(m.path, &String.replace(&1, "/", "%2F"))} end)

    test "lists every page, with or without result_info", c do
      rows = for i <- 1..12, do: %{id: "d#{i}", name: "d#{i}"}
      accounts = for i <- 1..120, do: {"acc-#{i}", "A#{i}"}
      FakeCloudflare.put_token(c.fake, c.token, destinations: rows, accounts: accounts)
      path = ["accounts", "acc-1", "workers", "observability", "destinations"]

      assert {:ok, got, false} = Client.list(c.token, path, per_page: 5, per_page_param: :perPage)
      assert length(got) == 12
      assert {:ok, got, false} = Client.list(c.token, ["accounts"])
      assert length(got) == 120

      # at most 20 pages
      FakeCloudflare.put_token(c.fake, c.token, accounts: for(i <- 1..30, do: {"a#{i}", "A"}))
      assert {:ok, got, true} = Client.list(c.token, ["accounts"], per_page: 1)
      assert length(got) == 20

      boot = Application.get_env(:ket, :boot, [])
      Application.put_env(:ket, :boot, Keyword.put(boot, :cloudflare_api_max_pages, 2))
      on_exit(fn -> Application.put_env(:ket, :boot, boot) end)
      assert {:ok, [_, _], true} = Client.list(c.token, ["accounts"], per_page: 1)
    end

    test "refusals name the permission; a 429 pauses the token; no redirect is followed", c do
      FakeCloudflare.put_token(c.fake, c.token, can: [:accounts])
      path = ["accounts", "acc-1", "workers", "scripts"]
      opts = [permission: "Account · Workers Scripts · Read"]

      assert {:error, %Error{code: :forbidden, message: m, details: d}} =
               Client.request(c.token, "GET", path, opts)

      assert m =~ "10000: Authentication error" and m =~ "Account · Workers Scripts · Read"
      assert %{reason: "not_authorized", cf_code: 10_000} = d

      assert {:error, %Error{code: :forbidden, details: %{reason: "not_authorized"}}} =
               Client.graphql(c.token, "query", %{account: "acc-1"})

      FakeCloudflare.throttle(c.fake, 1, 45)

      assert {:error, %Error{code: :rate_limited, details: %{retry_after: s}}} =
               Client.request(c.token, "GET", path)

      assert s in 44..45
      n = length(FakeCloudflare.calls(c.fake))
      assert {:error, %Error{code: :rate_limited}} = Client.request(c.token, "GET", path)
      assert length(FakeCloudflare.calls(c.fake)) == n
      assert %{paused_until: %DateTime{}} = Client.limits(c.token)

      FakeCloudflare.redirect(c.fake)

      assert {:error, %Error{code: :upstream_error, details: %{reason: "redirect"}}} =
               Client.request("another-token", "GET", path)
    end

    test "a private address is refused without the test allowance, and errors never carry the token",
         c do
      cfg = Application.get_env(:ket, Ket.Cloudflare)
      Application.put_env(:ket, Ket.Cloudflare, Keyword.delete(cfg, :allow_hosts))

      log =
        capture_log(fn ->
          assert {:error, %Error{details: %{reason: "transport"}} = e} =
                   Client.request(c.token, "GET", ["user", "tokens", "verify"])

          refute inspect(e) =~ c.token
        end)

      refute log =~ c.token
    end
  end

  describe "token check" do
    @read %{
      destinations: :destinations_read,
      scripts: :scripts_read,
      logpush: :logpush_read,
      zone_logpush: :zone_logpush_read,
      analytics: :analytics_read
    }

    test "reports every permission set", c do
      all = Map.keys(@read)

      # everything, nothing, each one alone and each one missing
      for can <- [all, []] ++ Enum.map(all, &[&1]) ++ Enum.map(all, &List.delete(all, &1)) do
        FakeCloudflare.put_token(c.fake, c.token, can: [:accounts, :zones | can])
        assert {:ok, check} = op(c, "token_check", %{"token" => c.token})

        for {permission, feature} <- @read do
          assert check.can[feature] == permission in can, "#{feature} with #{inspect(can)}"
        end

        # a write is never tried: unknown, or refused with its read
        assert check.can.destinations_write == if(:destinations in can, do: nil, else: false)

        assert check.can.zone_logpush_write == if(:zone_logpush in can, do: nil, else: false)

        missing = MapSet.new(check.missing, & &1.feature)
        refused = for {k, false} <- check.can, into: MapSet.new(), do: to_string(k)
        assert missing == refused
      end

      FakeCloudflare.put_token(c.fake, c.token, can: [:accounts, :zones])
      {:ok, check} = op(c, "token_check", %{"token" => c.token})

      assert %{
               feature: "destinations_write",
               permission: "Account · Workers Observability · Edit"
             } in check.missing

      # only reads were sent
      methods =
        for %{method: m, path: p} <- FakeCloudflare.calls(c.fake), uniq: true, do: {m, hd(p)}

      assert Enum.all?(methods, fn {m, p} -> m == "GET" or p == "graphql" end)
    end

    test "kind, expiry, accounts and zones; a feature must be allowed in every account", c do
      FakeCloudflare.put_token(c.fake, c.token,
        expires_on: "2030-01-01T00:00:00Z",
        accounts: [{"acc-1", "Shop"}, {"acc-2", "Lab"}]
      )

      assert {:ok, check} = op(c, "token_check", %{"token" => "  Bearer #{c.token}\n"})
      assert {check.kind, check.expires_at} == {"user", "2030-01-01T00:00:00Z"}
      assert Enum.map(check.accounts, & &1.id) == ["acc-1", "acc-2"]
      assert check.zones == [%{id: "zone-1", name: "example.com", account_id: "acc-1"}]
      assert check.can.scripts_read == true
      # acc-2 has no zone to read
      assert check.can.zone_logpush_read == nil
      refute inspect(check) =~ c.token

      # a failure that is no refusal is unknown, not missing
      FakeCloudflare.break(c.fake, ~r"workers/scripts")
      assert {:ok, check} = TokenCheck.run(c.token)
      assert check.can.scripts_read == nil
      assert check.missing == []

      assert [%{feature: "scripts_read", reason: "Cloudflare's API answered" <> _}] =
               check.not_checked

      # without the permission to list zones there is no zone to try
      FakeCloudflare.put_token(c.fake, c.token, can: FakeCloudflare.permissions() -- [:zones])
      {:ok, check} = TokenCheck.run(c.token)
      zone = Enum.find(check.not_checked, &(&1.feature == "zone_logpush_read"))
      assert zone.reason =~ "Zone · Zone · Read"
    end

    test "one time limit for the whole check: what was not reached is reported", c do
      boot = Application.get_env(:ket, :boot, [])
      on_exit(fn -> Application.put_env(:ket, :boot, boot) end)

      limit =
        &Application.put_env(
          :ket,
          :boot,
          Keyword.put(boot, :cloudflare_token_check_timeout_ms, &1)
        )

      limit.(2_000)
      FakeCloudflare.hang(c.fake, ~r"workers/scripts")

      capture_log(fn ->
        assert {:ok, check} = op(c, "token_check", %{"token" => c.token})
        assert %{destinations_read: true, scripts_read: nil, logpush_read: nil} = check.can

        assert Enum.map(check.not_checked, & &1.feature) ==
                 ~w(analytics_read logpush_read scripts_read zone_logpush_read)

        for %{reason: r} <- check.not_checked,
            do: assert(r =~ "KET_CLOUDFLARE_TOKEN_CHECK_TIMEOUT_MS")

        # nothing is asked after the limit
        assert %{path: ["accounts", "acc-1", "workers", "scripts"]} =
                 List.last(FakeCloudflare.calls(c.fake))

        limit.(200)
        FakeCloudflare.hang(c.fake, ~r"tokens/verify")

        assert {:error, %Error{code: :upstream_error, details: %{reason: "deadline"}}} =
                 TokenCheck.run(c.token)
      end)
    end

    test "account-owned tokens verify at their account", c do
      cfat = "cfat_" <> String.replace_prefix(c.token, "cfut_", "")
      FakeCloudflare.put_token(c.fake, cfat, kind: :account)
      assert {:ok, %{kind: "account"}} = TokenCheck.run(cfat)

      # one that cannot list its account needs the id
      FakeCloudflare.put_token(c.fake, cfat, kind: :account, can: [:scripts])

      assert {:error, %Error{details: %{reason: "account_id_required"}}} = TokenCheck.run(cfat)
      assert {:ok, %{accounts: [%{id: "acc-1"}]}} = TokenCheck.run(cfat, account_id: "acc-1")
      assert {:error, %Error{}} = TokenCheck.run(cfat, account_id: "acc-9")

      # an older account token has no prefix
      old = "v1_" <> String.replace_prefix(c.token, "cfut_", "")
      FakeCloudflare.put_token(c.fake, old, kind: :account)
      assert {:ok, %{kind: "account"}} = TokenCheck.run(old)
    end

    test "the Global API Key is refused before any call; unusable tokens say why", c do
      for key <- ["cfk_" <> String.duplicate("a", 40), String.duplicate("0a", 18) <> "f"] do
        assert {:error, %Error{code: :invalid_input, message: m, details: d}} =
                 op(c, "token_check", %{"token" => key})

        assert d.reason == "global_api_key"
        assert m =~ "Global API Key"
        refute m =~ key

        assert {:error, %Error{details: %{reason: "global_api_key"}}} =
                 op(c, "connect", %{"token" => key})

        assert {:error, %Error{code: :invalid_input}} =
                 Ops.run("integrations.create", c.owner, %{
                   "org_id" => c.org,
                   "kind" => "cloudflare",
                   "name" => "cf",
                   "credentials" => %{"token" => key}
                 })
      end

      assert FakeCloudflare.calls(c.fake) == []

      assert {:error, %Error{details: %{reason: "token_rejected"}}} =
               TokenCheck.run("mistyped-token")

      assert {:error, %Error{details: %{reason: "token_malformed"}}} = TokenCheck.run("two words")

      for status <- ["disabled", "expired"] do
        FakeCloudflare.put_token(c.fake, c.token, status: status)
        reason = "token_" <> status
        assert {:error, %Error{details: %{reason: ^reason}}} = TokenCheck.run(c.token)
      end

      FakeCloudflare.put_token(c.fake, c.token, accounts: [])
      assert {:error, %Error{details: %{reason: "no_account"}}} = TokenCheck.run(c.token)
    end
  end

  describe "connect" do
    test "stores the checked token; status, rotation and the audit never show it", c do
      log =
        capture_log(fn ->
          assert {:ok, %{connection: conn, check: %{kind: "user"}}} =
                   op(c, "connect", %{"token" => " #{c.token} ", "env_id" => c.env})

          assert %{name: "cloudflare", token_set: true, account_ids: ["acc-1"]} = conn
          assert conn.env_id == c.env

          i = Repo.get!(Integration, conn.id)
          assert "otel_push_setup" in i.provides
          assert {:ok, %{credentials: %{"token" => stored}}} = Integrations.resolved(i, nil)
          assert stored == c.token

          {:ok, %{destinations: [d]}} =
            Ops.run("cloudflare_destinations.create", c.owner, %{
              "env_id" => c.env,
              "signals" => ["traces"],
              "integration" => "cloudflare"
            })

          assert d.integration_id == conn.id
          assert {:ok, %{account_id: "acc-1"}} = Destinations.fetch(d.id)
          assert {:ok, status} = op(c, "status", %{"id" => "cloudflare"})
          assert [%{id: id}] = status.destinations
          assert id == d.id
          assert status.connection.rate_limit.remaining < 1200
          refute inspect(status) =~ c.token

          # a new token must reach the connection's accounts
          other = c.token <> "b"
          FakeCloudflare.put_token(c.fake, other, accounts: [{"acc-2", "Lab"}])

          assert {:error, %Error{details: %{reason: "account_not_visible"}}} =
                   op(c, "connect", %{"token" => other, "id" => conn.id})

          FakeCloudflare.put_token(c.fake, other, accounts: [{"acc-1", "Shop"}, {"acc-2", "Lab"}])

          assert {:ok, %{connection: %{account_ids: ["acc-1"], env_id: env}}} =
                   op(c, "connect", %{"token" => other, "id" => conn.id})

          assert env == c.env
          i = Repo.get!(Integration, conn.id)
          assert {:ok, %{credentials: %{"token" => ^other}}} = Integrations.resolved(i, nil)

          # a deleted connection leaves its destinations working
          {:ok, _} =
            Ops.run("integrations.delete", c.owner, %{"org_id" => c.org, "id" => conn.id})

          assert {:ok, _} =
                   Ops.run("cloudflare_destinations.update", c.owner, %{
                     "env_id" => c.env,
                     "id" => d.id,
                     "sample_ratio" => 0.5
                   })
        end)

      refute log =~ c.token
      refute inspect(Repo.all(Entry), limit: :infinity, printable_limit: :infinity) =~ c.token
    end

    test "limits: accounts must be reachable, the env the org's, and connections per org", c do
      assert {:error, %Error{details: %{reason: "account_not_visible"}}} =
               op(c, "connect", %{"token" => c.token, "account_ids" => ["acc-7"]})

      assert {:error, %Error{code: :not_found}} =
               op(c, "connect", %{"token" => c.token, "env_id" => Ket.ID.generate("env")})

      boot = Application.get_env(:ket, :boot, [])
      Application.put_env(:ket, :boot, Keyword.put(boot, :cloudflare_max_installs, 1))
      on_exit(fn -> Application.put_env(:ket, :boot, boot) end)
      assert {:ok, _} = op(c, "connect", %{"token" => c.token})

      assert {:error, %Error{code: :conflict, details: %{reason: "max_installs"}}} =
               op(c, "connect", %{"token" => c.token, "name" => "two"})

      assert {:error, %Error{code: :not_found}} = op(c, "status", %{"id" => "nope"})

      viewer = %{c.owner | id: Repo.insert!(%Member{email: "v@b.c"}).id}
      Repo.insert!(%Membership{org_id: c.org, member_id: viewer.id, role: "viewer"})

      assert {:error, %Error{code: :forbidden}} =
               op(%{c | owner: viewer}, "token_check", %{"token" => c.token})
    end
  end

  describe "health" do
    setup c do
      {:ok, i, _} =
        Integrations.create(
          %{org_id: c.org},
          %{
            kind: "cloudflare",
            name: "cf",
            config: %{"token_kind" => "user", "account_ids" => ["acc-1"]},
            credentials: %{"token" => c.token}
          },
          "system"
        )

      %{i: i}
    end

    test "failing after three failed checks, ok again after a good one", c do
      assert %{status: :ok, last_error: nil} = i = Integrations.check(c.i)
      FakeCloudflare.put_token(c.fake, c.token, status: "disabled")

      log =
        capture_log(fn ->
          assert %{status: :ok, failures: 1, last_error: e} = i = Integrations.check(i)
          assert e =~ "disabled"
          assert %{status: :ok, failures: 2} = i = Integrations.check(i)
          assert %{status: :failing, failures: 3} = i = Integrations.check(i)
          FakeCloudflare.put_token(c.fake, c.token)
          assert %{status: :ok, failures: 0, last_error: nil} = Integrations.check(i)
        end)

      refute log =~ c.token
    end

    test "a token near its end is degraded; Cloudflare's rate limit is no failure", c do
      soon = DateTime.utc_now() |> DateTime.add(3, :day) |> DateTime.to_iso8601()
      FakeCloudflare.put_token(c.fake, c.token, expires_on: soon)
      assert %{status: :degraded, last_error: e} = i = Integrations.check(c.i)
      assert e =~ "expires on"

      FakeCloudflare.throttle(c.fake, 1, 60)
      assert %{status: :degraded, failures: 0} = Integrations.check(i)
    end

    test "the test button runs the token check", c do
      {:ok, install} = Integrations.resolved(c.i, nil)

      assert {:ok, %{"kind" => "user", "can" => %{"scripts_read" => true}}} =
               Kind.test(install, [])

      bad = put_in(install, [:credentials, "token"], "nope-nope")
      assert {:error, m} = Kind.test(bad, [])
      assert m =~ "did not accept"
    end

    test "it is no observability data source yet: federation and backfill leave it alone", c do
      target = %{org_id: c.org, project_id: c.prj, env_id: c.env}
      assert Enum.map(Federation.sources(target), & &1.type) == ["local"]
      kind = Enum.find(Integrations.kinds(), &(&1.kind == "cloudflare"))
      assert {kind.syncs, kind.queries, kind.matrix} == {false, false, nil}
    end
  end

  test "the fake Logpush sender posts gzipped NDJSON with the header parameters as headers", c do
    conf = c.fake.url <> "/logpush?header_Authorization=Bearer%20#{c.token}&dataset=x"
    assert {404, _} = FakeCloudflare.send_logpush(conf, [%{RayID: "1"}, %{RayID: "2"}])
    assert {404, _} = FakeCloudflare.send_logpush(conf, :validate)

    assert [%{query: %{"dataset" => "x"} = q, body: b1}, %{body: b2}] =
             FakeCloudflare.calls(c.fake)

    refute Map.has_key?(q, "header_Authorization")
    assert :zlib.gunzip(b1) == ~s({"RayID":"1"}\n{"RayID":"2"})
    assert :zlib.gunzip(b2) == ~s({"content":"tests"})
  end
end
