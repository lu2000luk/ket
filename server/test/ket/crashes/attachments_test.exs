defmodule Ket.Crashes.AttachmentsTest do
  # #89: the pipeline uploads spooled attachments to object storage (and a replay finds them), attachments.get
  # signs a download link, the retention prune, and crashes.context (breadcrumbs, events before the crash, flags
  # at crash time joined to flag versions, AI links) against a real ClickHouse. The app env (storage root,
  # :ingest wal_dir, boot ch_url) is node-global: not async.
  use Ket.AnalyticsCase, repo: true

  alias Ket.{Actor, Ops, Storage, Tenancy}
  alias Ket.Audit.Entry
  alias Ket.Crashes.{Attachments, Normalize, Pipeline, Spool}
  alias Ket.Flags.{Revision, Store}
  alias Ket.QueryFixture, as: F
  alias Ket.Tenancy.{Member, Membership}

  @moduletag :tmp_dir
  @moduletag :capture_log
  @host System.get_env("KET_DEPS_HOST", "127.0.0.1")
  @sys %Actor{kind: :system}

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

  setup %{tmp_dir: dir} do
    {:ok, org} = Tenancy.create_org(%{slug: "acme", name: "Acme"})
    {:ok, p} = Tenancy.create_project(%{org_id: org.id, slug: "app", name: "App"})

    {:ok, env} =
      Tenancy.create_environment(%{project_id: p.id, slug: "prod", name: "prod", kind: :custom})

    owner = Repo.insert!(%Member{email: "o@b.c"})
    Repo.insert!(%Membership{org_id: org.id, member_id: owner.id, role: "owner"})

    ingest = Application.get_env(:ket, :ingest)
    storage = Application.get_env(:ket, Storage)
    Application.put_env(:ket, :ingest, Keyword.put(ingest, :wal_dir, Path.join(dir, "wal")))
    Application.put_env(:ket, Storage, root: Path.join(dir, "objects"))
    Spool.reset()

    on_exit(fn ->
      Application.put_env(:ket, :ingest, ingest)

      if storage,
        do: Application.put_env(:ket, Storage, storage),
        else: Application.delete_env(:ket, Storage)

      Spool.reset()
    end)

    %{
      org: org,
      p: p,
      env: env,
      scope: %{org_id: org.id, project_id: p.id, env_id: env.id},
      owner: %Actor{kind: :member, id: owner.id, org_id: org.id, request_id: "r1"}
    }
  end

  defp spool(bytes) do
    {:ok, h} = Spool.open(%{"length" => byte_size(bytes)})
    {:ok, h} = Spool.write(h, bytes)
    {:ok, ref} = Spool.close(h)
    ref
  end

  defp ref(spooled, name, type) do
    %{
      "id" => spooled.id,
      "name" => name,
      "content_type" => "text/plain",
      "attachment_type" => type,
      "size" => spooled.size,
      path: spooled.path
    }
  end

  defp record(event, refs) do
    %{
      columns: %{
        ts: DateTime.from_unix!(event["timestamp"], :millisecond),
        uuid: event["event_id"] |> String.replace("-", "") |> Base.decode16!(case: :lower),
        issue_id: <<0::128>>,
        fingerprint: <<0::128>>,
        platform: event["platform"],
        level: event["level"],
        release: "web@1.0",
        handled: 0,
        exception_type: "TypeError",
        priority: 0
      },
      payload: IO.iodata_to_binary(:zstd.compress(Jason.encode!(event))),
      attachments: refs
    }
  end

  defp event(ts_ms, extra \\ %{}) do
    {:ok, e} =
      Normalize.event(
        %{
          "event_id" => "0193f1c2-5a2b-7c3d-8e4f-123456789abc",
          "timestamp" => ts_ms / 1000,
          "platform" => "javascript",
          "exception" => %{"values" => [%{"type" => "TypeError", "value" => "x is undefined"}]},
          "breadcrumbs" => %{
            "values" => [
              %{
                "timestamp" => (ts_ms - 2_000) / 1000,
                "type" => "http",
                "message" => "GET /cart 500",
                "data" => %{"body" => "card=4111"}
              }
            ]
          },
          "extra" => extra,
          "user" => %{"id" => "user-1"},
          "session_id" => F.uuid(77),
          "ai" => %{"conversation_id" => "conv-1", "message_id" => "msg-1"}
        },
        "event",
        %{},
        ts_ms
      )

    e
  end

  defp decode(rec),
    do: rec.payload |> :zstd.decompress() |> IO.iodata_to_binary() |> Jason.decode!()

  defp env_uuid(env) do
    {:ok, bin} = Ket.ID.decode(env.id, "env")
    Ecto.UUID.cast!(bin)
  end

  defp insert_crash(fx, env, payload, ts) do
    hex = payload |> Jason.encode!() |> Base.encode16()

    Ch.query!(
      fx.w,
      """
      INSERT INTO #{fx.db}.crash_occurrences (env_id, ts, uuid, user_id, session_id, release, platform, level,
        handled, exception_type, message, received_at, retention_days, payload, identity_verified)
      SELECT toUUID('#{env_uuid(env)}'), fromUnixTimestamp64Milli(#{ts}, 'UTC'),
        toUUID('#{payload["event_id"]}'), toUUID('#{F.uuid(1)}'), toUUID('#{F.uuid(77)}'), 'web@1.0',
        'javascript', 'error', 0, 'TypeError', 'x', fromUnixTimestamp64Milli(#{ts}, 'UTC'), 365,
        unhex('#{hex}'), 1
      """,
      [],
      settings: [insert_deduplicate: 0]
    )
  end

  test "the pipeline uploads spooled attachments; attachments.get signs a 5-minute link", c do
    ts = System.os_time(:millisecond)
    log = spool("hello log")
    dump = spool("MDMP....")
    assert Spool.used() == 17
    refs = [ref(log, "../app.log", "event.attachment"), ref(dump, "crash.dmp", "event.minidump")]
    rec = Pipeline.process(c.env.id, record(event(ts), refs))

    payload = decode(rec)
    assert [a, d] = payload["attachments"]
    assert a["stored"] and d["stored"]
    refute Map.has_key?(a, "path")
    assert String.starts_with?(a["key"], "#{c.org.id}/#{c.p.id}/#{c.env.id}/attachments/")
    assert d["key"] =~ "/crash-dumps/"
    assert Storage.get(a["key"]) == {:ok, "hello log"}
    refute File.exists?(log.path)
    assert Spool.used() == 0

    # a replay of the same record: the spool files are gone, the objects are found, the entries are the same
    assert decode(Pipeline.process(c.env.id, record(event(ts), refs)))["attachments"] == [a, d]

    insert_crash(c.fx, c.env, payload, ts)
    params = %{"env_id" => c.env.id, "crash_id" => payload["event_id"], "id" => a["id"]}

    assert {:ok, link} = Ops.run("attachments.get", c.owner, params, conn: c.fx.r)
    assert %{name: "../app.log", size: 9, attachment_type: "event.attachment"} = link
    assert DateTime.diff(link.expires_at, DateTime.utc_now()) in 290..300
    [_, token] = String.split(link.url, "/api/v1/objects/")
    assert {:ok, %{key: key, filename: "app.log"}} = Storage.verify(token)
    assert key == a["key"]

    # a sensitive read: audited
    assert Repo.exists?(from e in Entry, where: e.op == "read:attachments.get")

    assert {:error, %{code: :not_found}} =
             Ops.run("attachments.get", c.owner, %{params | "id" => "att_nope"}, conn: c.fx.r)

    # an agent without an explicit pii:read grant
    agent = %Actor{
      kind: :agent,
      id: "agt_x",
      org_id: c.org.id,
      on_behalf_of: c.owner.id,
      scopes: ["crashes:read"]
    }

    assert {:error, %{code: :forbidden}} =
             Ops.run("attachments.get", agent, params, conn: c.fx.r)

    # an MCP token is held to the same rule
    mcp = %{agent | kind: :mcp, id: "key_x"}

    assert {:error, %{code: :forbidden}} =
             Ops.run("attachments.get", mcp, params, conn: c.fx.r)

    # past the retention: the object is pruned, the link is not_found
    assert {:ok, 2} = Attachments.prune(now: ts + 31 * 86_400_000)

    assert {:error, %{code: :not_found}} =
             Ops.run("attachments.get", c.owner, params, conn: c.fx.r)
  end

  test "an upload into an env that is gone keeps the spool file for the janitor", _c do
    log = spool("x")

    assert [%{"stored" => false, "key" => nil}] =
             Attachments.store("env_01h455vb4pex5vsknk084sn02q", [
               ref(log, "a", "event.attachment")
             ])

    assert File.exists?(log.path)
  end

  test "crashes.context: breadcrumbs, events before the crash, flags at crash time, AI links",
       c do
    {:ok, _} =
      Store.create(
        c.p.id,
        %{key: "new-checkout", name: "New checkout", value_type: "boolean"},
        @sys
      )

    {:ok, _} = Store.create(c.p.id, %{key: "beta", name: "Beta", value_type: "boolean"}, @sys)
    {:ok, %{version: at_crash}} = Store.toggle(c.env.id, "beta", true, @sys)
    {:ok, %{version: now_v}} = Store.toggle(c.env.id, "beta", false, @sys)

    # the crash is an hour ahead; the second toggle happened after it
    ts = System.os_time(:millisecond) + 3_600_000
    later = DateTime.from_unix!(ts + 3_600_000, :millisecond)
    {:ok, beta_def} = Store.get_definition(c.p.id, "beta")

    Repo.update_all(
      from(r in Revision,
        where: r.flag_id == ^beta_def.id and r.env_id == ^c.env.id and r.version == ^now_v
      ),
      set: [inserted_at: later]
    )

    flags = %{"new-checkout" => true, "beta" => "on", "ghost" => 3, "bad" => %{}}
    rec = Pipeline.process(c.env.id, record(event(ts, %{"$active_flags" => flags}), []))
    payload = decode(rec)
    assert payload["flags"] == %{"new-checkout" => "true", "beta" => "on", "ghost" => "3"}
    insert_crash(c.fx, c.env, payload, ts)

    at = fn ms ->
      ms |> DateTime.from_unix!(:millisecond) |> Calendar.strftime("%Y-%m-%d %H:%M:%S")
    end

    e = env_uuid(c.env)

    F.events(c.fx, [
      {"e1", 1, "checkout_started", at.(ts - 60_000), env: e, session: 77, path: "/checkout"},
      {"e2", 1, "too_early", at.(ts - 600_000), env: e, session: 77},
      {"e3", 2, "other_session", at.(ts - 60_000), env: e, session: 78}
    ])

    Ch.query!(c.fx.w, """
    INSERT INTO #{c.fx.db}.flag_exposures (env_id, flag_key, day, user_id, variant, first_ts, last_ts, exposures,
      flag_version, retention_days)
    SELECT toUUID('#{e}'), 'new-checkout', toDate(fromUnixTimestamp64Milli(#{ts - 120_000}, 'UTC')),
      toUUID('#{F.uuid(1)}'), 'true', fromUnixTimestamp64Milli(#{ts - 120_000}, 'UTC'),
      fromUnixTimestamp64Milli(#{ts + 60_000}, 'UTC'), 3, 5, 365
    """)

    Ch.query!(c.fx.w, """
    INSERT INTO #{c.fx.db}.ai_requests (env_id, ts, uuid, conversation_id, user_id)
    SELECT toUUID('#{e}'), fromUnixTimestamp64Milli(#{ts - 30_000}, 'UTC'),
      toUUID('#{F.uuid(9)}'), 'conv-1', toUUID('#{F.uuid(1)}')
    """)

    assert {:ok, ctx} =
             Ops.run(
               "crashes.context",
               c.owner,
               %{"env_id" => c.env.id, "id" => payload["event_id"]},
               conn: c.fx.r
             )

    assert [%{"type" => "http", "message" => "GET /cart 500", "data" => _}] = ctx.breadcrumbs

    # without pii:read the breadcrumbs lose their free-form data
    agent = %Actor{
      kind: :mcp,
      id: "key_x",
      org_id: c.org.id,
      on_behalf_of: c.owner.id,
      scopes: ["crashes:read"]
    }

    assert {:ok, masked} =
             Ops.run(
               "crashes.context",
               agent,
               %{"env_id" => c.env.id, "id" => payload["event_id"]},
               conn: c.fx.r
             )

    assert [crumb] = masked.breadcrumbs
    assert crumb["message"] == "GET /cart 500" and not Map.has_key?(crumb, "data")
    assert [%{event: "checkout_started", pathname: "/checkout"}] = ctx.events_before

    assert [beta, ghost, checkout] = ctx.flags
    assert %{key: "beta", variant: "on", source: "sdk", name: "Beta"} = beta
    assert beta.version == at_crash and beta.current_version == now_v and at_crash < now_v
    assert %{key: "ghost", variant: "3", flag_id: nil, version: nil} = ghost

    assert %{key: "new-checkout", source: "sdk+exposure", exposed_variant: "true", version: 5} =
             checkout

    assert "flg_" <> _ = checkout.flag_id

    assert %{
             conversation_id: "conv-1",
             message_id: "msg-1",
             preceding_request: %{id: "air_" <> _}
           } =
             ctx.ai
  end
end
