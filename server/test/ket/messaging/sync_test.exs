defmodule Ket.Messaging.SyncTest do
  # CRM sync (05 §14.3, R-28, roadmap #120): every destination adapter against Ket.Test.FakeCRM (no live CRM), the
  # diff on fixture cohorts (adds, updates on property change, removes, skipped, DSR erasure), membership modes and
  # on_exit, batching, rate limits, partial failures, schema setup, failing alerts and the Ops. Cohorts are
  # materialized into a fresh analytics database. Oban and the app env are node-global: not async.
  use Ket.AnalyticsCase, repo: true

  alias Ket.{Actor, Cohorts, Ops, Tenancy}
  alias Ket.Compliance.{Subject, Suppression}
  alias Ket.Messaging.Sync
  alias Ket.Messaging.Sync.{DSRStore, Engine}
  alias Ket.Messaging.Sync.Member, as: State
  alias Ket.QueryFixture, as: F
  alias Ket.Tenancy.{Member, Membership}
  alias Ket.Test.FakeCRM

  setup_all do
    fx = F.setup_db()
    Application.put_env(:ket, Cohorts, ch: fx.w, database: fx.db, canon_fn: fx.canon)

    on_exit(fn ->
      Application.delete_env(:ket, Cohorts)
      F.drop(fx)
    end)

    fx
  end

  setup fx do
    {:ok, org} = Tenancy.create_org(%{slug: "acme", name: "Acme"})
    {:ok, prj} = Tenancy.create_project(%{org_id: org.id, slug: "app", name: "App"})

    {:ok, env} =
      Tenancy.create_environment(%{
        project_id: prj.id,
        slug: "prod",
        name: "P",
        kind: :production
      })

    mem = Repo.insert!(%Member{email: "a@b.c"})
    Repo.insert!(%Membership{org_id: org.id, member_id: mem.id, role: "admin"})

    opts = Ket.Jobs.options(false, Ket.Application.jobs())
    start_supervised!({Oban, Keyword.put(opts, :testing, :manual)})

    fake = FakeCRM.start()
    Application.put_env(:ket, Sync, allow_hosts: ["127.0.0.1"], max_retry_after_s: 0)

    on_exit(fn ->
      FakeCRM.stop(fake)
      Application.delete_env(:ket, Sync)
    end)

    {:ok, bin} = Ket.ID.decode(env.id, "env")

    %{
      fx: Map.take(fx, [:backend, :db, :canon, :w, :r]),
      backend: fx.backend,
      prj: prj.id,
      env: env.id,
      envu: Ecto.UUID.load!(bin),
      fake: fake,
      admin: %Actor{kind: :member, id: mem.id, org_id: org.id}
    }
  end

  # ---- helpers ----

  defp user(n), do: Ket.ID.encode("usr", Ecto.UUID.dump!(F.uuid(n)))

  defp op!(c, name, input) do
    case Ops.run(name, c.admin, Map.put_new(input, :env_id, c.env)) do
      {:ok, out} -> out
      other -> flunk("#{name}: #{inspect(other)}")
    end
  end

  # user properties of users `n` (one statement): `{n, key, value, version}`
  defp props!(c, rows) do
    selects =
      for {n, key, value, version} <- rows do
        v = value |> Jason.encode!() |> String.replace("'", "''")

        "SELECT toUUID('#{c.envu}'), toUUID('#{F.uuid(n)}'), '#{key}', '#{v}', 'string', #{version}, 0, now64(3), generateUUIDv4()"
      end

    F.exec!(c.fx, """
    INSERT INTO #{c.fx.db}.user_properties (env_id, user_id, key, value, value_type, version, is_deleted, ts, source_uuid)
    #{Enum.join(selects, "\nUNION ALL\n")}
    """)
  end

  defp emails!(c, ns), do: props!(c, for(n <- ns, do: {n, "$email", "u#{n}@x.io", 1}))

  defp cohort!(c, ns) do
    {:ok, coh} =
      Ops.run("cohorts.create", c.admin, %{
        project_id: c.prj,
        name: "c#{System.unique_integer([:positive])}",
        kind: "static",
        definition: %{id_type: "user_id", ids: Enum.map(ns, &user/1)}
      })

    {:ok, _} = Cohorts.materialize(c.env, coh.id)
    coh.id
  end

  defp members!(c, coh, ns) do
    {:ok, _} =
      Ops.run("cohorts.update", c.admin, %{
        project_id: c.prj,
        id: coh,
        definition: %{id_type: "user_id", ids: Enum.map(ns, &user/1)}
      })

    {:ok, _} = Cohorts.materialize(c.env, coh)
    :ok
  end

  defp dest!(c, kind, config, secrets) do
    # fast pacing: the fake has no limits of its own beyond the injected 429s
    config = Map.put_new(config, :rate_per_s, 1000)

    op!(c, "sync_destinations.create", %{
      name: "#{kind}-#{System.unique_integer([:positive])}",
      kind: Atom.to_string(kind),
      config: config,
      secrets: secrets
    })
  end

  defp sync!(c, dest, coh, attrs) do
    op!(c, "audiences.create_sync", Map.merge(%{destination_id: dest.id, cohort_id: coh}, attrs))
  end

  defp run!(sync_id) do
    {:ok, s} = Sync.run(sync_id)
    s
  end

  defp state(sync_id), do: Repo.all(from m in State, where: m.sync_id == ^sync_id)

  defp jobs(worker), do: Repo.all(from j in Oban.Job, where: j.worker == ^worker, order_by: j.id)

  # ---- opt-outs ----

  test "a person who opted out of sale or sharing is left out and leaves, even with on_exit keep",
       c do
    emails!(c, [1, 2])
    coh = cohort!(c, [1, 2])
    d = dest!(c, :webhook, %{url: FakeCRM.url(c.fake, :webhook)}, %{})
    s = sync!(c, d, coh, %{membership: %{mode: "property", name: "in"}, on_exit: "keep"})
    assert %{"added" => 2} = run!(s.id).last_result

    subject = %Subject{env_id: c.env, user_ids: [user(1)]}
    :ok = Suppression.put(subject, :marketing_opt_out, Ket.ID.generate("dsr"), 0)
    assert %{removes: 1, adds: 0} = op!(c, "audiences.preview_sync", %{id: s.id})
    assert %{"removed" => 1, "added" => 0, "skipped" => 1} = run!(s.id).last_result
    [_, {"POST", _, body}] = FakeCRM.log(c.fake, :webhook)
    assert [%{"action" => "unset", "match" => "u1@x.io"}] = body["removes"]
    assert [%{user_id: left}] = state(s.id)
    assert left == user(2)
  end

  # ---- webhook ----

  describe "webhook destination" do
    test "adds, updates, removes, skips, signs and honours DSR erasure", c do
      emails!(c, [1, 2])
      props!(c, [{1, "plan", "pro", 1}])
      coh = cohort!(c, [1, 2, 3])
      url = FakeCRM.url(c.fake, :webhook)
      d = dest!(c, :webhook, %{url: url}, %{})
      assert "whsec_" <> _ = secret = d.signing_secret
      assert d.secret_keys == ["signing_secret"]

      s =
        sync!(c, d, coh, %{
          membership: %{mode: "property", name: "in_trial"},
          properties: [%{from: "plan", to: "ket_plan"}]
        })

      assert %{adds: 2, updates: 0, removes: 0, skipped: 1, samples: samples} =
               op!(c, "audiences.preview_sync", %{id: s.id})

      assert Enum.any?(samples, &(&1.match == "u1@x.io" and &1.props == %{"ket_plan" => "pro"}))

      synced = run!(s.id)
      assert %{"added" => 2, "skipped" => 1, "failed" => 0, "removed" => 0} = synced.last_result
      assert synced.status == :active

      [{"POST", _, body}] = FakeCRM.log(c.fake, :webhook)

      assert body["sync"] == s.id and
               body["membership"] == %{"mode" => "property", "name" => "in_trial"}

      assert Enum.sort_by(body["adds"], & &1["match"]) == [
               %{
                 "match" => "u1@x.io",
                 "user_id" => user(1),
                 "props" => %{"ket_plan" => "pro", "in_trial" => true}
               },
               %{
                 "match" => "u2@x.io",
                 "user_id" => user(2),
                 "props" => %{"ket_plan" => nil, "in_trial" => true}
               }
             ]

      # Standard Webhooks signature over the raw body
      [{:webhook, h, raw}] = FakeCRM.raw(c.fake)
      ts = String.to_integer(h["webhook-timestamp"])
      assert h["webhook-signature"] == Ket.Webhooks.sign(secret, h["webhook-id"], ts, raw)

      # nothing changed: no request
      run!(s.id)
      assert length(FakeCRM.log(c.fake, :webhook)) == 1

      # a changed property is an update
      props!(c, [{1, "plan", "team", 2}])
      assert %{"updated" => 1, "added" => 0} = run!(s.id).last_result
      [_, {"POST", _, b2}] = FakeCRM.log(c.fake, :webhook)
      assert [%{"user_id" => u1, "props" => %{"ket_plan" => "team"}}] = b2["updates"]
      assert u1 == user(1)

      # leaving the cohort: on_exit unset
      members!(c, coh, [1, 3])
      assert %{"removed" => 1} = run!(s.id).last_result
      [_, _, {"POST", _, b3}] = FakeCRM.log(c.fake, :webhook)

      assert b3["removes"] == [
               %{"match" => "u2@x.io", "user_id" => user(2), "action" => "unset", "dsr" => false}
             ]

      assert [%{user_id: ^u1}] = state(s.id)

      # a receiver rejecting one record: counted, kept out of the state, retried next run
      emails!(c, [4])
      members!(c, coh, [1, 3, 4])
      FakeCRM.respond(c.fake, 200, %{"failed" => [%{"user_id" => user(4), "error" => "nope"}]})
      r = run!(s.id).last_result
      assert %{"added" => 0, "failed" => 1, "errors" => [%{"error" => "nope"}]} = r
      FakeCRM.respond(c.fake, 200, %{})
      assert %{"added" => 1} = run!(s.id).last_result

      # DSR: the row is marked at once, a DSR-only run is queued, it deletes the record Ket created and forgets it
      assert {:ok, 1} = DSRStore.erase([%Subject{env_id: c.env, user_ids: [user(1)]}], [])
      assert {:ok, 0} = DSRStore.verify(%Subject{env_id: c.env, user_ids: [user(1)]}, [])

      assert Enum.any?(
               jobs("Ket.Messaging.Sync.Jobs.AudienceSync"),
               &(&1.args["sync_id"] == s.id)
             )

      assert %{dsr_pending: 1} = op!(c, "audiences.preview_sync", %{id: s.id})
      {:ok, _} = Sync.run(s.id, dsr_only: true)
      {"POST", _, b4} = List.last(FakeCRM.log(c.fake, :webhook))

      assert b4["removes"] == [
               %{"match" => "u1@x.io", "user_id" => user(1), "action" => "delete", "dsr" => true}
             ]

      assert [%{dsr: true, remote_id: nil, id_hash: "erased"}] =
               Enum.filter(state(s.id), &(&1.user_id == user(1)))

      # the regular run while ClickHouse still has the user in the cohort with its email: no re-add
      n = length(FakeCRM.log(c.fake, :webhook))
      assert %{"added" => 0, "dsr_removed" => 0} = run!(s.id).last_result
      assert length(FakeCRM.log(c.fake, :webhook)) == n

      # a delete is refused while a DSR removal is pending
      emails!(c, [3])
      members!(c, coh, [1, 3, 4])
      run!(s.id)
      assert {:ok, 1} = DSRStore.erase([%Subject{env_id: c.env, user_ids: [user(3)]}], [])

      assert {:error, %{code: :conflict}} =
               Ops.run("audiences.delete_sync", c.admin, %{id: s.id, env_id: c.env})

      run!(s.id)

      # the tombstones go once the users left the cohort
      members!(c, coh, [4])
      run!(s.id)
      refute Enum.any?(state(s.id), &(&1.user_id in [user(1), user(3)]))
    end
  end

  # ---- HubSpot ----

  describe "hubspot destination" do
    test "list membership, batches of 100, a 429, a partial failure and on_exit delete of Ket's records only",
         c do
      ns = Enum.to_list(1..120)

      props!(
        c,
        for(n <- ns, do: {n, "$email", if(n == 7, do: "invalid#{n}@x.io", else: "u#{n}@x.io"), 1})
      )

      coh = cohort!(c, ns)

      FakeCRM.put(c.fake, :hubspot, :contacts, %{
        "id" => "900",
        "properties" => %{"email" => "u1@x.io"}
      })

      d =
        dest!(c, :hubspot, %{base_url: FakeCRM.url(c.fake, :hubspot)}, %{"token" => "good-token"})

      assert %{ok: true} = op!(c, "sync_destinations.test", %{id: d.id})
      assert %{verified_at: %DateTime{}} = op!(c, "sync_destinations.get", %{id: d.id})

      s = sync!(c, d, coh, %{membership: %{mode: "list", name: "Trial"}, on_exit: "delete"})
      FakeCRM.fail(c.fake, :hubspot, 429)
      synced = run!(s.id)

      assert %{
               "added" => 119,
               "failed" => 1,
               "errors" => [%{"user_id" => u7, "error" => "Property values" <> _}]
             } =
               synced.last_result

      assert u7 == user(7)
      assert synced.destination_ref != nil
      assert length(FakeCRM.log(c.fake, :hubspot, "batch/upsert")) == 2
      # the 429 hit the list creation, which was retried after Retry-After
      assert length(
               for {"POST", "/hubspot/crm/v3/lists", _} <- FakeCRM.log(c.fake, :hubspot), do: 1
             ) == 2

      [list] = Map.values(FakeCRM.records(c.fake, :hubspot, :lists))
      assert list["name"] == "Trial" and length(list["members"]) == 119
      assert Enum.find(state(s.id), &(&1.user_id == user(1))).ket_created == false
      assert Enum.find(state(s.id), &(&1.user_id == user(2))).ket_created == true

      # users 1 and 2 leave: 2 (created by Ket) is deleted, 1 (pre-existing) only leaves the list
      members!(c, coh, Enum.to_list(3..120))
      assert %{"removed" => 2} = run!(s.id).last_result
      contacts = FakeCRM.records(c.fake, :hubspot, :contacts)
      assert Map.has_key?(contacts, "900")
      refute Enum.any?(Map.values(contacts), &(&1["properties"]["email"] == "u2@x.io"))
      [list] = Map.values(FakeCRM.records(c.fake, :hubspot, :lists))
      refute "900" in list["members"]
    end

    test "property membership creates the contact property and unsets it on exit", c do
      emails!(c, [1, 2])
      coh = cohort!(c, [1, 2])

      d =
        dest!(c, :hubspot, %{base_url: FakeCRM.url(c.fake, :hubspot)}, %{"token" => "good-token"})

      s = sync!(c, d, coh, %{membership: %{mode: "property", name: "ket_trial"}})
      assert %{"added" => 2} = run!(s.id).last_result
      assert Map.has_key?(FakeCRM.records(c.fake, :hubspot, :properties), "ket_trial")

      assert Enum.all?(
               Map.values(FakeCRM.records(c.fake, :hubspot, :contacts)),
               &(&1["properties"]["ket_trial"] == "true")
             )

      members!(c, coh, [1])
      assert %{"removed" => 1} = run!(s.id).last_result

      c2 =
        Enum.find(
          Map.values(FakeCRM.records(c.fake, :hubspot, :contacts)),
          &(&1["properties"]["email"] == "u2@x.io")
        )

      assert c2["properties"]["ket_trial"] == "false"
    end
  end

  # ---- Salesforce ----

  describe "salesforce destination" do
    test "refresh-token auth, the daily quota, campaign membership and LastName defaults", c do
      emails!(c, [1, 2])
      coh = cohort!(c, [1, 2])
      cfg = %{base_url: FakeCRM.url(c.fake, :salesforce)}

      d =
        dest!(c, :salesforce, cfg, %{
          "client_id" => "cid",
          "client_secret" => "x",
          "refresh_token" => "good-refresh"
        })

      assert %{ok: true, info: %{"daily_api_remaining" => 99_000}} =
               op!(c, "sync_destinations.test", %{id: d.id})

      s = sync!(c, d, coh, %{membership: %{mode: "list", name: "Trial users"}})
      assert %{"added" => 2} = run!(s.id).last_result
      contacts = Map.values(FakeCRM.records(c.fake, :salesforce, :Contact))

      assert Enum.sort(for x <- contacts, do: {x["Ket_Email__c"], x["Email"], x["LastName"]}) ==
               [{"u1@x.io", "u1@x.io", "u1@x.io"}, {"u2@x.io", "u2@x.io", "u2@x.io"}]

      [campaign] = Map.values(FakeCRM.records(c.fake, :salesforce, :Campaign))
      assert campaign["Name"] == "Trial users"
      assert length(Map.values(FakeCRM.records(c.fake, :salesforce, :CampaignMember))) == 2

      members!(c, coh, [1])
      assert %{"removed" => 1} = run!(s.id).last_result
      assert length(Map.values(FakeCRM.records(c.fake, :salesforce, :CampaignMember))) == 1
      assert length(Map.values(FakeCRM.records(c.fake, :salesforce, :Contact))) == 2

      # a refused refresh token fails the whole run
      op!(c, "sync_destinations.update", %{id: d.id, secrets: %{"refresh_token" => "stale"}})
      failed = run!(s.id)
      assert failed.failure_streak == 1
      assert failed.last_result["error"] =~ "token exchange failed"
    end

    test "JWT bearer auth", c do
      key = :public_key.generate_key({:rsa, 2048, 65_537})
      pem = :public_key.pem_encode([:public_key.pem_entry_encode(:RSAPrivateKey, key)])
      cfg = %{base_url: FakeCRM.url(c.fake, :salesforce), auth: "jwt", username: "ket@acme.test"}

      assert {:ok, %{code: :invalid_input}} =
               Ops.run("sync_destinations.create", c.admin, %{
                 env_id: c.env,
                 name: "sf",
                 kind: "salesforce",
                 config: cfg,
                 secrets: %{"client_id" => "cid", "private_key" => "nope"}
               })
               |> then(fn {:error, e} -> {:ok, e} end)

      d = dest!(c, :salesforce, cfg, %{"client_id" => "cid", "private_key" => pem})
      assert %{ok: true} = op!(c, "sync_destinations.test", %{id: d.id})
      [{"POST", _, form} | _] = FakeCRM.log(c.fake, :salesforce, "oauth2/token")
      assert form["grant_type"] == "urn:ietf:params:oauth:grant-type:jwt-bearer"
    end
  end

  # ---- Intercom ----

  describe "intercom destination" do
    test "tags, finds existing contacts, deletes only the ones Ket created", c do
      emails!(c, [1, 2])
      props!(c, [{2, "plan", "pro", 1}])
      coh = cohort!(c, [1, 2])

      FakeCRM.put(c.fake, :intercom, :contacts, %{
        "id" => "pre1",
        "email" => "u1@x.io",
        "tags" => []
      })

      d =
        dest!(c, :intercom, %{base_url: FakeCRM.url(c.fake, :intercom)}, %{
          "token" => "good-token"
        })

      assert %{ok: true, info: %{"app" => "Fake"}} = op!(c, "sync_destinations.test", %{id: d.id})

      s =
        sync!(c, d, coh, %{
          membership: %{mode: "tag", name: "trial"},
          properties: [%{from: "plan", to: "ket_plan"}],
          on_exit: "delete"
        })

      assert %{"added" => 2} = run!(s.id).last_result
      [tag] = Map.values(FakeCRM.records(c.fake, :intercom, :tags))
      contacts = FakeCRM.records(c.fake, :intercom, :contacts)
      assert map_size(contacts) == 2
      assert Enum.all?(Map.values(contacts), &(tag["id"] in &1["tags"]))
      assert Map.has_key?(FakeCRM.records(c.fake, :intercom, :attributes), "ket_plan")
      created = Enum.find(Map.values(contacts), &(&1["email"] == "u2@x.io"))
      assert created["role"] == "user" and created["custom_attributes"] == %{"ket_plan" => "pro"}

      members!(c, coh, [3])
      assert %{"removed" => 2} = run!(s.id).last_result
      contacts = FakeCRM.records(c.fake, :intercom, :contacts)
      assert Map.keys(contacts) == ["pre1"]
      assert contacts["pre1"]["tags"] == []
    end

    test "matches on the app user id", c do
      if c.backend == :clickhouse do
        for {n, app} <- [{1, "app-1"}, {2, "app-2"}] do
          F.exec!(c.fx, """
          INSERT INTO #{c.fx.db}.events (env_id, ts, event, uuid, distinct_id, user_id, app_user_id, is_bot, retention_days, received_at)
          SELECT toUUID('#{c.envu}'), now64(3), 'x', generateUUIDv4(), '#{app}', toUUID('#{F.uuid(n)}'), '#{app}', 0, 365, now64(3)
          """)
        end

        coh = cohort!(c, [1, 2, 3])

        d =
          dest!(c, :intercom, %{base_url: FakeCRM.url(c.fake, :intercom)}, %{
            "token" => "good-token"
          })

        s =
          sync!(c, d, coh, %{
            membership: %{mode: "property", name: "trial"},
            match_on: "app_user_id"
          })

        assert %{"added" => 2, "skipped" => 1} = run!(s.id).last_result

        assert Enum.sort(
                 for x <- Map.values(FakeCRM.records(c.fake, :intercom, :contacts)),
                     do: x["external_id"]
               ) ==
                 ["app-1", "app-2"]
      end
    end
  end

  # ---- Twenty ----

  describe "twenty destination" do
    test "creates its custom fields, upserts people and unsets the membership", c do
      emails!(c, [1, 2])
      props!(c, [{1, "plan", "pro", 1}])
      coh = cohort!(c, [1, 2])

      FakeCRM.put(c.fake, :twenty, :people, %{
        "id" => "tw-pre",
        "emails" => %{"primaryEmail" => "u2@x.io"}
      })

      d = dest!(c, :twenty, %{base_url: FakeCRM.url(c.fake, :twenty)}, %{"token" => "good-token"})
      assert %{ok: true} = op!(c, "sync_destinations.test", %{id: d.id})

      s =
        sync!(c, d, coh, %{
          membership: %{mode: "property", name: "ketTrial"},
          properties: [%{from: "plan", to: "ketPlan"}],
          on_exit: "delete"
        })

      assert {:ok, %{code: :invalid_input}} =
               Ops.run("audiences.update_sync", c.admin, %{
                 env_id: c.env,
                 id: s.id,
                 membership: %{mode: "list", name: "x"}
               })
               |> then(fn {:error, e} -> {:ok, e} end)

      assert %{"added" => 2} = run!(s.id).last_result

      assert Enum.sort(Map.keys(FakeCRM.records(c.fake, :twenty, :fields))) == [
               "ketPlan",
               "ketTrial",
               "ketUserId"
             ]

      people = FakeCRM.records(c.fake, :twenty, :people)
      assert map_size(people) == 2
      assert people["tw-pre"]["ketTrial"] == true and people["tw-pre"]["ketUserId"] == user(2)
      assert Enum.find(state(s.id), &(&1.user_id == user(2))).ket_created == false

      # both leave: the person Ket created is deleted, the pre-existing one only loses the membership
      members!(c, coh, [3])
      assert %{"removed" => 2} = run!(s.id).last_result
      people = FakeCRM.records(c.fake, :twenty, :people)
      assert Map.keys(people) == ["tw-pre"] and people["tw-pre"]["ketTrial"] == false
    end
  end

  # ---- failing / recovered, schedule ----

  test "three failed runs mark the sync failing and alert; a good run recovers it", c do
    emails!(c, [1])
    coh = cohort!(c, [1])
    d = dest!(c, :hubspot, %{base_url: FakeCRM.url(c.fake, :hubspot)}, %{"token" => "bad"})
    assert %{ok: false, error: "http 401" <> _} = op!(c, "sync_destinations.test", %{id: d.id})
    s = sync!(c, d, coh, %{membership: %{mode: "property", name: "ket_trial"}})

    for n <- 1..3, do: assert(%{failure_streak: ^n} = run!(s.id))
    assert %{status: :failing} = Repo.get(Ket.Messaging.Sync.AudienceSync, s.id)

    assert [%{args: %{"type" => "crm_sync.failing", "object" => %{"failures" => 3}}}] =
             jobs("Ket.Webhooks.Dispatch")

    assert %{syncs: [%{id: id}]} = op!(c, "audiences.list_syncs", %{status: "failing"})
    assert id == s.id

    op!(c, "sync_destinations.update", %{id: d.id, secrets: %{"token" => "good-token"}})
    assert %{status: :active, failure_streak: 0} = run!(s.id)
    assert Enum.any?(jobs("Ket.Webhooks.Dispatch"), &(&1.args["type"] == "crm_sync.recovered"))
  end

  test "the tick queues due syncs only; run_sync queues one; never diff an unmaterialized cohort",
       c do
    emails!(c, [1])
    coh = cohort!(c, [1])
    d = dest!(c, :webhook, %{url: FakeCRM.url(c.fake, :webhook)}, %{})
    due = sync!(c, d, coh, %{membership: %{mode: "tag", name: "t"}})
    manual = sync!(c, d, coh, %{membership: %{mode: "tag", name: "t"}, schedule: "manual"})

    Sync.enqueue_due()
    queued = for j <- jobs("Ket.Messaging.Sync.Jobs.AudienceSync"), do: j.args["sync_id"]
    assert due.id in queued and manual.id not in queued

    assert %{queued: true} = op!(c, "audiences.run_sync", %{id: manual.id})

    assert manual.id in for(
             j <- jobs("Ket.Messaging.Sync.Jobs.AudienceSync"),
             do: j.args["sync_id"]
           )

    # a fresh cohort that was never materialized in this env
    {:ok, coh2} =
      Ops.run("cohorts.create", c.admin, %{
        project_id: c.prj,
        name: "fresh",
        kind: "static",
        definition: %{id_type: "user_id", ids: [user(1)]}
      })

    s2 = sync!(c, d, coh2.id, %{membership: %{mode: "tag", name: "t"}})
    assert run!(s2.id).last_result["error"] =~ "not materialized"
  end

  # ---- Ops ----

  test "Ops: validation, credentials stay write-only, lifecycle", c do
    emails!(c, [1])
    coh = cohort!(c, [1])
    d = dest!(c, :hubspot, %{base_url: FakeCRM.url(c.fake, :hubspot)}, %{"token" => "good-token"})
    refute Map.has_key?(op!(c, "sync_destinations.get", %{id: d.id}), :secrets)

    assert %{destinations: [%{secret_keys: ["token"]}]} =
             op!(c, "sync_destinations.list", %{kind: "hubspot"})

    assert %{destinations: []} = op!(c, "sync_destinations.list", %{kind: "twenty"})

    bad = fn name, input ->
      {:error, e} = Ops.run(name, c.admin, Map.put(input, :env_id, c.env))
      e.code
    end

    assert bad.("sync_destinations.create", %{name: "x", kind: "hubspot", secrets: %{}}) ==
             :invalid_input

    assert bad.("sync_destinations.create", %{
             name: "x",
             kind: "webhook",
             config: %{url: "ftp://x"}
           }) == :invalid_input

    base = %{destination_id: d.id, cohort_id: coh, membership: %{mode: "list", name: "L"}}
    assert bad.("audiences.create_sync", Map.put(base, :kind, "ad_audience")) == :invalid_input

    assert bad.("audiences.create_sync", %{base | membership: %{mode: "tag", name: "t"}}) ==
             :invalid_input

    assert bad.("audiences.create_sync", %{base | cohort_id: "coh_01h455vb4pex5vsknk084sn02q"}) ==
             :not_found

    s =
      sync!(c, d, coh, %{
        membership: %{mode: "list", name: "L"},
        properties: [%{from: "plan", to: "plan"}]
      })

    assert bad.("sync_destinations.remove", %{id: d.id}) == :conflict
    assert %{status: "paused"} = op!(c, "audiences.pause_sync", %{id: s.id})
    assert %{status: "active"} = op!(c, "audiences.resume_sync", %{id: s.id})

    assert %{schedule: "daily", destination_ref: nil} =
             op!(c, "audiences.update_sync", %{id: s.id, schedule: "daily"})

    run!(s.id)
    assert %{destination_ref: ref} = op!(c, "audiences.get_sync", %{id: s.id})
    assert ref != nil

    assert %{destination_ref: nil} =
             op!(c, "audiences.update_sync", %{id: s.id, membership: %{mode: "list", name: "L2"}})

    assert %{members: [%{user_id: u, ket_created: true}]} =
             op!(c, "audiences.list_sync_members", %{id: s.id})

    assert u == user(1)

    assert %{id: _} = op!(c, "audiences.delete_sync", %{id: s.id})
    assert state(s.id) == []
    assert bad.("audiences.get_sync", %{id: s.id}) == :not_found
    assert %{id: _} = op!(c, "sync_destinations.remove", %{id: d.id})
    assert bad.("sync_destinations.get", %{id: d.id}) == :not_found
  end

  test "the state hash covers the match value and the synced values" do
    assert Engine.props_hash("a@x.io", %{"p" => 1}) == Engine.props_hash("a@x.io", %{"p" => 1})
    refute Engine.props_hash("a@x.io", %{"p" => 1}) == Engine.props_hash("a@x.io", %{"p" => 2})
    refute Engine.props_hash("a@x.io", %{}) == Engine.props_hash("b@x.io", %{})
    assert byte_size(Engine.id_hash("a@x.io")) == 32
  end
end
