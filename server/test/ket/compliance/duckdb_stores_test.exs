defmodule Ket.Compliance.DuckDBStoresTest do
  # #195 (11 §4.4) on DuckDB (a temp file per test, the real migrations): the DSR store registry erases a subject
  # from every subject table and the physical purge rewrites them; retention deletes; squash and unmerge; batch
  # exports to file and object-store sinks (uploads checked by a fake that recomputes the signatures).
  use Ket.RepoCase, async: false

  import Ket.DuckDBFixture, only: [q: 2]

  alias Ket.Compliance.{DSR, ExportSink, ObjectRefs, Retention, Subject}
  alias Ket.Compliance.DSR.{CH, Registry}
  alias Ket.Compliance.Retention.Stores, as: RetentionStores
  alias Ket.Pipelines.{Destination, Export, Sign}
  alias Ket.{Storage, Tenancy}
  alias Ket.Users.Jobs.Squash
  alias Ket.Users.Unmerge

  @moduletag :tmp_dir
  @moduletag :capture_log

  @key_cols %{
    "object_refs" => "key",
    "ai_bodies" => "request_ref",
    "script_invocations" => "ctx_ref",
    "crash_occurrences" => "dump_key"
  }
  @day 86_400

  defmodule Fake do
    @moduledoc false
    @behaviour Plug
    import Plug.Conn

    def init(o), do: o

    def call(conn, _) do
      {:ok, body, conn} = read_body(conn, length: 50_000_000)

      req = %{
        method: conn.method,
        path: conn.request_path,
        headers: Map.new(conn.req_headers),
        body: body
      }

      Agent.update(:duck_fake, &(&1 ++ [req]))
      send_resp(conn, 201, "")
    end
  end

  setup %{tmp_dir: dir} do
    %{duck: duck, duck_path: duck_path} = Ket.DuckDBFixture.start()
    Ket.DuckDBFixture.use_duckdb()

    envs = [
      {Ket.Compliance.DSR, [conn: duck]},
      {Ket.Compliance.Retention, [conn: duck]},
      {Ket.Users, [ch: duck, database: "ket"]},
      {Ket.Storage, [root: Path.join(dir, "objects")]},
      {Ket.Pipelines, [file_root: Path.join(dir, "user_files"), allow_hosts: ["127.0.0.1"]]}
    ]

    for {m, v} <- envs do
      previous = Application.get_env(:ket, m)
      Application.put_env(:ket, m, v)

      on_exit(fn ->
        if previous,
          do: Application.put_env(:ket, m, previous),
          else: Application.delete_env(:ket, m)
      end)
    end

    {:ok, org} = Tenancy.create_org(%{slug: "acme", name: "Acme"})
    {:ok, prj} = Tenancy.create_project(%{org_id: org.id, slug: "app", name: "App"})

    [env, other] =
      for s <- ~w(prod dev) do
        {:ok, e} =
          Tenancy.create_environment(%{project_id: prj.id, slug: s, name: s, kind: :custom})

        e
      end

    %{
      duck: duck,
      duck_path: duck_path,
      dir: dir,
      env: env,
      other: other,
      scope: %{org_id: org.id, project_id: prj.id, env_id: env.id},
      u: Ket.ID.derive_user(env.id, :app_user, "u_1"),
      a: Ket.ID.derive_user(env.id, :anonymous, "a_1")
    }
  end

  defp uuid("env_" <> _ = id), do: id |> Ket.ID.decode("env") |> elem(1) |> Ecto.UUID.cast!()
  defp uuid("usr_" <> _ = id), do: id |> Ket.ID.decode("usr") |> elem(1) |> Ecto.UUID.cast!()

  defp lit(s), do: "'" <> String.replace(s, "'", "''") <> "'"
  defp count(c, sql), do: c.duck |> q(sql) |> hd() |> hd()

  defp env_rows(c, t),
    do: count(c, "SELECT count(*) FROM #{t} WHERE env_id = '#{uuid(c.env.id)}'")

  # ---- DSR -----------------------------------------------------------------------------------------------------

  defp subject_tables, do: for({t, {:subject, _}} <- CH.headers(), do: t) |> Enum.sort()

  # one row of `table`: the ids where the table has subject columns, distinct random keys elsewhere (keyed tables
  # must not collapse the rows), defaults for the rest
  defp insert_row(c, table, ids) do
    subject = CH.columns(table)

    pairs =
      for [name, type | _] <- q(c.duck, "DESCRIBE #{table}"),
          v = value(table, name, type, name in subject, ids, c),
          v != nil,
          do: {~s("#{name}"), v}

    q(
      c.duck,
      "INSERT INTO #{table} (#{Enum.map_join(pairs, ", ", &elem(&1, 0))}) " <>
        "SELECT #{Enum.map_join(pairs, ", ", &elem(&1, 1))}"
    )
  end

  defp value(_t, name, _type, true, ids, _c) when name in ~w(user_id from_user_id to_user_id),
    do: "CAST('#{uuid(ids.user)}' AS UUID)"

  defp value(_t, "app_user_id", _type, true, ids, _c), do: lit(ids.app)
  defp value(_t, "anonymous_id", _type, true, ids, _c), do: lit(ids.anon)

  defp value(_t, name, _type, true, ids, _c) when name in ~w(distinct_id from_distinct_id),
    do: lit(ids.distinct)

  defp value(_t, "env_id", _type, _s, _ids, c), do: "CAST('#{uuid(c.env.id)}' AS UUID)"
  defp value(_t, "device_id", _type, _s, ids, _c), do: "CAST('#{ids.device}' AS UUID)"
  defp value(_t, "retention_days", _type, _s, _ids, _c), do: "30"

  defp value(table, name, type, _s, ids, _c) do
    cond do
      @key_cols[table] == name -> lit(ids.key)
      String.ends_with?(name, "__k") -> nil
      type == "UUID" -> "uuid()"
      type == "VARCHAR" -> "CAST(uuid() AS VARCHAR)"
      String.starts_with?(type, "TIMESTAMP") -> "CAST(now() AS TIMESTAMP)"
      type == "DATE" -> "current_date"
      true -> nil
    end
  end

  defp object(c, name) do
    key = Storage.key(c.scope, "attachments", name, nil)
    {:ok, _} = Storage.put(key, "data of #{name}")
    key
  end

  defp seed(c) do
    device = Ecto.UUID.generate()
    bystander = Ket.ID.derive_user(c.env.id, :app_user, "b_1")

    for t <- subject_tables(), into: %{} do
      [k1, k2, kb] = keys = Enum.map(~w(1 2 b), &key(c, t, &1))
      ids = %{app: "u_1", anon: "a_1", device: device}
      insert_row(c, t, Map.merge(ids, %{user: c.u, distinct: "u_1", key: k1}))
      insert_row(c, t, Map.merge(ids, %{user: c.a, distinct: "a_1", key: k2}))

      insert_row(c, t, %{
        user: bystander,
        app: "b_1",
        anon: "ab_1",
        distinct: "b_1",
        device: Ecto.UUID.generate(),
        key: kb
      })

      {t, keys}
    end
    |> Map.put(:device, device)
  end

  defp key(c, table, n), do: if(@key_cols[table], do: object(c, "#{table}-#{n}"), else: "")

  defp batched, do: for(s <- Registry.all(), s.mode() == :batched, do: s)

  test "the store registry erases the subject from every subject table; the physical purge rewrites them",
       c do
    seeded = seed(c)

    # the subject's crash also names two attachment objects in its JSON payload (`:crash_keys`)
    [dump | _] = seeded["crash_occurrences"]
    attachments = for n <- 1..2, do: object(c, "crash-att-#{n}")
    payload = Jason.encode!(%{attachments: Enum.map(attachments, &%{key: &1, name: "a, \"b\""})})

    q(
      c.duck,
      # payload is a compressed-String BLOB column: encode/1 keeps the JSON's backslashes literal
      "UPDATE crash_occurrences SET payload = encode(#{lit(payload)}) WHERE dump_key = #{lit(dump)}"
    )

    # script log lines go with the subject's invocations (by inv_id)
    q(c.duck, """
    INSERT INTO script_logs (env_id, ts, inv_id, message) SELECT env_id, ts, inv_id, 'line' FROM script_invocations
    """)

    set = %Subject{
      env_id: c.env.id,
      user_ids: Enum.sort([c.u, c.a]),
      app_user_ids: ["u_1"],
      anonymous_ids: ["a_1"],
      device_ids: [seeded.device]
    }

    before = Map.new(subject_tables(), &{&1, elem(CH.count([&1], set), 1)})

    assert Enum.filter(before, fn {_, n} -> n == 0 end) == [],
           "every subject table holds the subject"

    consent = env_rows(c, "consent_records")

    # an access export first: every store writes the subject's rows (aggregate keys left out)
    sink = ExportSink.new()

    for s <- batched() do
      assert {:ok, _} = s.export(set, sink)
    end

    lines = &(sink.dir |> Path.join(&1) |> File.read!() |> String.split("\n", trim: true))
    events = lines.("ch_events.events.jsonl")
    assert length(events) == 2
    assert Enum.all?(events, &(Jason.decode!(&1)["app_user_id"] == "u_1"))
    [user | _] = lines.("ch_users.users.jsonl")
    refute user =~ "__k"
    ExportSink.discard(sink)

    for s <- batched() do
      assert {:ok, _} = s.erase([set], []), inspect(s)
    end

    after_erase = Map.new(subject_tables(), &{&1, elem(CH.count([&1], set), 1)})
    assert Enum.filter(after_erase, fn {_, n} -> n > 0 end) == []
    # consent proof is pseudonymized, not deleted (OD-22)
    assert env_rows(c, "consent_records") == consent
    assert Enum.filter(subject_tables(), &(env_rows(c, &1) == 0)) == [], "bystander rows stay"
    assert env_rows(c, "script_logs") == 1

    for {t, [k1, k2, kb]} <- Map.delete(seeded, :device), k1 != "" do
      assert {:error, _} = Storage.get(k1), t
      assert {:error, _} = Storage.get(k2), t
      assert {:ok, _} = Storage.get(kb), t
    end

    for k <- attachments, do: assert({:error, _} = Storage.get(k))

    # the DSR writes marked their tables (the pseudonymized consent ledger too); the purge rebuilds the file and
    # clears the marks, and no erased id is left in its bytes
    marked = c.duck |> q("SELECT table_name FROM ket_purge_pending") |> List.flatten()
    assert "events" in marked and "users" in marked and "consent_records" in marked
    assert {:ok, n} = DSR.physical_purge([])
    assert n >= length(marked)
    assert q(c.duck, "SELECT count(*) FROM ket_purge_pending") == [[0]]
    refute c.duck_path |> File.read!() |> String.contains?(["u_1", "a_1"])
    assert Enum.filter(subject_tables(), &(env_rows(c, &1) == 0)) == []
    assert Map.new(subject_tables(), &{&1, elem(CH.count([&1], set), 1)}) == after_erase
  end

  test "DSR requests wait for the identity port; retry tokens only where they are kept (not ClickHouse)",
       c do
    assert {:error, %Ket.Error{code: :unsupported_feature}} =
             DSR.create(c.env, %{type: "erase", subject: %{app_user_id: "u_1"}}, %Ket.Actor{
               kind: :system
             })

    assert String.starts_with?(Ket.Analytics.content_token("events", "rows"), "#{node()}:events:")

    boot = Application.get_env(:ket, :boot, [])
    Application.put_env(:ket, :boot, Keyword.put(boot, :analytics_db, :clickhouse))
    assert Ket.Analytics.content_token("events", "rows") == nil
  end

  # ---- retention -----------------------------------------------------------------------------------------------

  defp ago(days), do: System.os_time(:second) - days * @day

  defp event(c, env, age_days, retention \\ 365) do
    q(c.duck, """
    INSERT INTO events (env_id, ts, event, uuid, distinct_id, user_id, session_id, retention_days, received_at)
    VALUES ('#{uuid(env.id)}', make_timestamp(#{ago(age_days)}::BIGINT * 1000000), 'e', uuid(), 'd', uuid(), uuid(),
      #{retention}, CAST(now() AS TIMESTAMP))
    """)
  end

  defp user(c, env, age_days, retention) do
    q(c.duck, """
    INSERT INTO users (env_id, user_id, first_seen, last_seen, retention_days)
    VALUES ('#{uuid(env.id)}', uuid(), make_timestamp(#{ago(age_days)}::BIGINT * 1000000),
      make_timestamp(#{ago(age_days)}::BIGINT * 1000000), #{retention})
    """)
  end

  defp ref(c, env, kind, age_days, retention) do
    key = object(c, "#{kind}-#{age_days}-#{retention}")

    :ok =
      ObjectRefs.insert(
        [
          %{
            env_id: env.id,
            kind: kind,
            ts: DateTime.from_unix!(ago(age_days)),
            key: key,
            retention_days: retention
          }
        ],
        []
      )

    key
  end

  test "a shortened policy deletes older rows of the env; rollup sweeps; expired objects go", c do
    for {env, age} <- [{c.env, 40}, {c.env, 10}, {c.other, 40}], do: event(c, env, age)

    for {env, age, r} <- [{c.env, 40, 365}, {c.env, 10, 365}, {c.env, 10, 5}, {c.env, 10, 0}],
        do: user(c, env, age, r)

    {:ok, _, _} = Retention.put(c.env, "events", 30)
    assert {:ok, %{tables: 4}} = RetentionStores.apply_policy(c.env.id, "events")
    assert env_rows(c, "events") == 1
    assert count(c, "SELECT count(*) FROM events") == 2

    # the 40-day user went with the policy; the sweep takes the one past its own 5 days, never retention 0
    assert env_rows(c, "users") == 3
    assert :ok = RetentionStores.sweep_rollups()
    assert env_rows(c, "users") == 2

    old = ref(c, c.env, "attachments", 3, 1)
    fresh = ref(c, c.env, "attachments", 0, 30)
    assert {:ok, 1} = ObjectRefs.purge_expired()
    assert {:error, _} = Storage.get(old)
    assert {:ok, _} = Storage.get(fresh)

    kept = ref(c, c.env, "attachments", 0, 30)
    gone = ref(c, c.env, "attachments", 5, 30)
    {:ok, _, _} = Retention.put(c.env, "attachments", 2)

    # the expired ref above is older than the cutoff too (its object already gone: deletes are idempotent)
    assert {:ok, %{objects: 2}} = RetentionStores.apply_policy(c.env.id, "attachments")
    assert {:error, _} = Storage.get(gone)
    assert {:ok, _} = Storage.get(kept)
    assert count(c, "SELECT count(*) FROM object_refs WHERE key = #{lit(gone)}") == 0
  end

  # ---- squash / unmerge ----------------------------------------------------------------------------------------

  defp users_of(c),
    do:
      c.duck
      |> q("SELECT DISTINCT CAST(user_id AS VARCHAR) FROM events ORDER BY 1")
      |> List.flatten()

  test "the squash rewrites merged ids in place; unmerge splits them again; both are idempotent",
       c do
    {e, a, u} = {uuid(c.env.id), uuid(c.a), uuid(c.u)}

    q(c.duck, """
    INSERT INTO events (env_id, ts, event, uuid, distinct_id, user_id, anonymous_id, app_user_id, retention_days,
      received_at)
    SELECT '#{e}', TIMESTAMP '2026-08-01' + to_days(CAST(i AS INTEGER)), 'view', uuid(),
      CASE WHEN i < 3 THEN 'a_1' ELSE 'u_1' END, CASE WHEN i < 3 THEN '#{a}' ELSE '#{u}' END, 'a_1',
      CASE WHEN i < 3 THEN '' ELSE 'u_1' END, 365, CAST(now() AS TIMESTAMP)
    FROM range(5) AS t(i)
    """)

    q(c.duck, """
    INSERT INTO user_id_overrides (env_id, from_user_id, to_user_id, from_distinct_id, reason, version, created_at)
    VALUES ('#{e}', '#{a}', '#{u}', 'a_1', 'identify', 1, CAST(now() AS TIMESTAMP) - INTERVAL 2 HOUR)
    """)

    q(c.duck, """
    INSERT INTO user_properties (env_id, user_id, key, value, value_type, version, ts)
    VALUES ('#{e}', '#{a}', 'plan', '"pro"', 'string', 5, CAST(now() AS TIMESTAMP))
    """)

    assert {:ok, %{statements: 1, partitions: ["202608"], overrides: 1}} = Squash.run()
    assert users_of(c) == [u]

    assert q(c.duck, "SELECT CAST(user_id AS VARCHAR), version FROM user_properties") == [[u, 5]]
    assert q(c.duck, "SELECT squashed, version FROM user_id_overrides") == [[1, 2]]
    assert {:ok, %{statements: 0, overrides: 0}} = Squash.run()

    assert {:ok, %{events_restored: true}} = Unmerge.unmerge(c.env.id, c.a)
    assert users_of(c) == Enum.sort([a, u])
    assert q(c.duck, "SELECT is_deleted FROM user_id_overrides") == [[1]]

    # retry-safe, and the squash leaves an unmerged id alone
    assert {:ok, _} = Unmerge.unmerge(c.env.id, c.a)
    assert {:ok, %{statements: 0}} = Squash.run()
    assert users_of(c) == Enum.sort([a, u])
  end

  # ---- exports ---------------------------------------------------------------------------------------------------

  @window ~U[2026-03-01 10:00:00.000000Z]

  defp dest(c, attrs) do
    struct(
      %Destination{
        id: "whk_test",
        env_id: c.env.id,
        kind: :file,
        url: "out",
        format: :jsonl,
        compression: :none,
        interval: :hour
      },
      attrs
    )
  end

  defp run, do: %{id: "exr_test", window_start: @window, window_end: DateTime.add(@window, 3600)}

  defp ctx(c),
    do: %{conn: c.duck, database: "ket", canon_fn: "ket_canon", env: uuid(c.env.id), cluster: nil}

  defp received(c, minutes, event) do
    at = DateTime.to_unix(DateTime.add(@window, minutes * 60))

    q(c.duck, """
    INSERT INTO events (env_id, ts, event, uuid, distinct_id, user_id, retention_days, received_at)
    VALUES ('#{uuid(c.env.id)}', make_timestamp(#{at}::BIGINT * 1000000), #{lit(event)}, uuid(), 'd', uuid(), 365,
      make_timestamp(#{at}::BIGINT * 1000000))
    """)
  end

  test "every table's export runs; a window goes to a file sink as JSON lines with its manifest",
       c do
    for {m, e} <- [{5, "a"}, {10, "b"}, {70, "a"}], do: received(c, m, e)

    for t <- Export.tables() do
      assert {:ok, %{table: ^t}} = Export.table(t, dest(c, format: :csv), run(), ctx(c)), t
    end

    filters = %{"events" => [%{"column" => "event", "op" => "in", "value" => ["a"]}]}
    d = dest(c, filters: filters, columns: %{"events" => ~w(event user_id properties)})
    assert {:ok, manifest} = Export.table("events", d, run(), ctx(c))
    assert manifest.rows == 1
    assert Enum.map(manifest.columns, & &1.name) == ~w(event user_id properties)

    dir = Path.join([c.dir, "user_files", "out", Export.dir(d, "events", run())])

    [line] =
      dir |> Path.join("exr_test-0.jsonl") |> File.read!() |> String.split("\n", trim: true)

    assert %{"event" => "a", "user_id" => <<_::binary-36>>} = Jason.decode!(line)

    assert %{"rows" => 1, "files" => ["exr_test-0.jsonl"]} =
             dir |> Path.join("_manifest.json") |> File.read!() |> Jason.decode!()

    # Parquet with compression, read back by DuckDB itself
    assert {:ok, %{rows: 2}} =
             Export.table("events", dest(c, format: :parquet, compression: :zstd), run(), ctx(c))

    file = Path.join(dir, "exr_test-0.parquet")
    assert count(c, "SELECT count(*) FROM read_parquet(#{lit(file)})") == 2
    # each COPY wrote a temp name and renamed it: no partial file stays
    refute dir |> File.ls!() |> Enum.any?(&String.contains?(&1, ".part"))
  end

  defp amz_time(
         <<y::binary-4, m::binary-2, d::binary-2, "T", h::binary-2, mi::binary-2, s::binary-2,
           "Z">>
       ) do
    {:ok, at, _} = DateTime.from_iso8601("#{y}-#{m}-#{d}T#{h}:#{mi}:#{s}Z")
    at
  end

  @months ~w(Jan Feb Mar Apr May Jun Jul Aug Sep Oct Nov Dec)

  # RFC 1123 (`Wed, 25 Nov 2026 10:00:00 GMT`)
  defp http_time(s) do
    [_, d, mon, y, t, "GMT"] = String.split(s)

    m =
      @months
      |> Enum.find_index(&(&1 == mon))
      |> Kernel.+(1)
      |> Integer.to_string()
      |> String.pad_leading(2, "0")

    {:ok, at, _} = DateTime.from_iso8601("#{y}-#{m}-#{d}T#{t}Z")
    at
  end

  test "object-store and http sinks get the file uploaded by Ket, signed", c do
    start_supervised!(%{
      id: :duck_fake,
      start: {Agent, :start_link, [fn -> [] end, [name: :duck_fake]]}
    })

    bandit = start_supervised!({Bandit, plug: Fake, port: 0, ip: :loopback, startup_log: false})
    {:ok, {_, port}} = ThousandIsland.listener_info(bandit)
    received(c, 5, "a")

    s3 =
      dest(c,
        kind: :s3,
        url: "http://127.0.0.1:#{port}/bucket/pre",
        access_key_id: "AKID",
        secret_access_key: "secret",
        region: "us-east-1"
      )

    assert {:ok, %{rows: 1}} = Export.table("events", s3, run(), ctx(c))
    [data, manifest] = Agent.get(:duck_fake, & &1)
    assert data.method == "PUT" and manifest.method == "PUT"
    assert data.path == "/bucket/pre/" <> Export.dir(s3, "events", run()) <> "/exr_test-0.jsonl"
    assert String.ends_with?(manifest.path, "/_manifest.json")
    assert %{"app_user_id" => ""} = Jason.decode!(data.body)

    # the fake recomputes the SigV4 signature over the body it got
    for r <- [data, manifest] do
      at = amz_time(r.headers["x-amz-date"])
      url = "http://127.0.0.1:#{port}" <> r.path
      creds = %{key: "AKID", secret: "secret", region: "us-east-1"}
      expected = Map.new(Sign.sigv4("PUT", url, creds, body: r.body, now: at))
      assert r.headers["authorization"] == expected["authorization"]

      assert r.headers["x-amz-content-sha256"] ==
               Base.encode16(:crypto.hash(:sha256, r.body), case: :lower)
    end

    Agent.update(:duck_fake, fn _ -> [] end)
    key = Base.encode64("k3y")

    azure =
      dest(c,
        kind: :azure,
        url: "http://127.0.0.1:#{port}/container/pre",
        access_key_id: "acct",
        secret_access_key: key
      )

    assert {:ok, _} = Export.table("events", azure, run(), ctx(c))
    [blob, _manifest] = Agent.get(:duck_fake, & &1)
    assert blob.headers["x-ms-blob-type"] == "BlockBlob"
    assert blob.headers["content-length"] == Integer.to_string(byte_size(blob.body))
    creds = %{account: "acct", key: key}

    opts = [
      body: blob.body,
      headers: [{"x-ms-blob-type", "BlockBlob"}],
      now: http_time(blob.headers["x-ms-date"])
    ]

    expected = Map.new(Sign.azure("PUT", "http://127.0.0.1:#{port}" <> blob.path, creds, opts))
    assert blob.headers["authorization"] == expected["authorization"]

    Agent.update(:duck_fake, fn _ -> [] end)

    http =
      dest(c,
        kind: :http,
        url: "http://127.0.0.1:#{port}/hook",
        access_key_id: "u",
        secret_access_key: "p"
      )

    assert {:ok, _} = Export.table("events", http, run(), ctx(c))
    # http gets the data file only, with Basic credentials
    assert [%{method: "POST", path: "/hook", headers: %{"authorization" => "Basic " <> b}}] =
             Agent.get(:duck_fake, & &1)

    assert Base.decode64!(b) == "u:p"

    # the probe is uploaded by Ket too
    Agent.update(:duck_fake, fn _ -> [] end)
    assert %{ok: true} = Export.probe(s3, ctx(c))
    assert [%{method: "PUT"}, %{method: "DELETE"}] = Agent.get(:duck_fake, & &1)

    # a file above the upload cap fails the run, nothing is sent
    Application.put_env(
      :ket,
      Ket.Pipelines,
      Application.get_env(:ket, Ket.Pipelines) ++ [max_upload_bytes: 10]
    )

    Agent.update(:duck_fake, fn _ -> [] end)
    assert {:error, msg} = Export.table("events", s3, run(), ctx(c))
    assert inspect(msg) =~ "upload limit"
    assert Agent.get(:duck_fake, & &1) == []
  end
end
