defmodule Ket.Compliance.DorisStoresTest do
  # #198 (11 §4.4, §7.4) on Doris against `Ket.Test.FakeMySQL` (R-25: no Doris container): DSR erase,
  # pseudonymize, export and object keys; retention sweeps and the Janitor; squash and unmerge with the canonical
  # map kept in step; batch exports paged through Ket (file sinks, gzip/zstd) and Parquet `INTO OUTFILE` to S3.
  # Every statement the stores send is compared with `test/support/golden/doris/stores/<case>.sql`
  # (`KET_GOLDEN_UPDATE=1` rewrites them); the key-paged delete is unit-tested on `Ket.Analytics.Doris.Delete`.
  use ExUnit.Case, async: false

  alias Ket.Analytics.Doris.Delete
  alias Ket.Analytics.{Janitor, Schema}
  alias Ket.Compliance.DSR.CH
  alias Ket.Compliance.{ExportSink, ObjectRefs, Subject}
  alias Ket.Compliance.Retention.Stores, as: RetentionStores
  alias Ket.Pipelines.{Destination, Export}
  alias Ket.Pipelines.Export.Local
  alias Ket.Test.{FakeMySQL, Golden}
  alias Ket.Users.Jobs.Squash
  alias Ket.Users.Unmerge

  @moduletag :tmp_dir
  @moduletag :capture_log

  @env Ket.ID.encode("env", <<1::128>>)
  @env_uuid "00000000-0000-0000-0000-000000000001"
  @now 1_790_000_000
  @window ~U[2026-03-01 10:00:00.000000Z]

  defmodule Fake do
    @moduledoc false
    @behaviour Plug
    import Plug.Conn

    def init(o), do: o

    def call(conn, _) do
      {:ok, body, conn} = read_body(conn, length: 50_000_000)

      Agent.update(
        :doris_fake,
        &(&1 ++ [%{method: conn.method, path: conn.request_path, body: body}])
      )

      send_resp(conn, 200, "")
    end
  end

  setup %{tmp_dir: dir} do
    {:ok, st} = Agent.start_link(fn -> MapSet.new() end)
    fe = FakeMySQL.start(handler: fn sql, _ -> answer(st, sql) end)
    on_exit(fn -> FakeMySQL.stop(fe) end)

    mysql =
      start_supervised!(
        {MyXQL,
         hostname: "127.0.0.1", port: fe.port, username: "app", password: "pw", pool_size: 1}
      )

    http = %{url: "http://127.0.0.1:1", user: "app", password: "pw", database: "ket", finch: nil}
    conn = %{sql: mysql, http: http}

    envs = [
      {:boot, Keyword.put(Application.get_env(:ket, :boot, []), :analytics_db, :doris)},
      {Ket.Compliance.DSR, [conn: conn]},
      {Ket.Compliance.Retention, [conn: conn]},
      {Ket.Users, [ch: conn, database: "ket"]},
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

    %{fe: fe, conn: conn, dir: dir, st: st}
  end

  # ---- the fake FE: canned answers by statement shape ----------------------------------------------------------

  defp answer(st, sql) do
    cond do
      m = Regex.run(~r/\ADESCRIBE (?:ket\.)?(\w+)/, sql) ->
        cols = Schema.columns(List.last(m))

        {:rows, ~w(Field Type Null Key Default Extra),
         for(c <- cols, do: [c, "STRING", "YES", "false", nil, ""])}

      m = Regex.run(~r/\ASELECT DISTINCT (`.+?`) FROM \S+ WHERE .* LIMIT 10000\z/s, sql) ->
        cols = for [_, c] <- Regex.scan(~r/`(\w+)`/, hd(tl(m))), do: c
        once(st, sql, {:rows, cols, [Enum.map(cols, &"v_#{&1}")]}, {:rows, cols, []})

      sql =~ ~r/\ASELECT count\(\*\) FROM/ and MapSet.member?(Agent.get(st, & &1), :zero_counts) ->
        {:rows, ["count(*)"], [[0]]}

      hit = Enum.find(canned(), fn {pattern, _} -> sql =~ pattern end) ->
        elem(hit, 1)

      true ->
        {:ok, 0, 0}
    end
  end

  @ms DateTime.to_unix(@window, :millisecond)
  @export_cols ~w(env_id event uuid received_at user_id)

  # {statement pattern, answer}, first match wins
  defp canned,
    do: [
      {~r/\ASELECT count\(\*\) FROM/, {:rows, ["count(*)"], [[1]]}},
      {"json_object(", {:rows, ["j"], [[~s({"a":1})]]}},
      {~r/\ASELECT DISTINCT k FROM/, {:rows, ["k"], [["obj/k1"]]}},
      {"year(e.ts) * 100 + month(e.ts)", {:rows, ["m"], [[202_608]]}},
      {"WHERE is_deleted = 1 AND created_at >=",
       {:rows, ~w(e f d), [[@env_uuid, uuid(anon()), "a_1"]]}},
      {"INTO OUTFILE",
       {:rows, ~w(FileNumber TotalRows FileSize URL),
        [[1, 2, 100, "s3://bucket/pre/x/exr_test-0_q1_"]]}},
      {"count(*), milliseconds_diff", {:rows, ~w(n min max), [[2, @ms + 1, @ms + 2]]}},
      {"AS ket_d LIMIT 0", {:rows, @export_cols, []}},
      {"OFFSET 0",
       {:rows, @export_cols,
        [
          [@env_uuid, "a", "u1", ~N[2026-03-01 10:05:00.000], "x"],
          [@env_uuid, "b,c", "u2", ~N[2026-03-01 10:06:00.000], nil]
        ]}}
    ]

  # the first answer once per statement (a paged delete's page), then the second
  defp once(st, sql, first, later) do
    Agent.get_and_update(st, fn seen ->
      if MapSet.member?(seen, sql), do: {later, seen}, else: {first, MapSet.put(seen, sql)}
    end)
  end

  defp anon, do: Ket.ID.derive_user(@env, :anonymous, "a_1")
  defp app, do: Ket.ID.derive_user(@env, :app_user, "u_1")

  defp uuid("usr_" <> _ = id), do: id |> Ket.ID.decode("usr") |> elem(1) |> Ecto.UUID.cast!()

  defp queries(fake), do: for({:query, sql, _} <- FakeMySQL.statements(fake), do: sql)

  # the statements since `from` (a count of earlier ones), checked against the golden file `name` with the
  # run-dependent text (`fixes`: {text, placeholder}) replaced
  defp golden!(fake, name, from \\ 0, fixes \\ []) do
    sqls = fake |> queries() |> Enum.drop(from)
    text = Enum.join(sqls, ";\n\n") <> ";\n"
    text = Enum.reduce(fixes, text, fn {a, b}, t -> String.replace(t, a, b) end)
    Golden.text!("doris", "stores", name <> ".sql", text)
    sqls
  end

  defp subject,
    do: %Subject{
      env_id: @env,
      user_ids: Enum.sort([app(), anon()]),
      app_user_ids: ["u_1"],
      anonymous_ids: ["a_1"],
      device_ids: ["00000000-0000-0000-0000-0000000000d1"]
    }

  # ---- Ket.Analytics.Doris.Delete ------------------------------------------------------------------------------

  describe "key-paged deletes" do
    defp recording(answers) do
      {:ok, log} = Agent.start_link(fn -> {[], answers} end)

      q = fn sql -> Agent.get_and_update(log, &step(sql, &1)) end

      {q, fn -> log |> Agent.get(&elem(&1, 0)) |> Enum.reverse() end}
    end

    # a SELECT takes the next page; every statement is logged
    defp step("SELECT" <> _ = sql, {seen, [a | more]}), do: {{:ok, a}, {[sql | seen], more}}
    defp step(sql, {seen, rest}), do: {{:ok, %{rows: []}}, {[sql | seen], rest}}

    test "Unique tables take any predicate in one statement" do
      {q, log} = recording([])
      assert :ok = Delete.run("ket.events", "env_id = 'e' AND (a = 1 OR b = 2)", [], q)
      assert log.() == ["DELETE FROM ket.events WHERE env_id = 'e' AND (a = 1 OR b = 2)"]
    end

    test "a plain conjunction on an Aggregate key is one DELETE; IN lists and unix times become literals" do
      {q, log} = recording([])

      pred = "env_id = 'e' AND (array_contains(['u1', 'u2'], user_id))"
      assert :ok = Delete.run("users", pred, [], q)
      assert :ok = Delete.run("heatmap_points", "env_id = 'e' AND ts < from_second(0)", [], q)
      assert :ok = Delete.run("users", "env_id = 'e' AND array_contains([], user_id)", [], q)

      assert log.() == [
               "DELETE FROM users WHERE `env_id` = 'e' AND `user_id` IN ('u1', 'u2')",
               "DELETE FROM heatmap_points WHERE `env_id` = 'e' AND `ts` < '1970-01-01 00:00:00'"
             ]
    end

    test "other predicates page the key: one DELETE per key prefix until a page is short" do
      page = %{rows: [["e", "s1"], ["e", "s2"], ["f", nil]]}
      {q, log} = recording([page, %{rows: [["e", "s3"]]}])

      assert :ok =
               Delete.run("sessions", "env_id = 'e' AND end_ts < from_second(0)", [page: 3], q)

      assert log.() == [
               "SELECT DISTINCT `env_id`, `session_id` FROM sessions WHERE env_id = 'e' AND end_ts < from_second(0) LIMIT 3",
               "DELETE FROM sessions WHERE `env_id` = 'e' AND `session_id` IN ('s1', 's2')",
               "DELETE FROM sessions WHERE `env_id` = 'f' AND `session_id` IS NULL",
               "SELECT DISTINCT `env_id`, `session_id` FROM sessions WHERE env_id = 'e' AND end_ts < from_second(0) LIMIT 3",
               "DELETE FROM sessions WHERE `env_id` = 'e' AND `session_id` IN ('s3')"
             ]
    end

    test "a Duplicate row's identity is its key and the columns the predicate names; partition TTLs are Doris's" do
      {q, log} = recording([%{rows: [["e", "u1", "x", ~N[2026-01-01 00:00:00.000]]]}])
      pred = "env_id = 'e' AND (array_contains(['u1'], user_id) OR session_id = 'x')"
      assert :ok = Delete.run("heatmap_points", pred, [], q)
      assert :ok = Delete.run("script_logs", "cast(ts AS DATETIME(3)) < now()", [ttl: true], q)

      assert [select, delete] = log.()

      assert select =~
               "SELECT DISTINCT `env_id`, `user_id`, `session_id`, `ts` FROM heatmap_points"

      assert delete ==
               "DELETE FROM heatmap_points WHERE `env_id` = 'e' AND `user_id` = 'u1' AND `session_id` = 'x' " <>
                 "AND `ts` IN ('2026-01-01 00:00:00.000')"
    end

    test "a full key page that comes back unchanged stops with an error" do
      page = %{rows: [["e", "s1"], ["e", "s2"]]}
      {q, log} = recording([page, %{rows: Enum.reverse(page.rows)}])

      assert {:error, %Ket.Analytics.Error{message: m}} =
               Delete.run("sessions", "env_id = 'e' AND end_ts < from_second(0)", [page: 2], q)

      assert m =~ "no progress"
      assert [_select, _delete, _select_again] = log.()
    end

    test "simple/2 refuses what a Doris DELETE cannot take" do
      assert :error = Delete.simple("a = 1 OR b = 2", :any)
      assert :error = Delete.simple("x IN (SELECT 1)", :any)
      assert :error = Delete.simple("last_seen < from_second(1)", ["env_id"])

      assert {:ok, "`a` = 'x AND y' AND `b` IS NOT NULL"} =
               Delete.simple("(a = 'x AND y') AND b IS NOT NULL", :any)

      assert Delete.table("users") == {:aggregate, ["env_id", "user_id"], false}
      assert {:duplicate, _, true} = Delete.table("script_logs")
    end
  end

  # ---- DSR -------------------------------------------------------------------------------------------------------

  test "DSR erase, pseudonymize, export and object keys run on Doris", c do
    tables = for({t, {:subject, _}} <- CH.headers(), do: t) |> Enum.sort()
    assert {:ok, n} = CH.delete(tables, [subject()], [])
    assert n == length(tables)
    sqls = golden!(c.fe, "dsr_delete")

    # Aggregate rows whose subject is a value column go by key pages; Unique tables in one statement
    assert "SELECT DISTINCT `env_id`, `session_id` FROM sessions WHERE " <> _ =
             Enum.find(sqls, &(&1 =~ ~r/\ASELECT DISTINCT .* FROM sessions WHERE/))

    assert "DELETE FROM sessions WHERE `env_id` = 'v_env_id' AND `session_id` IN ('v_session_id')" in sqls

    assert Enum.any?(
             sqls,
             &(&1 =~ ~r/\ADELETE FROM events WHERE env_id = '#{@env_uuid}' AND \(array_contains/)
           )

    # the canonical map drops the rows of erased overrides
    assert Enum.any?(sqls, &(&1 =~ "DELETE FROM user_overrides_map WHERE NOT EXISTS"))

    k = length(queries(c.fe))
    assert {:ok, 1} = CH.pseudonymize(["consent_records"], [subject()], [])
    [_count, update] = golden!(c.fe, "dsr_pseudonymize", k)
    assert update =~ ~r/\AUPDATE consent_records SET .*array_position/s

    k = length(queries(c.fe))
    sink = ExportSink.new()
    assert {:ok, 2} = CH.export("analytics", ["events", "users"], subject(), sink)
    ExportSink.discard(sink)
    k2 = length(queries(c.fe))
    golden!(c.fe, "dsr_export", k)

    assert :ok = CH.delete_objects([{"crash_occurrences", :crash_keys}], [subject()], [])
    [keys] = golden!(c.fe, "dsr_object_keys", k2)
    assert keys =~ "LATERAL VIEW explode(array_concat(ifnull(cast(json_extract(payload"
  end

  test "a DSR retry after a failed map sync still drops the erased overrides from the map", c do
    Agent.update(c.st, &MapSet.put(&1, :zero_counts))
    k = length(queries(c.fe))
    assert {:ok, 0} = CH.delete(["user_id_overrides", "users"], [subject()], [])
    sqls = c.fe |> queries() |> Enum.drop(k)

    assert Enum.any?(sqls, &(&1 =~ "DELETE FROM user_overrides_map WHERE NOT EXISTS"))
    # a table with nothing to delete still sends no DELETE
    refute Enum.any?(sqls, &(&1 =~ ~r/\ADELETE FROM users /))
  end

  # ---- retention -------------------------------------------------------------------------------------------------

  test "retention sweeps and the Janitor on Doris", c do
    assert :ok = RetentionStores.sweep_rollups(now: @now)
    {:ok, _} = ObjectRefs.purge_before(@env, ["attachments"], @now)
    assert {:ok, tables} = Janitor.run(DateTime.from_unix!(@now), conn: c.conn)
    sqls = golden!(c.fe, "retention")

    # dynamic-partition TTLs are Doris's; there is no token table to trim
    assert "heatmap_points" in tables
    refute Enum.any?(sqls, &(&1 =~ "ket_insert_tokens" or &1 =~ "FROM script_logs"))

    assert Enum.any?(
             sqls,
             &(&1 =~ "SELECT DISTINCT `env_id`, `user_id` FROM users WHERE retention_days > 0")
           )
  end

  # ---- squash / unmerge ------------------------------------------------------------------------------------------

  test "squash and unmerge update in place and keep the canonical map in step", c do
    assert {:ok, %{partitions: ["202608"], statements: 1, overrides: 1}} =
             Squash.run(at: DateTime.from_unix!(@now))

    # the current month's live overrides are bounded by today's month
    month =
      Date.utc_today()
      |> Date.beginning_of_month()
      |> DateTime.new!(~T[00:00:00])
      |> DateTime.to_unix(:millisecond)

    sqls =
      golden!(c.fe, "squash", 0, [{"from_millisecond(#{month})", "from_millisecond(<month>)"}])

    assert Enum.any?(
             sqls,
             &(&1 =~ ~r/\AUPDATE ket\.events SET user_id = o\.to_user_id FROM \(SELECT/)
           )

    assert Enum.any?(sqls, &(&1 =~ ~r/\AINSERT INTO ket\.user_properties \(`env_id`, `user_id`/))
    assert Enum.any?(sqls, &(&1 =~ "INSERT INTO ket.user_overrides_map"))

    k = length(queries(c.fe))
    assert Unmerge.restore_since(Ket.Users.Conn.ch([], :write), 0) == 1
    [_unmerged, restore] = golden!(c.fe, "unmerge_restore", k)
    assert restore =~ "UPDATE ket.events SET user_id = '#{uuid(anon())}'"
  end

  # ---- exports ---------------------------------------------------------------------------------------------------

  defp dest(attrs) do
    struct(
      %Destination{
        id: "whk_test",
        env_id: @env,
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
    do: %{conn: c.conn, database: "ket", canon_fn: "ket_canon", env: @env_uuid, cluster: nil}

  test "exports page through Ket into file sinks, canonical ids by the canon join", c do
    d = dest([])

    assert {:ok, %{rows: 2, files: ["exr_test-0.jsonl"]}} =
             Export.table("events", d, run(), ctx(c))

    sqls = golden!(c.fe, "export_file")

    assert Enum.any?(
             sqls,
             &(&1 =~
                 "LEFT JOIN ket.user_overrides_map AS m ON m.env_id = t.env_id AND m.from_user_id = t.user_id")
           )

    assert Enum.any?(
             sqls,
             &(&1 =~ "ORDER BY `env_id`, `received_at`, `uuid` LIMIT 50000 OFFSET 0")
           )

    dir = Path.join([c.dir, "user_files", "out", Export.dir(d, "events", run())])
    lines = dir |> Path.join("exr_test-0.jsonl") |> File.read!() |> String.split("\n", trim: true)

    assert [%{"event" => "a", "uuid" => "u1"}, %{"event" => "b,c", "user_id" => nil}] =
             Enum.map(lines, &Jason.decode!/1)

    assert %{"files" => ["exr_test-0.jsonl"]} =
             dir |> Path.join("_manifest.json") |> File.read!() |> Jason.decode!()

    # CSV with gzip, JSON lines with zstd
    assert {:ok, _} =
             Export.table("events", dest(format: :csv, compression: :gzip), run(), ctx(c))

    csv = dir |> Path.join("exr_test-0.csv.gz") |> File.read!() |> :zlib.gunzip()
    assert csv =~ ~r/\Aenv_id,event,uuid,received_at,user_id\n/
    assert csv =~ ~s(,"b,c",u2,)

    assert {:ok, _} = Export.table("events", dest(compression: :zstd), run(), ctx(c))
    zst = dir |> Path.join("exr_test-0.jsonl.zst") |> File.read!()
    assert IO.iodata_to_binary(:zstd.decompress(zst)) =~ ~s("event":"a")

    # Ket writes no Parquet: only Doris itself does, to S3
    assert {:error, %{message: m}} = Export.table("events", dest(format: :parquet), run(), ctx(c))
    assert m =~ "s3"
  end

  test "a selection without the full key orders the pages by its other columns too", c do
    d = dest(columns: %{"events" => ["env_id", "event", "received_at"]})
    assert {:ok, _} = Export.table("events", d, run(), ctx(c))

    assert Enum.any?(
             queries(c.fe),
             &(&1 =~ "ORDER BY `env_id`, `received_at`, `event` LIMIT 50000 OFFSET 0")
           )
  end

  test "INTO OUTFILE signs with the endpoint's region when the destination names none", c do
    d =
      dest(
        kind: :s3,
        url: "https://bucket.s3.eu-west-1.amazonaws.com/pre",
        format: :parquet,
        compression: :zstd,
        access_key_id: "AKID",
        secret_access_key: "secret"
      )

    assert {:ok, _} = Local.write(d, "x/f.parquet", {"SELECT 1", %{}}, c.conn, 5_000)
    assert Enum.any?(queries(c.fe), &(&1 =~ "'s3.region' = 'eu-west-1'"))
  end

  test "Parquet to S3 is INTO OUTFILE; the manifest names Doris's file and Ket uploads it", c do
    start_supervised!(%{
      id: :doris_fake,
      start: {Agent, :start_link, [fn -> [] end, [name: :doris_fake]]}
    })

    bandit = start_supervised!({Bandit, plug: Fake, port: 0, ip: :loopback, startup_log: false})
    {:ok, {_, port}} = ThousandIsland.listener_info(bandit)

    s3 =
      dest(
        kind: :s3,
        url: "http://127.0.0.1:#{port}/bucket/pre",
        format: :parquet,
        compression: :zstd,
        access_key_id: "AKID",
        secret_access_key: "secret",
        region: "eu-west-1"
      )

    k = length(queries(c.fe))

    assert {:ok, %{files: ["exr_test-0_q1_0.parquet"]}} =
             Export.table("events", s3, run(), ctx(c))

    sqls = golden!(c.fe, "export_outfile", k, [{"127.0.0.1:#{port}", "127.0.0.1:<port>"}])
    outfile = Enum.find(sqls, &(&1 =~ "INTO OUTFILE"))
    path = "s3://bucket/pre/" <> Export.dir(s3, "events", run()) <> "/exr_test-0_"
    assert outfile =~ "INTO OUTFILE '#{path}' FORMAT AS PARQUET"
    assert outfile =~ "'s3.endpoint' = 'http://127.0.0.1:#{port}'"
    assert outfile =~ "'use_path_style' = 'true'"
    assert outfile =~ "'compress_type' = 'ZSTD'"

    # only the manifest passes through Ket
    assert [%{method: "PUT", path: mpath, body: body}] = Agent.get(:doris_fake, & &1)
    assert String.ends_with?(mpath, "/_manifest.json")
    assert %{"files" => ["exr_test-0_q1_0.parquet"]} = Jason.decode!(body)
  end
end
