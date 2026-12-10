defmodule KetWeb.EdgeGovernanceTest do
  # Data governance and the edge leftovers end to end (02 §6.2, §6.3, §6.5, §13, §15): the ingest settings Ops,
  # their enforcement on JSON and KPK, key origins and rates, PostHog auth before decode, request ids, capabilities,
  # the 7-day warning, retry-stable skew, `cfg:` invalidation and `events.capture`. Shares the edge ETS tables, the
  # in-memory WAL and the warning table: not async.
  use Ket.RepoCase, async: false

  import Plug.Conn
  import Plug.Test

  alias Ket.{Actor, IngestWALMemory, Keys, Ops, Repo, Tenancy}
  alias Ket.Fixtures.KPK
  alias Ket.Ingest.{EnvConfig, RateLimit, Warnings}
  alias Ket.Tenancy.{Member, ProjectGrant}

  @kpk "application/vnd.ket.kpk"
  @day 86_400_000

  setup do
    {:ok, org} = Tenancy.create_org(%{slug: "acme", name: "Acme"})
    {:ok, prj} = Tenancy.create_project(%{org_id: org.id, slug: "app", name: "App"})

    {:ok, env} =
      Tenancy.create_environment(%{
        project_id: prj.id,
        slug: "prod",
        name: "P",
        kind: :production,
        retention_days: 30,
        settings: %{"consent" => %{"enforcement" => "trust_sdk"}}
      })

    {:ok, pk, pk_key} = Keys.issue(%{kind: :pk, org_id: org.id, env_id: env.id, name: "pk"})
    {:ok, sk, _} = Keys.issue(%{kind: :sk, org_id: org.id, env_id: env.id, name: "sk"})

    admin = Repo.insert!(%Member{email: "a#{System.unique_integer([:positive])}@b.c"})
    viewer = Repo.insert!(%Member{email: "v#{System.unique_integer([:positive])}@b.c"})
    Repo.insert!(%ProjectGrant{project_id: prj.id, member_id: admin.id, role: "developer"})
    Repo.insert!(%ProjectGrant{project_id: prj.id, member_id: viewer.id, role: "viewer"})
    owner = Repo.insert!(%Member{email: "o#{System.unique_integer([:positive])}@b.c"})
    Repo.insert!(%ProjectGrant{project_id: prj.id, member_id: owner.id, role: "project_admin"})
    actor = &%Actor{kind: :member, id: &1.id, org_id: org.id}

    IngestWALMemory.reset()
    :ets.delete_all_objects(RateLimit.table())
    :ets.delete_all_objects(:ket_ingest_dedup)
    EnvConfig.invalidate(env.id)

    %{
      env: env,
      prj: prj,
      pk: pk,
      pk_id: pk_key.id,
      sk: sk,
      admin: actor.(admin),
      viewer: actor.(viewer),
      owner: actor.(owner)
    }
  end

  defp post(path, body, key, type, headers \\ []) do
    ([{"content-type", type}] ++
       if(key, do: [{"authorization", "Bearer " <> key}], else: []) ++ headers)
    |> Enum.reduce(conn(:post, path, body), fn {k, v}, c -> put_req_header(c, k, v) end)
    |> KetWeb.PathDispatch.call(KetWeb.PathDispatch.init([]))
  end

  defp json(body, key, opts \\ []),
    do:
      post(
        opts[:path] || "/i/v1/batch",
        Jason.encode!(body),
        key,
        "application/json",
        opts[:headers] || []
      )

  defp body(conn), do: Jason.decode!(conn.resp_body)
  defp rows, do: IngestWALMemory.appended() |> Enum.flat_map(&elem(&1, 1))
  defp props({ev, _}), do: Jason.decode!(elem(ev, 8))

  defp settings(c, params, actor \\ nil),
    do:
      Ops.run(
        "ingest.update_settings",
        actor || c.admin,
        Map.put(params, "env_id", c.env.id)
      )

  defp ev(name, props, opts \\ []) do
    Map.merge(
      %{"event" => name, "anonymous_id" => "a", "properties" => props},
      Map.new(opts, fn {k, v} -> {to_string(k), v} end)
    )
  end

  describe "ingest settings Ops" do
    test "get shows defaults; update merges, audits, applies at once; authz and key ids checked",
         c do
      assert {:ok, s} = Ops.run("ingest.get_settings", c.viewer, %{"env_id" => c.env.id})

      assert s == %{
               "store_ip" => "none",
               "bot_policy" => "tag",
               "blocked_events" => [],
               "event_allowlist" => nil,
               "property_allowlist" => nil,
               "pii_props" => %{},
               "strict_schema" => false,
               "key_settings" => %{},
               "primary_source" => "sdk"
             }

      v0 = EnvConfig.get(c.env.id).config_version

      assert {:ok, %{"blocked_events" => ["spam"], "pii_props" => %{"email" => "hash"}}} =
               settings(c, %{"blocked_events" => ["spam"], "pii_props" => %{"email" => "hash"}})

      # kept: only given fields change; an empty allowlist removes it
      assert {:ok, %{"blocked_events" => ["spam"], "event_allowlist" => ["a"]}} =
               settings(c, %{"event_allowlist" => ["a"]})

      assert {:ok, %{"event_allowlist" => nil}} = settings(c, %{"event_allowlist" => []})

      cfg = EnvConfig.get(c.env.id)
      assert cfg.blocked_events == MapSet.new(["spam"])
      assert cfg.pii == %{"email" => :hash}
      assert cfg.config_version > v0

      assert Repo.aggregate(
               from(a in "audit_entries", where: a.op == "ingest.update_settings"),
               :count
             ) == 3

      assert {:error, %Ket.Error{code: :forbidden}} =
               settings(c, %{"strict_schema" => true}, c.viewer)

      assert {:error, %Ket.Error{code: :invalid_input}} =
               settings(c, %{"key_settings" => %{"nope" => %{"rate" => 1}}}, c.owner)

      # a well-formed id of no key of this environment
      assert {:error, %Ket.Error{code: :invalid_input}} =
               settings(
                 c,
                 %{"key_settings" => %{Ket.ID.generate("key") => %{"rate" => 1}}},
                 c.owner
               )

      # per-key settings are key management: keys:write (project admin), not events:write (developer)
      ks = %{"key_settings" => %{c.pk_id => %{"rate" => 1}}}
      assert {:error, %Ket.Error{code: :forbidden}} = settings(c, ks)
      assert {:ok, %{"key_settings" => %{}}} = settings(c, Map.put(ks, "key_settings", %{}))
      assert {:ok, _} = settings(c, ks, c.owner)

      # echoing the stored key settings back is no change: a developer may save the rest of the form
      assert {:ok, %{"strict_schema" => true}} = settings(c, Map.put(ks, "strict_schema", true))

      assert {:error, %Ket.Error{code: :invalid_input}} = settings(c, %{"store_ip" => "some"})
    end

    test "a cfg:<env> change message drops the node's cached config", c do
      cfg = EnvConfig.get(c.env.id)

      # the watcher is subscribed once Tables handled the load's message, and done with its first drop once it answers
      watcher = Map.fetch!(:sys.get_state(Ket.Ingest.Tables), c.env.id)

      sync = fn ->
        ref = make_ref()
        send(watcher, {:sync, self(), ref})
        assert_receive {^ref, :ok}
      end

      sync.()
      # a stale entry with a long life
      :ets.insert(:ket_ingest_env_config, {c.env.id, %{cfg | retention_days: 1}, :infinity})
      assert EnvConfig.get(c.env.id).retention_days == 1

      Phoenix.PubSub.broadcast(Ket.PubSub, "cfg:" <> c.env.id, {:cfg_changed, :flags, 99})
      # the watcher handles its mailbox in order: once it answers, the change message was handled
      sync.()
      assert :ets.lookup(:ket_ingest_env_config, c.env.id) == []
      assert EnvConfig.get(c.env.id).retention_days == 30
    end

    test "an app DB failure keeps the last loaded config; with none, ingest is refused", c do
      {:ok, _} = settings(c, %{"pii_props" => %{"email" => "hash"}})
      cfg = EnvConfig.get(c.env.id)
      watcher = Map.fetch!(:sys.get_state(Ket.Ingest.Tables), c.env.id)
      ref = make_ref()
      send(watcher, {:sync, self(), ref})
      assert_receive {^ref, :ok}

      # an expired entry, then every load fails (a table the load reads is gone)
      :ets.insert(:ket_ingest_env_config, {c.env.id, cfg, 0})
      Repo.query!("ALTER TABLE registries RENAME TO registries_off")

      if Repo.dialect() != :postgres,
        do: on_exit(fn -> Repo.query!("ALTER TABLE registries_off RENAME TO registries") end)

      assert {:ok, %{pii: %{"email" => :hash}}} = EnvConfig.fetch(c.env.id)
      EnvConfig.invalidate(c.env.id)
      assert {:error, %Ket.Error{code: :unavailable}} = EnvConfig.fetch(c.env.id)

      assert {:error, %Ket.Error{code: :unavailable}} =
               Ket.Ingest.ingest_internal(c.env.id, %{
                 "events" => [ev("x", %{"email" => "a@b.c"})]
               })

      assert rows() == []
    end
  end

  describe "governance through the edge" do
    test "blocked events, PII and the property allowlist apply alike to JSON and KPK", c do
      {:ok, _} =
        settings(c, %{
          "blocked_events" => ["spam"],
          "pii_props" => %{"email" => "hash", "ssn" => "drop"},
          "property_allowlist" => ["email", "plan"]
        })

      props = %{"email" => "a@b.c", "ssn" => "1", "plan" => "pro", "noise" => 1}
      now = System.os_time(:millisecond)

      j =
        json(
          %{"events" => [ev("signup", props, set: %{"email" => "a@b.c"}), ev("spam", %{})]},
          c.pk
        )

      assert %{"accepted" => 1, "warnings" => %{"blocked_event" => 1, "pii_hashed" => 1}} =
               body(j)

      k =
        post(
          "/i/v1/batch",
          KPK.frame(
            [
              %{
                event: "signup",
                ts: now,
                anonymous_id: "a",
                consent: 0x4001,
                properties: props,
                context: %{"$lib" => "web"}
              },
              %{event: "spam", ts: now, anonymous_id: "a", consent: 0x4001, properties: %{}}
            ],
            sent_at: now
          ),
          c.pk,
          @kpk
        )

      assert %{"accepted" => 1, "warnings" => %{"blocked_event" => 1, "pii_hashed" => 1}} =
               body(k)

      [json_row, kpk_row] = rows()
      key = EnvConfig.pii_key(c.env.id)
      hashed = :crypto.mac(:hmac, :sha256, key, "a@b.c") |> Base.encode16(case: :lower)
      assert props(json_row) == %{"email" => hashed, "plan" => "pro"}
      assert props(kpk_row) == props(json_row)
      assert Jason.decode!(elem(elem(json_row, 0), 9)) == %{"email" => hashed}

      # the warning rows carry the event's lib and never the raw value
      env_bin = elem(Ket.ID.decode(c.env.id, "env"), 1)

      ws =
        for [^env_bin, _, code, event, n, sample, lib] <- Warnings.take(true),
            do: {code, event, n, sample, lib}

      assert {"pii_hashed", "signup", 1, _, "web"} =
               Enum.find(ws, &match?({"pii_hashed", _, _, _, "web"}, &1))

      refute Enum.any?(ws, fn {_, _, _, sample, _} -> sample =~ "a@b.c" end)

      # blocked names are recorded under their name, not as a nameless per-batch count
      assert ws
             |> Enum.filter(&match?({"blocked_event", "spam", _, _, _}, &1))
             |> Enum.map(&elem(&1, 2))
             |> Enum.sum() == 2
    end

    test "events older than 7 days warn; /import does not; the response has the env's cfg_version",
         c do
      now = System.os_time(:millisecond)
      r = json(%{"events" => [ev("x", %{}, ts: now - 8 * @day)]}, c.pk)

      assert %{"accepted" => 1, "warnings" => %{"old_timestamp" => 1}, "cfg_version" => v} =
               body(r)

      assert is_integer(v)

      r = json(%{"events" => [ev("x", %{}, ts: now - 8 * @day)]}, c.sk, path: "/i/v1/import")
      assert %{"accepted" => 1} = b = body(r)
      refute Map.has_key?(b, "warnings")
    end

    test "a retried skewed batch gets the same timestamps", c do
      now = System.os_time(:millisecond)
      batch_id = Ecto.UUID.generate()
      # the client clock is 2 h behind: its events are shifted forward
      body = %{
        "batch_id" => batch_id,
        "sent_at" => now - 7_200_000,
        "events" => [ev("x", %{}, ts: now - 7_200_500)]
      }

      assert json(body, c.pk).status == 200
      :ets.delete_all_objects(:ket_ingest_dedup)
      assert json(body, c.pk).status == 200
      [{a, _}, {b, _}] = rows()
      assert elem(a, 1) == elem(b, 1)
      assert abs(elem(a, 1) - (now - 500)) < 5_000
    end
  end

  describe "keys" do
    test "allowed_origins: other browser origins get 403; no Origin passes", c do
      {:ok, _} =
        settings(
          c,
          %{
            "key_settings" => %{
              c.pk_id => %{"allowed_origins" => ["https://app.example.com", "https://*.shop.dev"]}
            }
          },
          c.owner
        )

      from = fn origin ->
        json(%{"events" => [ev("x", %{})]}, c.pk,
          headers: if(origin, do: [{"origin", origin}], else: [])
        )
      end

      assert from.("https://evil.example").status == 403
      assert from.("https://shop.dev").status == 403
      assert from.("https://app.example.com").status == 200
      assert from.("https://eu.shop.dev").status == 200
      assert from.(nil).status == 200
      # a secret key is never origin-checked
      assert json(%{"events" => [ev("x", %{})]}, c.sk,
               headers: [{"origin", "https://evil.example"}]
             ).status == 200

      assert Ket.Ingest.origin_allowed?(["*"], "https://x.y")
      refute Ket.Ingest.origin_allowed?(["https://*.a.b"], "http://x.a.b")
    end

    test "a key's own rate replaces its kind's", c do
      {:ok, _} =
        settings(c, %{"key_settings" => %{c.pk_id => %{"rate" => 1, "burst" => 2}}}, c.owner)

      assert json(%{"events" => [ev("x", %{}), ev("y", %{})]}, c.pk).status == 200
      r = json(%{"events" => [ev("z", %{})]}, c.pk)
      assert r.status == 429
      assert get_resp_header(r, "retry-after") != []
    end
  end

  describe "edge protocol" do
    test "PostHog: the key is authenticated before the body is parsed", c do
      # no Ket key in the body: 401, not a JSON error, so the decoder never ran
      r = post("/i/v1/compat/posthog/e", "{not json", nil, "application/json")
      assert {r.status, body(r)["code"]} == {401, "unauthenticated"}

      ok = Jason.encode!(%{"api_key" => c.pk, "event" => "x", "distinct_id" => "d"})
      assert post("/i/v1/compat/posthog/e", ok, nil, "application/json").status == 200

      # a valid key elsewhere in the body does not authenticate a different api_key
      other =
        Jason.encode!(%{
          "api_key" => "phc_x",
          "event" => "x",
          "distinct_id" => "d",
          "properties" => %{"k" => c.pk}
        })

      assert post("/i/v1/compat/posthog/e", other, nil, "application/json").status == 401
    end

    test "request ids are echoed or made; capabilities lists limits and endpoints" do
      r = KetWeb.PathDispatch.call(conn(:get, "/i/v1/capabilities"), KetWeb.PathDispatch.init([]))
      assert [id] = get_resp_header(r, "x-request-id")
      assert "req_" <> _ = id

      caps = Jason.decode!(r.resp_body)
      assert caps["limits"]["properties"] == 512
      assert caps["endpoints"]["batch"] == "/i/v1/batch"
      assert caps["kpk_versions"] == [1]

      own =
        conn(:get, "/i/v1/capabilities")
        |> put_req_header("x-request-id", "req-123.abc")
        |> KetWeb.PathDispatch.call(KetWeb.PathDispatch.init([]))

      assert get_resp_header(own, "x-request-id") == ["req-123.abc"]

      bad =
        conn(:get, "/i/v1/capabilities")
        |> put_req_header("x-request-id", "no spaces <allowed>")
        |> KetWeb.PathDispatch.call(KetWeb.PathDispatch.init([]))

      refute get_resp_header(bad, "x-request-id") == ["no spaces <allowed>"]
    end
  end

  describe "events.capture" do
    test "stores server-side events, backfills without the age warning, dedups by batch_id, needs events:write",
         c do
      now = System.os_time(:millisecond)
      batch_id = Ecto.UUID.generate()

      params = %{
        "env_id" => c.env.id,
        "batch_id" => batch_id,
        "historical" => true,
        "events" => [%{"event" => "imported", "app_user_id" => "u1", "ts" => now - 20 * @day}]
      }

      assert {:ok, %{accepted: 1, duplicate: false} = r} =
               Ops.run("events.capture", c.admin, params)

      refute Map.has_key?(r, :warnings)
      assert [{ev, _}] = rows()
      assert {elem(ev, 0), elem(ev, 3), elem(ev, 13)} == {"imported", "u1", true}

      # the audit row holds counts and the batch id, never the raw events (PII governance would be bypassed)
      assert [%{changes: changes}] =
               Repo.all(from a in Ket.Audit.Entry, where: a.op == "events.capture")

      assert changes == %{
               "accepted" => [nil, 1],
               "batch_id" => [nil, batch_id],
               "historical" => [nil, true]
             }

      assert {:ok, %{duplicate: true}} = Ops.run("events.capture", c.admin, params)
      assert {:error, %Ket.Error{code: :forbidden}} = Ops.run("events.capture", c.viewer, params)

      # not historical: the 7-day warning applies
      assert {:ok, %{warnings: %{old_timestamp: 1}}} =
               Ops.run("events.capture", c.admin, %{
                 params
                 | "historical" => false,
                   "batch_id" => Ecto.UUID.generate()
               })
    end
  end
end
