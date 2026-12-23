defmodule Ket.Cloudflare.ApiModeTest do
  # #581 (28 §6.3, §8.4, §9, §15.4): destinations and worker exports written through Ket.Test.FakeCloudflare, whose
  # test request goes through the real edge; a deploy that drops the export; delivery health and `cloudflare.delivery`.
  # Node-global app env, key cache and dedupe table: not async.
  use Ket.RepoCase, async: false

  import Plug.Conn
  import Plug.Test

  alias Ket.{Actor, AlertRules, Error, IngestWALMemory, Integrations, Keys, Ops, Tenancy}
  alias Ket.AlertRules.{Incident, Metrics, Rule}
  alias Ket.Audit.Entry
  alias Ket.Cloudflare.{Destination, Remote, State, WorkerExport}
  alias Ket.Fixtures.Cloudflare, as: Fixtures
  alias Ket.Ingest.RateLimit
  alias Ket.Integrations.Integration
  alias Ket.Tenancy.{Member, Membership}
  alias Ket.Test.FakeCloudflare, as: Fake

  @honeycomb %{
    name: "honeycomb",
    slug: "honeycomb",
    enabled: true,
    scripts: ["shop-api"],
    configuration: %{
      type: "logpush",
      url: "https://api.honeycomb.io/v1/traces",
      headers: %{"x-honeycomb-team" => "secret"},
      logpushDataset: "opentelemetry-traces",
      jobStatus: %{}
    }
  }

  # as a worker's own Wrangler config left it
  @own %{
    enabled: true,
    head_sampling_rate: 1,
    traces: %{enabled: true, destinations: ["honeycomb"], head_sampling_rate: 0.5, persist: true},
    logs: %{enabled: false, invocation_logs: true}
  }

  setup do
    boot = Application.get_env(:ket, :boot, [])
    saved = Application.get_env(:ket, Ket.Cloudflare, [])
    fake = Fake.start()
    Application.put_env(:ket, :boot, Keyword.put(boot, :public_url, "https://ket.example.com"))

    Application.put_env(
      :ket,
      Ket.Cloudflare,
      Keyword.merge(saved, api_url: fake.url, allow_hosts: ["127.0.0.1"])
    )

    on_exit(fn ->
      Fake.stop(fake)
      Application.put_env(:ket, Ket.Cloudflare, saved)
      Application.put_env(:ket, :boot, boot)
    end)

    {:ok, org} = Tenancy.create_org(%{slug: "acme", name: "Acme"})
    {:ok, prj} = Tenancy.create_project(%{org_id: org.id, slug: "shop", name: "Shop"})

    {:ok, env} =
      Tenancy.create_environment(%{project_id: prj.id, slug: "live", name: "L", kind: :custom})

    m = Repo.insert!(%Member{email: "o@b.c"})
    Repo.insert!(%Membership{org_id: org.id, member_id: m.id, role: "owner"})

    IngestWALMemory.reset()
    :ets.delete_all_objects(RateLimit.table())
    :ets.delete_all_objects(State.table())

    token = "cfut_" <> Base.encode16(:crypto.strong_rand_bytes(20), case: :lower)

    Fake.put_token(fake, token,
      destinations: [@honeycomb],
      scripts: [%{id: "shop-api", observability: @own}, %{id: "cron"}, %{id: "img"}],
      # Cloudflare's test request, through Ket's edge
      preflight: fn url, headers ->
        "https://ket.example.com" <> path = url
        "Bearer " <> key = headers["Authorization"]
        post!(path, key, "{}").status
      end
    )

    {:ok, i, _} =
      Integrations.create(
        %{org_id: org.id},
        %{
          kind: "cloudflare",
          name: "cf",
          config: %{"token_kind" => "user", "account_ids" => ["acc-1"]},
          credentials: %{"token" => token}
        },
        "system"
      )

    %{
      fake: fake,
      token: token,
      i: i,
      org: org.id,
      prj: prj.id,
      env: env.id,
      owner: %Actor{kind: :member, id: m.id, org_id: org.id, request_id: "r1"}
    }
  end

  defp post!(path, key, body) do
    conn(:post, path, body)
    |> put_req_header("content-type", "application/json")
    |> put_req_header("authorization", "Bearer " <> key)
    |> KetWeb.PathDispatch.call(KetWeb.PathDispatch.init([]))
  end

  defp dest(c, op, input),
    do: Ops.run("cloudflare_destinations." <> op, c.owner, Map.merge(%{"env_id" => c.env}, input))

  defp dest!(c, op, input \\ %{}) do
    {:ok, out} = dest(c, op, input)
    out
  end

  defp workers(c, op, input),
    do:
      Ops.run(
        "cloudflare_workers." <> op,
        c.owner,
        Map.merge(%{"org_id" => c.org, "id" => "cf"}, input)
      )

  defp workers!(c, op, input \\ %{}) do
    {:ok, %{workers: rows}} = workers(c, op, input)
    rows
  end

  defp create!(c, input \\ %{}),
    do: dest!(c, "create", Map.merge(%{"integration" => "cf"}, input)).destinations

  defp remote(c, name),
    do: c.fake |> Fake.rows(c.token, :destinations) |> Enum.find(&(&1["name"] == name))

  defp script(c, name),
    do: c.fake |> Fake.rows(c.token, :scripts) |> Enum.find(&(&1["id"] == name))

  defp header(c, name) do
    "Bearer " <> key = remote(c, name)["configuration"]["headers"]["Authorization"]
    key
  end

  defp deliver!(key, at \\ 1_793_491_200_000_000_000) do
    200 = post!("/otlp/v1/traces", key, Fixtures.body(:traces, :snake, at)).status
    State.flush()
  end

  defp calls(c, method),
    do: for(m <- Fake.calls(c.fake), m.method == method, do: {m.path, Jason.decode!(m.body)})

  defp check!(c), do: Integrations.check(Repo.get!(Integration, c.i.id))
  defp audits, do: inspect(Repo.all(Entry), limit: :infinity, printable_limit: :infinity)

  defp put!(id, changes),
    do: Destination |> Repo.get!(id) |> Ecto.Changeset.change(changes) |> Repo.update!()

  defp ago(s), do: DateTime.add(DateTime.utc_now(), -s)

  describe "destinations" do
    test "create sends the documented body with a key that works, and shows it to nobody", c do
      assert [traces, logs] = create!(c)
      assert %{name: "ket-live-traces", mode: "api", account_id: "acc-1"} = traces
      assert %{name: "ket-live-logs", cloudflare_ref: "ket-live-logs"} = logs
      refute Map.has_key?(traces, :token)

      assert [{path, body}, _] = calls(c, "POST")
      assert path == ~w(accounts acc-1 workers observability destinations)

      assert %{
               "name" => "ket-live-traces",
               "enabled" => true,
               "configuration" => %{
                 "type" => "logpush",
                 "url" => "https://ket.example.com/otlp/v1/traces",
                 "logpushDataset" => "opentelemetry-traces",
                 "headers" => %{"Authorization" => "Bearer ket_sk_" <> _}
               }
             } = body

      # the test request reached Ket with the new key
      assert %{verified_at: %DateTime{}, delivery: %{state: "waiting", checklist: []}} =
               dest!(c, "get", %{"id" => traces.id})

      key = header(c, "ket-live-traces")
      refute audits() =~ key
      assert audits() =~ "-AMS"
      refute inspect(Repo.all(Destination)) =~ key
      assert remote(c, "honeycomb")

      # undone by delete
      assert {:ok, _} = dest(c, "delete", %{"id" => traces.id})
      assert remote(c, "ket-live-traces") == nil and remote(c, "ket-live-logs") != nil
      assert post!("/otlp/v1/traces", key, "{}").status == 401
    end

    test "all or none: a refusal takes back what was made, an answer that got lost too", c do
      Fake.update_row(
        c.fake,
        c.token,
        :destinations,
        "honeycomb",
        &%{&1 | "name" => "ket-live-logs"}
      )

      # a name in use there is not the default, and an explicit one says how to go on
      assert [%{name: "ket-shop-live-traces"}, _] = create!(c)

      assert {:error, %Error{code: :conflict, message: m}} =
               dest(c, "create", %{"integration" => "cf", "name" => "ket-shop-live"})

      assert m =~ "cloudflare_destinations.adopt"
      n = length(Fake.rows(c.fake, c.token, :destinations))

      Fake.lose(c.fake, ~r/^POST/)
      assert {:error, %Error{}} = dest(c, "create", %{"integration" => "cf", "name" => "lost"})
      assert length(Fake.rows(c.fake, c.token, :destinations)) == n

      Application.put_env(
        :ket,
        :boot,
        Keyword.put(Application.get_env(:ket, :boot), :public_url, "http://10.0.0.1")
      )

      Agent.update(c.fake.agent, fn st ->
        put_in(st, [:tokens, c.token, :preflight], fn url, _ ->
          if url =~ "logs", do: 525, else: 200
        end)
      end)

      assert {:error, %Error{message: m}} =
               dest(c, "create", %{"integration" => "cf", "name" => "no"})

      assert m =~ "answered 525" and m =~ "KET_PUBLIC_URL"
      assert length(Fake.rows(c.fake, c.token, :destinations)) == n
      assert Repo.aggregate(Destination, :count) == 2

      Fake.update_row(c.fake, c.token, :destinations, "ket-live-logs", fn _ -> nil end)
      Agent.update(c.fake.agent, &put_in(&1, [:tokens, c.token, :cannot], [:destinations_write]))

      assert {:error, %Error{code: :forbidden, message: m}} =
               dest(c, "create", %{"integration" => "cf"})

      assert m =~ "Workers Observability"
      assert Repo.aggregate(Destination, :count) == 2

      assert {:error, %Error{code: :invalid_input}} =
               dest(c, "create", %{"account_id" => "acc-1"})
    end

    test "adopt takes a pasted one over, and one Ket lost; another service's never", c do
      %{destinations: [pasted]} = dest!(c, "create", %{"signals" => ["traces"]})

      by_hand = fn name, url, headers ->
        Agent.update(c.fake.agent, fn st ->
          row = %{
            @honeycomb
            | name: name,
              slug: name,
              configuration: %{@honeycomb.configuration | url: url, headers: headers}
          }

          update_in(st, [:tokens, c.token, :destinations], &(&1 ++ [row]))
        end)
      end

      endpoint = "https://ket.example.com/otlp/v1/traces"
      by_hand.("ket-live-traces", endpoint, %{"Authorization" => pasted.header, "X-Old" => "1"})
      by_hand.("lost", endpoint, %{})

      assert %{unmanaged: rows, unmanaged_truncated: false, destinations: []} =
               dest!(c, "list", %{"integration" => "cf"})

      assert Enum.map(rows, & &1.name) == ["ket-live-traces", "lost"]
      assert %{unmanaged: nil} = dest!(c, "list")

      adopt = &dest(c, "adopt", %{"integration" => "cf", "name" => &1})
      assert {:ok, d} = adopt.("ket-live-traces")
      assert d.id == pasted.id and d.mode == "api" and d.key_id != pasted.key_id

      assert [{path, body}] = calls(c, "PATCH")
      assert List.last(path) == "ket-live-traces"
      assert %{"enabled" => true, "configuration" => %{"replaceHeaders" => true}} = body
      refute Map.has_key?(remote(c, "ket-live-traces")["configuration"]["headers"], "X-Old")

      # the old key ends with the first data that has the new one
      deliver!(pasted.token)
      deliver!(header(c, "ket-live-traces"), 1_793_491_300_000_000_000)
      assert post!("/otlp/v1/traces", pasted.token, "{}").status == 401

      assert {:ok, %{name: "lost", mode: "api"}} = adopt.("lost")
      assert {:error, %Error{details: %{reason: "already_managed"}}} = adopt.("lost")
      assert {:error, %Error{details: %{reason: "elsewhere"}, message: m}} = adopt.("honeycomb")
      assert m =~ "api.honeycomb.io"
      assert {:error, %Error{code: :not_found}} = adopt.("nope")
      assert %{unmanaged: []} = dest!(c, "list", %{"integration" => "cf"})
    end

    test "rotation writes the header; a refusal changes nothing; a lost answer is found out", c do
      [d] = create!(c, %{"signals" => ["traces"]})
      old = header(c, d.name)

      assert {:ok, new} = dest(c, "rotate_key", %{"id" => d.id})
      refute Map.has_key?(new, :token)
      second = header(c, d.name)
      assert second != old
      # the grace: Cloudflare may still send with the old one
      deliver!(old)
      assert %{revoked_at: nil, expires_at: %DateTime{}} = Repo.get!(Keys.Key, d.key_id)
      deliver!(second, 1_793_491_300_000_000_000)
      assert %{revoked_at: %DateTime{}} = Repo.get!(Keys.Key, d.key_id)

      Agent.update(c.fake.agent, &put_in(&1, [:tokens, c.token, :preflight], fn _, _ -> 500 end))
      assert {:error, %Error{code: :upstream_error}} = dest(c, "rotate_key", %{"id" => d.id})
      assert header(c, d.name) == second
      assert %{key_id: kept, key_live: true} = dest!(c, "get", %{"id" => d.id})
      assert kept == new.key_id

      Agent.update(c.fake.agent, &put_in(&1, [:tokens, c.token, :preflight], nil))
      Fake.lose(c.fake, ~r/^PATCH/)
      assert {:ok, %{key_id: third}} = dest(c, "rotate_key", %{"id" => d.id, "grace_s" => 0})
      assert third != kept
      deliver!(header(c, d.name), 1_793_491_400_000_000_000)
      assert post!("/otlp/v1/traces", second, "{}").status == 401

      Fake.update_row(c.fake, c.token, :destinations, d.name, fn _ -> nil end)
      assert {:error, %Error{code: :not_found}} = dest(c, "rotate_key", %{"id" => d.id})

      # the connection is gone: it is a pasted one again, with a token to enter
      {:ok, _} = Ops.run("integrations.delete", c.owner, %{"org_id" => c.org, "id" => c.i.id})
      assert {:ok, %{token: "ket_sk_" <> _}} = dest(c, "rotate_key", %{"id" => d.id})
      assert {:ok, _} = dest(c, "delete", %{"id" => d.id})
    end
  end

  test "two rotations at once: the key between them ends with its grace", c do
    [%{id: id}] = create!(c, %{"signals" => ["traces"]})
    d = Repo.get!(Destination, id)
    target = %{org_id: c.org, project_id: c.prj, env_id: c.env}
    i = Repo.get!(Integration, c.i.id)

    # both callers read the destination before either had the lock
    assert {:ok, one, _} = Remote.rotate(d, i, target, 60, nil)
    assert {:ok, two, _} = Remote.rotate(d, i, target, 60, nil)
    assert %{expires_at: %DateTime{}} = Repo.get!(Keys.Key, one.key_id)
    assert %{expires_at: nil} = Repo.get!(Keys.Key, two.key_id)
    assert two.previous_key_id == one.key_id
  end

  describe "workers" do
    test "enable keeps other destinations, disable restores what was there", c do
      assert {:error, %Error{details: %{reason: "no_destination"}}} =
               workers(c, "enable", %{"scripts" => ["shop-api"]})

      create!(c)
      before = script(c, "shop-api")["observability"]

      assert [%{changed: true, request_id: nil} = dry] =
               workers!(c, "enable", %{"scripts" => ["shop-api"], "dry_run" => true})

      assert dry.diff_toml =~ ~s(- destinations = ["honeycomb"]\n)
      assert dry.diff_toml =~ ~s(+ destinations = ["honeycomb", "ket-live-traces"]\n)
      assert calls(c, "PATCH") == [] and Repo.aggregate(WorkerExport, :count) == 0

      assert [ok, missing] = workers!(c, "enable", %{"scripts" => ["shop-api", "nope"]})
      assert %{ok: true, changed: true, request_id: "8f3a" <> _} = ok
      assert %{ok: false, error: e} = missing
      assert e =~ "no Worker nope"

      assert [{path, %{"observability" => block}}] = calls(c, "PATCH")
      assert path == ~w(accounts acc-1 workers scripts shop-api script-settings)

      assert %{
               "enabled" => true,
               "head_sampling_rate" => 1,
               "traces" => %{
                 "enabled" => true,
                 "destinations" => ["honeycomb", "ket-live-traces"],
                 "head_sampling_rate" => 0.5,
                 "persist" => true
               },
               "logs" => %{
                 "enabled" => true,
                 "destinations" => ["ket-live-logs"],
                 "head_sampling_rate" => 1,
                 "persist" => false,
                 "invocation_logs" => true
               }
             } = block

      # again: nothing to do
      assert [%{changed: false, request_id: nil}] =
               workers!(c, "enable", %{"scripts" => ["shop-api"]})

      assert [%{changed: true}] =
               workers!(c, "enable", %{
                 "scripts" => ["cron"],
                 "head_sampling_rate" => 0.25,
                 "persist" => true,
                 "propagation_policy" => "authenticated"
               })

      assert %{
               "head_sampling_rate" => 0.25,
               "persist" => true,
               "propagation_policy" => "authenticated"
             } = script(c, "cron")["observability"]["traces"]

      assert [cron, img, shop] = workers!(c, "list")
      assert %{script: "cron", state: "exporting", managed: true} = cron
      assert %{script: "img", state: "off", managed: false} = img
      assert %{other_destinations: ["honeycomb"], destinations: ["ket-live-traces"]} = shop.traces
      assert {:ok, %{workers: [_], next: next}} = workers(c, "list", %{"limit" => 1})
      assert [%{script: "img"}, _] = workers!(c, "list", %{"after" => next})
      assert [%{script: "img"}] = workers!(c, "list", %{"state" => "off", "q" => "IM"})

      assert [%{ok: true, diff_toml: diff}] =
               workers!(c, "disable", %{"scripts" => ["shop-api"]})

      assert diff =~ "- destinations = [\"ket-live-logs\"]"
      after_ = script(c, "shop-api")["observability"]
      assert after_["traces"] == before["traces"]
      assert after_["logs"]["enabled"] == false and after_["enabled"] == true
      assert [%{state: "off"}] = workers!(c, "list", %{"q" => "shop"})

      assert audits() =~ "cloudflare_workers.enable"

      assert {:error, %Error{code: :forbidden}} =
               workers(%{c | owner: %{c.owner | id: Ket.ID.generate("mem")}}, "enable", %{
                 "scripts" => ["cron"]
               })
    end

    test "a deploy without the block is detected, says what to commit, and is undone by enable",
         c do
      create!(c, %{"signals" => ["traces"]})
      workers!(c, "enable", %{"scripts" => ["shop-api", "cron"], "head_sampling_rate" => 0.2})
      assert %{status: :ok} = check!(c)

      Fake.deploy(c.fake, c.token, "cron", nil)
      assert %{status: :degraded, last_error: e} = check!(c)
      assert e =~ "Export of cron removed by a deploy"

      assert [%{state: "removed", removed_at: %DateTime{}} = w] =
               workers!(c, "list", %{"state" => "removed"})

      assert w.deployed_from == "wrangler"
      assert w.diff_toml =~ "+ destinations = [\"ket-live-traces\"]\n+ head_sampling_rate = 0.2\n"

      assert {:ok, %{workers: [%{script: "cron", state: "removed"}, _], destinations: [d]}} =
               Ops.run("cloudflare.status", c.owner, %{"org_id" => c.org, "id" => "cf"})

      assert %{state: "export_removed", reason: r} = d.delivery
      assert r =~ "cron"

      # a call that fails says nothing new about the worker: the list, or its settings
      for path <- [~r/scripts/, ~r/script-settings/] do
        Fake.break(c.fake, path)
        assert %{status: :degraded, last_error: ^e} = check!(c)
      end

      Fake.break(c.fake, nil)

      # with the options it had
      assert [%{changed: true}] = workers!(c, "enable", %{"scripts" => ["cron"]})
      assert script(c, "cron")["observability"]["traces"]["head_sampling_rate"] == 0.2
      assert %{status: :ok} = check!(c)
      assert [_, _] = workers!(c, "list", %{"state" => "exporting"})

      # the config was committed: the next deploy keeps it
      Fake.deploy(c.fake, c.token, "cron", script(c, "cron")["observability"])
      assert %{status: :ok} = check!(c)

      Fake.update_row(c.fake, c.token, :scripts, "cron", fn _ -> nil end)
      assert %{status: :ok} = check!(c)

      assert [%{script: "cron", state: "gone"}, _] =
               workers!(c, "list", %{"q" => "", "limit" => 2})

      assert [%{ok: true}] = workers!(c, "disable", %{"scripts" => ["cron"]})
      assert Repo.aggregate(WorkerExport, :count) == 1
    end

    test "a write whose answer is lost is found out, or can be undone", c do
      create!(c)
      before = script(c, "shop-api")["observability"]
      enable = &workers(c, "enable", Map.merge(%{"scripts" => ["shop-api"]}, &1))
      rows = fn -> Repo.all(WorkerExport) end

      # the settings say that it was done
      Fake.lose(c.fake, ~r/^PATCH/)
      assert {:ok, %{workers: [%{changed: true, request_id: nil}]}} = enable.(%{})
      assert [%{state: :exporting}] = rows.()
      Fake.lose(c.fake, ~r/^PATCH/)

      assert [%{ok: true, changed: true}] =
               workers!(c, "disable", %{"scripts" => ["shop-api"]})

      assert script(c, "shop-api")["observability"]["traces"] == before["traces"]
      assert rows.() == []

      # nobody can say: the row stays, and both ways on lead back to what was there
      for again? <- [false, true] do
        Fake.lose(c.fake, ~r/^PATCH/, break: ~r/script-settings/)
        assert {:error, %Error{message: m}} = enable.(%{})
        assert m =~ "may have made the change all the same"
        assert "ket-live-logs" in script(c, "shop-api")["observability"]["logs"]["destinations"]
        assert [%{before: %{"logs" => %{"enabled" => false}}}] = rows.()
        Fake.break(c.fake, nil)

        if again?, do: assert({:ok, %{workers: [%{changed: false}]}} = enable.(%{}))
        assert [%{ok: true}] = workers!(c, "disable", %{"scripts" => ["shop-api"]})
        now = script(c, "shop-api")["observability"]
        assert now["traces"] == before["traces"]
        assert %{"enabled" => false, "destinations" => []} = now["logs"]
        assert rows.() == []
      end

      # refused, or not carried out: no row, and an older one as it was
      cannot = fn list ->
        Agent.update(c.fake.agent, &put_in(&1, [:tokens, c.token, :cannot], list))
      end

      cannot.([:scripts_write])
      assert {:error, %Error{code: :forbidden}} = enable.(%{})
      assert rows.() == []
      cannot.([])
      assert {:ok, _} = enable.(%{})
      [row] = rows.()
      cannot.([:scripts_write])
      assert {:error, %Error{code: :forbidden}} = enable.(%{"head_sampling_rate" => 0.1})
      assert [%{destinations: d, before: b, written: w}] = rows.()
      assert {d, b, w} == {row.destinations, row.before, row.written}
    end

    test "cloudflare.remove undoes everything; what fails stays and can be tried again", c do
      create!(c)
      before = script(c, "shop-api")["observability"]["traces"]
      workers!(c, "enable", %{"scripts" => ["shop-api", "img"]})
      remove = fn -> Ops.run("cloudflare.remove", c.owner, %{"org_id" => c.org, "id" => "cf"}) end

      Fake.break(c.fake, ~r/shop-api/)
      assert {:ok, %{removed: [%{type: "worker", name: "img"}], failed: failed}} = remove.()

      assert Enum.map(failed, & &1.name) == ["shop-api", "ket-live-traces", "ket-live-logs"]
      assert List.last(failed).error =~ "ket-live-logs was not deleted"
      assert Repo.aggregate(Destination, :count) == 2

      Fake.break(c.fake, nil)
      assert {:ok, %{removed: [_, _, _], failed: []}} = remove.()
      assert [%{"name" => "honeycomb"}] = Fake.rows(c.fake, c.token, :destinations)
      assert script(c, "shop-api")["observability"]["traces"] == before
      assert script(c, "img")["observability"]["enabled"] == false
      assert Repo.aggregate(Destination, :count) + Repo.aggregate(WorkerExport, :count) == 0
      assert {:ok, %{removed: [], failed: []}} = remove.()
    end
  end

  describe "delivery health" do
    defp rule!(c, attrs) do
      {:ok, r} =
        AlertRules.create_rule(
          %{org_id: c.org, project_id: c.prj, env_id: c.env},
          Map.merge(
            %{
              "name" => "r",
              "metric" => "cloudflare.delivery",
              "op" => ">",
              "threshold" => 0,
              "resolve_after" => 1
            },
            attrs
          ),
          "test"
        )

      r
    end

    # one minute later each time
    defp firing(rule) do
      n = Process.put(:minute, Process.get(:minute, 0) + 1) || 0
      :ok = AlertRules.evaluate_rule(Repo.get!(Rule, rule.id), ago(-60 * n))

      Repo.all(
        from i in Incident,
          where: i.rule_id == ^rule.id and i.state in [:pending, :firing],
          select: i.labels
      )
    end

    test "a silent destination fires cloudflare.delivery and resolves with the next data", c do
      %{destinations: [d, _]} = dest!(c, "create")
      rule = rule!(c, %{"group_by" => ["name"]})
      assert firing(rule) == []

      deliver!(d.token)
      assert %{delivery: %{state: "ok"}} = dest!(c, "get", %{"id" => d.id})
      put!(d.id, last_delivery_at: ago(3_600))
      assert %{delivery: %{state: "silent"}} = dest!(c, "get", %{"id" => d.id})
      assert [%{"name" => "ket-live-traces"}] = firing(rule)

      deliver!(d.token, 1_793_491_300_000_000_000)
      assert firing(rule) == []

      # its own time, and never
      put!(d.id, last_delivery_at: ago(3_600))
      up = &dest!(c, "update", %{"id" => d.id, "silence_after_s" => &1})
      assert %{silence_after_s: 7200, delivery: %{state: "ok"}} = up.(7200)
      assert %{delivery: %{state: "silent"}} = up.(600)
      assert %{delivery: %{state: "ok"}} = up.(0)
      assert %{silence_after_s: 1800, silence_after_s_default: true} = up.(nil)
    end

    test "an error at Cloudflare fires it and resolves with the next complete delivery", c do
      [d] = create!(c, %{"signals" => ["traces"]})
      deliver!(header(c, d.name))
      rule = rule!(c, %{"filters" => %{"signal" => "traces"}})
      iso = &DateTime.to_iso8601/1

      Fake.job(c.fake, c.token, d.name, %{
        last_complete: iso.(ago(600)),
        last_error: iso.(ago(300)),
        error_message: "error pushing: 401"
      })

      assert %{status: :ok} = check!(c)
      assert %{delivery: %{state: "failing", reason: r}} = dest!(c, "get", %{"id" => d.id})
      assert r =~ "error pushing: 401"
      assert [_] = firing(rule)

      Fake.job(c.fake, c.token, d.name, %{
        last_complete: iso.(ago(60)),
        last_error: iso.(ago(300))
      })

      check!(c)
      assert firing(rule) == []

      # changed at Cloudflare: said on the connection too, and rotate_key corrects it
      Fake.update_row(c.fake, c.token, :destinations, d.name, fn row ->
        row
        |> Map.put("enabled", false)
        |> put_in(["configuration", "url"], "https://old.example.com/x")
      end)

      assert %{status: :degraded, last_error: e} = check!(c)
      assert e =~ "turned off at Cloudflare"
      Fake.break(c.fake, ~r/destinations/)
      assert %{status: :degraded, last_error: ^e} = check!(c)
      Fake.break(c.fake, nil)
      assert [_] = firing(rule)
      dest!(c, "rotate_key", %{"id" => d.id})
      assert remote(c, d.name)["configuration"]["url"] == d.endpoint
      assert %{status: :ok} = check!(c)
      assert firing(rule) == []

      Fake.update_row(c.fake, c.token, :destinations, d.name, fn _ -> nil end)
      assert %{status: :degraded, last_error: e} = check!(c)
      assert e =~ "does not exist at Cloudflare"
    end

    test "nothing after a day shows what to check", c do
      %{destinations: [d, _]} = dest!(c, "create")
      put!(d.id, inserted_at: ago(25 * 3_600))
      {:ok, _} = Ops.run("keys.revoke", c.owner, %{"org_id" => c.org, "key_id" => d.key_id})
      assert %{delivery: %{state: "waiting", checklist: list}} = dest!(c, "get", %{"id" => d.id})
      list = Enum.join(list, "\n")
      for s <- [d.name, d.endpoint, "rotate_key", "head_sampling_rate"], do: assert(list =~ s)
    end

    test "the metric is in the catalog and its rule seeded disabled, once", c do
      assert %{scope: "env"} = Enum.find(Metrics.catalog(), &(&1.key == "cloudflare.delivery"))
      :ok = AlertRules.seed(c.org)

      assert [%{enabled: false}] =
               Repo.all(from r in Rule, where: r.metric == "cloudflare.delivery")
    end
  end
end
