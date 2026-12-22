defmodule Ket.Compliance.DSRTest do
  # 06 §5.6 against a throwaway ClickHouse database migrated with the real migrations: every table with a
  # `ket:dsr subject_columns` header gets the subject's rows (and a bystander's), every registered store is run,
  # and afterwards no table shows the subject while the bystander stays: the store registry erases fully.
  # ClickHouse only: it drives the ClickHouse store below Ket.Analytics; the DuckDB store is #195's (its own tests)
  use Ket.AnalyticsCase, repo: true, backends: [:clickhouse]

  alias Ket.{Actor, Ops, Storage, Tenancy}
  alias Ket.AI.Conversation
  alias Ket.Compliance.{DeleteBatcher, DSR, ExportSink, Subject, Suppression, Tombstones}
  alias Ket.Compliance.DSR.{CH, Request}
  alias Ket.Feedback.Entry
  alias Ket.QueryFixture, as: F
  alias Ket.Revenue.{Customer, Source}

  @moduletag :tmp_dir
  @moduletag :capture_log

  defmodule Hooks do
    @moduledoc false
    def run_job(env_id, hook, ctx, opts) do
      send(:dsr_test, {:hook, env_id, hook, ctx.(), opts[:trigger_id]})
      {:ok, %{results: [], effects: []}}
    end
  end

  # the object key column of each table that names stored objects
  @key_cols %{
    "object_refs" => "key",
    "ai_bodies" => "request_ref",
    "script_invocations" => "ctx_ref",
    "crash_occurrences" => "dump_key"
  }

  setup_all do
    fx = F.setup_db()
    on_exit(fn -> F.drop(fx) end)
    %{fx: fx}
  end

  setup %{fx: fx, tmp_dir: dir} do
    {:ok, ch} = Ch.start_link(F.conn() ++ [database: fx.db])
    Application.put_env(:ket, Ket.Compliance.DSR, conn: ch, hooks: Hooks)
    Application.put_env(:ket, Ket.Users, ch: ch)
    Application.put_env(:ket, Ket.Storage, root: dir)
    Process.register(self(), :dsr_test)

    on_exit(fn ->
      for m <- [Ket.Compliance.DSR, Ket.Users, Ket.Storage], do: Application.delete_env(:ket, m)
    end)

    opts = Ket.Jobs.options(false, Ket.Application.jobs())
    start_supervised!({Oban, Keyword.put(opts, :testing, :manual)})

    {:ok, org} = Tenancy.create_org(%{slug: "acme", name: "Acme"})
    {:ok, prj} = Tenancy.create_project(%{org_id: org.id, slug: "app", name: "App"})

    {:ok, env} =
      Tenancy.create_environment(%{
        project_id: prj.id,
        slug: "prod",
        name: "P",
        kind: :production
      })

    u = Ket.ID.derive_user(env.id, :app_user, "u_1")
    a = Ket.ID.derive_user(env.id, :anonymous, "a_1")

    %{
      ch: ch,
      org: org,
      prj: prj,
      env: env,
      u: u,
      a: a,
      scope: %{org_id: org.id, project_id: prj.id, env_id: env.id},
      admin: %Actor{kind: :system, id: "system", org_id: org.id}
    }
  end

  defp uuid("env_" <> _ = id), do: id |> Ket.ID.decode("env") |> elem(1) |> Ecto.UUID.cast!()
  defp uuid("usr_" <> _ = id), do: id |> Ket.ID.decode("usr") |> elem(1) |> Ecto.UUID.cast!()

  defp subject_tables, do: for({t, {:subject, _}} <- CH.headers(), do: t) |> Enum.sort()

  # one row of `table` with the given ids; every other column keeps its default (timestamps now)
  defp insert_row(c, table, ids) do
    cols =
      Ch.query!(
        c.ch,
        "SELECT name, type FROM system.columns WHERE database = currentDatabase() AND table = {t:String} " <>
          "AND default_kind NOT IN ('MATERIALIZED', 'ALIAS')",
        %{"t" => table}
      ).rows

    subject = CH.columns(table)

    pairs =
      for [name, type] <- cols,
          v = value(table, name, type, subject, ids, c),
          v != nil,
          do: {name, v}

    sql =
      "INSERT INTO #{table} (#{Enum.map_join(pairs, ", ", &elem(&1, 0))}) SELECT " <>
        Enum.map_join(pairs, ", ", &elem(&1, 1))

    case Ch.query(c.ch, sql) do
      {:ok, _} -> :ok
      {:error, e} -> flunk("seeding #{table} failed: #{Exception.message(e)}")
    end
  end

  defp value(table, name, type, subject, ids, c),
    do: subject_value(name, name in subject, ids) || column_value(table, name, type, ids, c)

  defp subject_value(name, true, ids) when name in ~w(user_id from_user_id to_user_id),
    do: "toUUID('#{uuid(ids.user)}')"

  defp subject_value("app_user_id", true, ids), do: "'#{ids.app}'"
  defp subject_value("anonymous_id", true, ids), do: "'#{ids.anon}'"

  defp subject_value(name, true, ids) when name in ~w(distinct_id from_distinct_id),
    do: "'#{ids.distinct}'"

  defp subject_value(_name, _subject?, _ids), do: nil

  defp column_value(_table, "env_id", _type, _ids, c), do: "toUUID('#{uuid(c.env.id)}')"
  defp column_value(_table, "device_id", _type, ids, _c), do: "toUUID('#{ids.device}')"
  defp column_value(_table, "retention_days", _type, _ids, _c), do: "30"
  # user_platforms_mv only keeps events with an OS or SDK
  defp column_value("events", "lib", _type, _ids, _c), do: "'web'"

  # arrays (request_traces ids) keep their empty default
  defp column_value(_table, _name, "Array(" <> _, _ids, _c), do: nil

  defp column_value(table, name, type, ids, _c) do
    cond do
      @key_cols[table] == name -> "'#{ids.key}'"
      String.starts_with?(type, "AggregateFunction") -> nil
      # an enum's first value (the default 0 need not be one)
      type =~ ~r/^(LowCardinality\()?Enum/ -> hd(Regex.run(~r/'[^']*'/, type))
      # distinct sort keys: replacing tables must not collapse the subject's rows with the bystander's
      type =~ "UUID" -> "generateUUIDv4()"
      type == "String" -> "toString(generateUUIDv4())"
      type =~ "DateTime" -> Map.get(ids, :ts, "now()")
      type =~ ~r/\bDate\b/ -> "today()"
      true -> nil
    end
  end

  defp aggregating?(c, table) do
    sql =
      "SELECT count() FROM system.columns WHERE database = currentDatabase() AND table = {t:String} " <>
        "AND type LIKE 'AggregateFunction(%'"

    Ch.query!(c.ch, sql, %{"t" => table}).rows != [[0]]
  end

  defp object(c, name) do
    key = Storage.key(c.scope, "attachments", name, nil)
    {:ok, _} = Storage.put(key, "data of #{name}")
    key
  end

  # the subject's two identities (app user u_1, merged anonymous a_1) and a bystander in every subject table
  defp seed(c) do
    device = Ecto.UUID.generate()

    # tables with aggregate-state columns are written by their materialized views (over `events`), never directly
    direct = Enum.reject(subject_tables(), &aggregating?(c, &1))

    keys =
      for t <- direct, into: %{} do
        k1 = if @key_cols[t], do: object(c, "#{t}-1"), else: ""
        k2 = if @key_cols[t], do: object(c, "#{t}-2"), else: ""
        b = if @key_cols[t], do: object(c, "#{t}-b"), else: ""

        insert_row(c, t, %{
          user: c.u,
          app: "u_1",
          anon: "a_1",
          distinct: "u_1",
          device: device,
          key: k1
        })

        insert_row(c, t, %{
          user: c.a,
          app: "u_1",
          anon: "a_1",
          distinct: "a_1",
          device: device,
          key: k2
        })

        insert_row(c, t, %{
          user: Ket.ID.derive_user(c.env.id, :app_user, "b_1"),
          app: "b_1",
          anon: "ab_1",
          distinct: "b_1",
          device: Ecto.UUID.generate(),
          key: b
        })

        {t, {k1, k2, b}}
      end

    # the identity merge a_1 -> u_1 (newest version wins)
    Ch.query!(c.ch, """
    INSERT INTO user_id_overrides (env_id, from_user_id, to_user_id, from_distinct_id, reason, version, squashed,
      is_deleted, created_at)
    SELECT toUUID('#{uuid(c.env.id)}'), toUUID('#{uuid(c.a)}'), toUUID('#{uuid(c.u)}'), 'a_1', 1, 10, 0, 0, now64(3)
    """)

    %{device: device, keys: keys}
  end

  defp seed_app(c) do
    shot = object(c, "screenshot")
    now = DateTime.utc_now()

    Repo.insert!(%Entry{
      id: Ket.ID.generate("fbk"),
      env_id: c.env.id,
      source: "widget",
      kind: "bug",
      message: "it broke",
      user_id: c.u,
      app_user_id: "u_1",
      screenshot_key: shot,
      inserted_at: now,
      updated_at: now
    })

    Repo.insert!(%Conversation{
      id: Ket.ID.generate("cnv"),
      env_id: c.env.id,
      key_hash: :crypto.strong_rand_bytes(32),
      user_id: c.u,
      first_seen_at: now,
      last_seen_at: now
    })

    src =
      Repo.insert!(%Source{
        org_id: c.org.id,
        env_id: c.env.id,
        provider: :stripe,
        name: "stripe",
        config: %{}
      })

    Repo.insert!(%Customer{
      env_id: c.env.id,
      source_id: src.id,
      customer_id: "cus_1",
      app_user_id: "u_1"
    })

    {:ok, _} = Ket.UserKV.set(%Actor{kind: :system, id: "system"}, c.env.id, c.u, "plan", "pro")

    {:ok, _} =
      Ket.Computed.put(%Actor{kind: :script, id: "scv_test"}, c.env.id, "score", 5, user_id: c.u)

    {:ok, cohort} =
      Ket.Cohorts.create(c.prj.id, %{
        name: "vips",
        kind: :static,
        definition: %{id_type: "app_user_id", ids: ["u_1", "keep_me"]}
      })

    %{shot: shot, cohort: cohort}
  end

  defp counts(c, set),
    do: Map.new(subject_tables(), fn t -> {t, elem(CH.count([t], set, conn: c.ch), 1)} end)

  defp env_rows(c, t),
    do:
      Ch.query!(c.ch, "SELECT count() FROM #{t} WHERE env_id = {e:UUID}", %{"e" => uuid(c.env.id)}).rows
      |> hd()
      |> hd()

  defp drain, do: Oban.drain_queue(queue: :compliance)

  defp erase(c) do
    {:ok, r, :created} =
      DSR.create(c.env, %{type: "erase", subject: %{app_user_id: "u_1"}}, c.admin)

    :ok = DSR.resolve(r.id)
    drain()
    {:ok, _} = DeleteBatcher.flush(c.env.id)
    Repo.get!(Request, r.id)
  end

  describe "erase" do
    test "every store erases the subject everywhere, the bystander stays", c do
      %{keys: keys} = seed(c)
      app = seed_app(c)

      # script log lines have no user column: they go with the subject's invocations (by inv_id)
      Ch.query!(c.ch, """
      INSERT INTO script_logs (env_id, ts, inv_id, script_id, version_id, seq, level, message, attrs)
      SELECT env_id, ts, inv_id, script_id, version_id, 0, 'info', 'line', '' FROM script_invocations
      """)

      assert env_rows(c, "script_logs") == 3

      {:ok, set} = Subject.resolve(c.env.id, {:app_user_id, "u_1"})
      assert Enum.sort([c.u, c.a]) == set.user_ids
      assert "a_1" in set.anonymous_ids and set.app_user_ids == ["u_1"]
      assert set.device_ids != []

      before = counts(c, set)

      # every subject table holds the subject
      assert Enum.filter(before, fn {_, n} -> n == 0 end) == []
      consent_rows = env_rows(c, "consent_records")

      r = erase(c)
      assert r.status == "logically_complete"
      assert Enum.all?(DSR.tasks(r.id), &(&1.state == "done"))

      # Ket instances that hold copies read who is gone (21 §9.2)
      salt = Tombstones.salt(c.env.id)
      hashes = c.env.id |> Tombstones.list({0, ""}, 100) |> Enum.map(& &1.subject_hash)
      assert Tombstones.hash(salt, "u_1") in hashes and Tombstones.hash(salt, "a_1") in hashes

      assert Enum.filter(counts(c, set), fn {_, n} -> n > 0 end) == []
      # consent proof is pseudonymized, not deleted (OD-22)
      assert env_rows(c, "consent_records") == consent_rows
      assert Enum.filter(subject_tables(), &(env_rows(c, &1) == 0)) == [], "bystander rows stay"
      assert env_rows(c, "script_logs") == 1

      # objects named by the subject's rows are gone, the bystander's stay
      for {_t, {k1, k2, b}} <- keys, k1 != "" do
        assert {:error, _} = Storage.get(k1)
        assert {:error, _} = Storage.get(k2)
        assert {:ok, _} = Storage.get(b)
      end

      # app DB stores
      assert {:ok, []} = Ket.UserKV.list(c.env.id, c.u)
      assert Ket.Computed.user_values(c.env.id, c.u) == []
      assert Repo.aggregate(Entry, :count) == 0
      assert {:error, _} = Storage.get(app.shot)
      assert Repo.aggregate(Conversation, :count) == 0
      assert [%Customer{app_user_id: nil}] = Repo.all(Customer)
      {:ok, cohort} = Ket.Cohorts.get(c.prj.id, app.cohort.id)
      assert cohort.definition["ids"] == ["keep_me"]
    end

    test "the edge drops the subject's data from before the request, then the hook, sweep and purge run",
         c do
      seed(c)
      r = erase(c)
      t0 = DateTime.to_unix(r.requested_at, :millisecond)

      # 06 §5.6.5: events with ts <= the watermark are dropped, later ones kept, other people untouched
      assert Suppression.drop?(c.env.id, t0 - 1_000, nil, "u_1")
      assert Suppression.drop?(c.env.id, t0, "a_1", nil)
      refute Suppression.drop?(c.env.id, t0 + 60_000, nil, "u_1")
      refute Suppression.drop?(c.env.id, t0 - 1_000, nil, "b_1")

      ev = fn ts, anon, app ->
        {"e", ts, anon, app, nil, nil, 0, nil, nil, nil, nil, [], [], true}
      end

      assert {[kept], 1} =
               Suppression.filter([ev.(t0 - 5, "a_1", nil), ev.(t0 - 5, "x", "b_1")], c.env.id)

      assert elem(kept, 3) == "b_1"

      # users.deleted, once per erased usr_ id
      drain()
      assert_received {:hook, env_id, "users.deleted", %{deleted: %{dsrId: id}}, "dsr:" <> _}
      assert env_id == c.env.id and id == r.id
      assert_received {:hook, _, "users.deleted", _, _}

      # SweepLate: a late row from before the request goes, a row from after it stays
      late = fn ms, tag ->
        Ch.query!(c.ch, """
        INSERT INTO events (env_id, ts, event, uuid, distinct_id, user_id, app_user_id, retention_days, received_at)
        SELECT toUUID('#{uuid(c.env.id)}'), fromUnixTimestamp64Milli(#{ms}), '#{tag}', generateUUIDv4(), 'u_1',
          toUUID('#{uuid(c.u)}'), 'u_1', 30, now64(3)
        """)
      end

      late.(t0 - 3_600_000, "late_old")
      late.(t0 + 3_600_000, "late_new")
      :ok = DSR.sweep_late(r.id)
      drain()
      {:ok, _} = DeleteBatcher.flush(c.env.id)

      assert Ch.query!(c.ch, "SELECT event FROM events WHERE event LIKE 'late_%'").rows == [
               ["late_new"]
             ]

      # PhysicalPurge applies the masks and completes the request with its report
      assert {:ok, _} = DSR.physical_purge()
      r = Repo.get!(Request, r.id)
      assert r.status == "complete" and r.completed_at
      {:ok, json} = Storage.get(r.report_key)
      report = Jason.decode!(json)
      assert Enum.any?(report["stores"], &(&1["store"] == "ch:events" and &1["state"] == "done"))
      assert Enum.any?(report["exempt"], &(&1["table"] == "event_hourly"))
      assert {:ok, _} = Storage.get(String.replace_suffix(r.report_key, ".json", ".html"))
    end

    test "verify ignores the subject's events after the request (the edge accepts them)", c do
      r = erase(c)
      assert r.status == "logically_complete"

      # no PhysicalPurge completion before SweepLate ran
      assert {:ok, _} = DSR.physical_purge()
      assert Repo.get!(Request, r.id).status == "logically_complete"

      # heatmap_points: timestamped, no materialized view fans it out to untimestamped tables
      insert_row(c, "heatmap_points", %{
        user: c.u,
        app: "u_1",
        anon: "a_1",
        distinct: "u_1",
        device: Ecto.UUID.generate(),
        key: "",
        ts: "now() + INTERVAL 1 HOUR"
      })

      Repo.update_all(from(x in Request, where: x.id == ^r.id), set: [status: "processing"])
      :ok = DSR.advance(r.id)
      assert Repo.get!(Request, r.id).status == "logically_complete"

      # a new erasure of the same person is filed, not swallowed by the logically complete one
      assert {:ok, %{id: new}, :created} =
               DSR.create(c.env, %{type: "erase", subject: %{app_user_id: "u_1"}}, c.admin)

      assert new != r.id
    end

    test "an email resolves through its pii-hashed property; an email nobody has fails", c do
      hash =
        :hmac
        |> :crypto.mac(:sha256, Subject.pii_key(c.env.id), "ann@example.com")
        |> Base.encode16(case: :lower)

      Ch.query!(c.ch, """
      INSERT INTO user_properties (env_id, user_id, key, value, value_type, version, is_deleted, ts, source_uuid)
      SELECT toUUID('#{uuid(c.env.id)}'), toUUID('#{uuid(c.u)}'), '$email', '"#{hash}"', 'string', 1, 0,
        now64(3), generateUUIDv4()
      """)

      assert {:ok, %Subject{user_ids: users}} =
               Subject.resolve(c.env.id, {:email, "Ann@Example.com"}, conn: c.ch)

      assert c.u in users

      {:ok, r, :created} =
        DSR.create(c.env, %{type: "erase", subject: %{email: "nobody@example.com"}}, c.admin)

      :ok = DSR.resolve(r.id)

      assert %{status: "failed", error: "no data found for the subject"} =
               Repo.get!(Request, r.id)
    end

    test "an unreadable subject set retries the batched tasks instead of leaving them queued",
         c do
      {:ok, r, :created} =
        DSR.create(c.env, %{type: "erase", subject: %{app_user_id: "u_1"}}, c.admin)

      :ok = DSR.resolve(r.id)
      drain()
      r = Repo.get!(Request, r.id)
      _ = Storage.delete(r.resolved_set_key)

      assert {:error, %{code: :unavailable}} = DeleteBatcher.flush(c.env.id)

      batched = Repo.all(from(t in DSR.Task, where: t.dsr_id == ^r.id and t.state == "queued"))
      assert batched != []
      assert Enum.all?(batched, &(&1.attempts == 1 and &1.error == "subject set unreadable"))
    end

    test "a store failing leaves the request processing until it succeeds", c do
      seed(c)

      {:ok, r, :created} =
        DSR.create(c.env, %{type: "erase", subject: %{anonymous_id: "a_1"}}, c.admin)

      :ok = DSR.resolve(r.id)
      drain()
      Application.put_env(:ket, Ket.Compliance.DSR, conn: :nowhere, hooks: Hooks)
      assert {:error, _} = DeleteBatcher.flush(c.env.id)
      assert Repo.get!(Request, r.id).status == "processing"
      assert Enum.any?(DSR.tasks(r.id), &(&1.state == "queued" and &1.error != nil))

      Application.put_env(:ket, Ket.Compliance.DSR, conn: c.ch, hooks: Hooks)
      {:ok, _} = DeleteBatcher.flush(c.env.id)
      assert Repo.get!(Request, r.id).status == "logically_complete"
    end
  end

  describe "access" do
    test "an unreadable object fails the export; a missing one is skipped", c do
      sink = ExportSink.new(nil)
      ok = object(c, "ok")
      gone = Storage.key(c.scope, "attachments", "gone", nil)
      broken = Storage.key(c.scope, "attachments", "broken", nil)
      # a directory where the object should be: the read fails with something other than "missing"
      File.mkdir_p!(Path.join(c.tmp_dir, broken))

      assert {:ok, 1} = ExportSink.add_objects(sink, [ok, gone])

      assert {:error, %{code: :unavailable}} =
               ExportSink.add_objects(sink, [ok, broken])

      ExportSink.discard(sink)
    end

    test "exports every store's rows and objects into a zip", c do
      seed(c)
      app = seed_app(c)

      assert {:ok, out} =
               Ops.run("dsr.create", c.admin, %{
                 env_id: c.env.id,
                 type: "access",
                 subject: %{app_user_id: "u_1"}
               })

      assert out.subject == %{kind: "app_user_id", value: "u_1"}
      :ok = DSR.resolve(out.id)
      :ok = DSR.export(out.id)

      r = Repo.get!(Request, out.id)
      assert r.status == "complete" and is_binary(r.export_key)
      {:ok, zip} = Storage.get(r.export_key)
      {:ok, files} = :zip.unzip(zip, [:memory])
      files = Map.new(files, fn {name, data} -> {List.to_string(name), data} end)

      manifest = Jason.decode!(files["manifest.json"])
      assert manifest["stores"]["ch:events"] > 0
      assert manifest["stores"]["app:feedback"] == 1
      assert Map.has_key?(files, "README.html")

      events = files["ch_events.events.jsonl.zst"] |> :zstd.decompress() |> IO.iodata_to_binary()
      assert events =~ "u_1"
      refute events =~ "b_1"
      assert Map.has_key?(files, "objects/" <> String.replace(app.shot, "/", "_"))

      assert {:ok, %{url: "http" <> _}} =
               Ops.run("dsr.download", c.admin, %{env_id: c.env.id, id: out.id})

      :ok = DSR.expire_export(out.id)
      assert {:error, %{code: :not_found}} = DSR.download(c.env.id, out.id)
    end
  end

  describe "ops" do
    test "object requests suppress until canceled; validation; one open request per subject", c do
      assert {:error, %{code: :invalid_input}} =
               Ops.run("dsr.create", c.admin, %{
                 env_id: c.env.id,
                 type: "erase",
                 subject: %{app_user_id: "u_1", email: "x@y.z"}
               })

      assert {:error, %{code: :invalid_input}} =
               Ops.run("dsr.create", c.admin, %{
                 env_id: c.env.id,
                 type: "rectify",
                 subject: %{email: "x@y.z"},
                 rectify: %{set: %{"$email" => "n@y.z"}}
               })

      assert {:ok, obj} =
               Ops.run("dsr.create", c.admin, %{
                 env_id: c.env.id,
                 type: "object",
                 subject: %{app_user_id: "u_9"}
               })

      assert {:ok, %{id: same}} =
               Ops.run("dsr.create", c.admin, %{
                 env_id: c.env.id,
                 type: "object",
                 subject: %{app_user_id: "u_9"}
               })

      assert same == obj.id
      :ok = DSR.resolve(obj.id)

      assert {:ok, %{status: "complete"}} =
               Ops.run("dsr.get", c.admin, %{env_id: c.env.id, id: obj.id})

      assert Suppression.drop?(c.env.id, System.os_time(:millisecond) + 60_000, nil, "u_9")

      # the dsr_records retention purge keeps an active objection and its suppression
      assert DSR.purge({:env, c.env.id}, DateTime.add(DateTime.utc_now(), 3600)) == 0
      assert Suppression.drop?(c.env.id, System.os_time(:millisecond) + 60_000, nil, "u_9")

      assert {:ok, %{requests: [%{id: ^same}], next: nil}} =
               Ops.run("dsr.list", c.admin, %{env_id: c.env.id, type: "object"})

      # one person's requests (the user page's Privacy panel)
      assert {:ok, %{requests: [%{id: ^same}]}} =
               Ops.run("dsr.list", c.admin, %{
                 env_id: c.env.id,
                 app_user_id: "u_9",
                 type: "object"
               })

      assert {:ok, %{requests: []}} =
               Ops.run("dsr.list", c.admin, %{env_id: c.env.id, app_user_id: "u_nobody"})

      # dsr:read without pii:read: the app_user_id filter would be an existence oracle
      sk = %Actor{
        kind: :api_key,
        key_kind: :sk,
        id: "key_x",
        org_id: c.org.id,
        scopes: ["dsr:read"]
      }

      assert {:error, %{code: :forbidden}} =
               Ops.run("dsr.list", sk, %{env_id: c.env.id, app_user_id: "u_9"})

      assert {:ok, %{requests: [_ | _]}} = Ops.run("dsr.list", sk, %{env_id: c.env.id})

      # withdrawing an objection resumes processing: agents need a human
      assert {:ok, %{confirm: :always}} = Ops.fetch("dsr.cancel")

      assert {:ok, %{status: "canceled"}} =
               Ops.run("dsr.cancel", c.admin, %{env_id: c.env.id, id: obj.id})

      refute Suppression.drop?(c.env.id, System.os_time(:millisecond), nil, "u_9")

      # only access requests have an export
      assert {:error, %{code: :not_found}} =
               Ops.run("dsr.download", c.admin, %{env_id: c.env.id, id: obj.id})
    end

    test "reapply re-runs erasures filed after a backup", c do
      seed(c)
      r = erase(c)

      assert {:ok, %{requests: 1}} =
               Ops.run("compliance.reapply_erasures", c.admin, %{
                 env_id: c.env.id,
                 since: DateTime.add(r.requested_at, -60)
               })

      assert Repo.get!(Request, r.id).status == "received"
      :ok = DSR.resolve(r.id)
      drain()
      {:ok, _} = DeleteBatcher.flush(c.env.id)
      assert Repo.get!(Request, r.id).status == "logically_complete"
    end
  end
end
