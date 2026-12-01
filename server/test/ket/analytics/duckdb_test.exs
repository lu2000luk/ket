defmodule Ket.Analytics.DuckDBTest do
  # The DuckDB backend (11 §7.2) on its own owner and temp file per test: the write path (insert tokens, keyed
  # upserts, rollups in the batch transaction), the canonical-id macro, reads with {name:Type} params, backups.
  use ExUnit.Case, async: true

  import Ket.DuckDBFixture, only: [q: 2, q: 3]

  alias Ket.Analytics.Dialect.DuckDB, as: D
  alias Ket.Analytics.{DuckDB, Error, Schema}
  alias Ket.Analytics.DuckDB.{Backup, Conn, Owner, Values}

  @env "0190c4d2-0000-7000-8000-0000000000e1"
  @zero "00000000-0000-0000-0000-000000000000"
  @t0 ~U[2026-03-01 10:00:00.000Z]

  setup do: Ket.DuckDBFixture.start()

  defp u(n), do: "0190c4d2-0000-7000-8000-" <> String.pad_leading(Integer.to_string(n), 12, "0")
  defp at(s), do: DateTime.add(@t0, s, :second)

  defp insert(ctx, table, rows, opts) do
    cols = Keyword.fetch!(opts, :columns)
    by_name = Map.new(Schema.table(table).columns, &{&1.name, &1.type})
    types = Keyword.get_lazy(opts, :types, fn -> Enum.map(cols, &Map.fetch!(by_name, &1)) end)
    DuckDB.insert(table, rows, Keyword.merge(opts, types: types, conn: ctx.duck))
  end

  @heat ~w(env_id ts uuid user_id session_id host pathname viewport_bucket type x y retention_days)
  defp heat(n, x \\ 1),
    do: [@env, at(n), Ecto.UUID.dump!(u(n)), u(1), u(2), "h", "/p", 1024, "click", x, n, 30]

  defp count(ctx, table), do: ctx.duck |> q("SELECT count(*) FROM #{table}") |> hd() |> hd()

  test "an insert token makes a replayed batch a no-op; another token is new data", ctx do
    rows = [heat(1), heat(2)]
    assert :ok = insert(ctx, :heatmap_points, rows, columns: @heat, token: "a:1-2:x")
    assert :ok = insert(ctx, :heatmap_points, rows, columns: @heat, token: "a:1-2:x")
    assert count(ctx, "heatmap_points") == 2

    assert :ok = insert(ctx, :heatmap_points, rows, columns: @heat, token: "a:1-1:y")
    assert count(ctx, "heatmap_points") == 4
    assert q(ctx.duck, "SELECT count(*) FROM ket_insert_tokens") == [[2]]
    # 16-byte and text UUIDs, enum names: stored typed
    assert q(
             ctx.duck,
             "SELECT DISTINCT CAST(uuid AS VARCHAR), type FROM heatmap_points WHERE y = 1"
           ) ==
             [[u(1), "click"]]
  end

  test "encode/2 frames rows the batcher sizes, slices and inserts; row_env/1 reads the env",
       ctx do
    types = Schema.types(:heatmap_points)
    frames = DuckDB.encode([heat(1), heat(2), heat(3)], types)
    assert length(frames) == 3
    assert DuckDB.row_env(hd(frames)) == Ecto.UUID.dump!(@env)

    # the batcher passes a slice of per-row binaries; other writers one concatenated block
    assert :ok =
             DuckDB.insert_encoded(:heatmap_points, Enum.slice(frames, 0, 2),
               columns: @heat,
               conn: ctx.duck,
               token: "t"
             )

    assert :ok =
             DuckDB.insert_encoded(:heatmap_points, IO.iodata_to_binary(frames),
               columns: @heat,
               conn: ctx.duck
             )

    assert count(ctx, "heatmap_points") == 5
  end

  test "a value that does not cast rejects the whole batch (no rows, no token), so bisection finds it",
       ctx do
    bad = List.replace_at(heat(2), 2, "not-a-uuid")

    assert {:error, %Error{kind: :rejected}} =
             insert(ctx, :heatmap_points, [heat(1), bad], columns: @heat, token: "t")

    assert count(ctx, "heatmap_points") == 0
    assert :ok = insert(ctx, :heatmap_points, [heat(1)], columns: @heat, token: "t")
    assert count(ctx, "heatmap_points") == 1

    bad_json = ~w(env_id ts event uuid properties)

    assert {:error, %Error{kind: :rejected}} =
             insert(ctx, :events, [[@env, @t0, "e", u(1), "{not json"]],
               columns: bad_json,
               types: ["UUID", "DateTime64(3, 'UTC')", "String", "UUID", "String"]
             )
  end

  @props ~w(env_id user_id key value value_type version is_deleted ts source_uuid)
  defp prop(user, key, value, version, deleted \\ 0),
    do: [@env, u(user), key, value, "string", version, deleted, @t0, u(99)]

  test "versioned tables keep the newest version per key, within a batch and across batches",
       ctx do
    assert :ok =
             insert(ctx, :user_properties, [prop(1, "plan", "v2", 2), prop(1, "plan", "v1", 1)],
               columns: @props
             )

    assert :ok =
             insert(ctx, :user_properties, [prop(1, "plan", "old", 1), prop(2, "plan", "b", 1)],
               columns: @props
             )

    assert q(ctx.duck, "SELECT value FROM user_properties ORDER BY user_id") == [["v2"], ["b"]]

    # a tie: the later row wins (ReplacingMergeTree keeps the last inserted)
    assert :ok = insert(ctx, :user_properties, [prop(1, "plan", "v2b", 2)], columns: @props)
    assert :ok = insert(ctx, :user_properties, [prop(1, "plan", "gone", 3, 1)], columns: @props)

    assert q(
             ctx.duck,
             "SELECT value, is_deleted FROM user_properties WHERE user_id = {u:UUID}",
             %{"u" => u(1)}
           ) ==
             [["gone", 1]]
  end

  @rs ~w(env_id release ts session_id client_id user_id status seq errors duration_ms retention_days)
  defp rs(session, status, seq),
    do: [@env, "1.0", at(session), u(session), u(7), u(1), status, seq, 0, 10, 30]

  test "replace tables keep the last row per key; their rollup counts each session once", ctx do
    assert :ok = insert(ctx, :release_sessions, [rs(1, "ok", 1), rs(2, "ok", 1)], columns: @rs)

    assert :ok =
             insert(ctx, :release_sessions, [rs(1, "crashed", 1), rs(1, "crashed", 2)],
               columns: @rs
             )

    assert q(
             ctx.duck,
             "SELECT seq, status FROM release_sessions WHERE session_id = {s:UUID} ORDER BY seq",
             %{
               "s" => u(1)
             }
           ) == [[1, "crashed"], [2, "crashed"]]

    sql = """
    SELECT #{D.merge(:uniq, "sessions")}, #{D.merge(:uniq, "crashed")}, #{D.merge(:uniq, "errored")},
      #{D.merge(:uniq, "users")}, #{D.merge(:uniq, "crashed_users")}
    FROM release_health_daily WHERE env_id = {e:UUID} GROUP BY release
    """

    assert q(ctx.duck, sql, %{"e" => @env}) == [[2, 1, 1, 1, 1]]
  end

  @fe ~w(env_id flag_key day user_id variant flag_id experiment_id first_ts last_ts exposures distinct_id rule_id
    flag_version client_id retention_days reason reason_detail policy_model)
  defp fe(s, n, version),
    do: [
      @env,
      "f",
      ~D[2026-03-01],
      u(1),
      "on",
      u(5),
      @zero,
      at(s),
      at(s),
      n,
      "d",
      "r",
      version,
      u(6),
      30,
      "",
      "",
      0
    ]

  test "merge tables merge rows of one key: sum, min, max, any", ctx do
    assert :ok = insert(ctx, :flag_exposures, [fe(10, 1, 3), fe(5, 2, 1)], columns: @fe)
    assert :ok = insert(ctx, :flag_exposures, [fe(20, 4, 2)], columns: @fe)

    assert [[7, first, last, 3, "d"]] =
             q(
               ctx.duck,
               "SELECT exposures, first_ts, last_ts, flag_version, distinct_id FROM flag_exposures"
             )

    assert {first, last} == {at(5), at(20)}
  end

  @ev ~w(env_id ts event uuid distinct_id user_id app_user_id session_id device_id is_bot retention_days os properties)
  defp ev(s, user, event, opts \\ []) do
    [
      @env,
      at(s),
      event,
      u(1000 + s),
      "d#{user}",
      u(user),
      opts[:app] || "",
      u(opts[:session] || 500 + user),
      u(600 + user),
      opts[:bot] || 0,
      30,
      opts[:os] || "",
      opts[:props] || "{}"
    ]
  end

  defp ev_types, do: List.replace_at(Schema.types(:events) |> pick(@ev), 12, "String")

  defp pick(types, cols) do
    by_name = Enum.zip(Schema.columns(:events), types) |> Map.new()
    Enum.map(cols, &Map.fetch!(by_name, &1))
  end

  test "rollups run with the batch: users, sessions, event_hourly, user_event_counts (exactly once)",
       ctx do
    rows = [
      ev(1, 1, "$pageview", os: "iOS"),
      ev(2, 1, "$pageview", os: "Android", app: "ana"),
      ev(3, 1, "click", os: "Linux"),
      ev(4, 2, "$pageview", os: "iOS"),
      ev(5, 3, "$pageview", bot: 1)
    ]

    opts = [columns: @ev, types: ev_types(), token: "ev:1"]
    assert :ok = insert(ctx, :events, rows, opts)
    assert :ok = insert(ctx, :events, rows, opts)

    users = """
    SELECT user_id::VARCHAR, sum(event_count), min(first_seen), #{D.merge(:arg_max, "last_os")},
      #{D.merge(:arg_max, "app_user_id")}
    FROM users GROUP BY user_id ORDER BY user_id
    """

    assert q(ctx.duck, users) == [[u(1), 3, at(1), "Linux", "ana"], [u(2), 1, at(4), "iOS", ""]]

    hourly =
      "SELECT event, sum(count), #{D.merge(:uniq, "users")} FROM event_hourly GROUP BY event ORDER BY event"

    assert q(ctx.duck, hourly) == [["$pageview", 3, 2], ["click", 1, 1]]

    # a later batch merges into the same keys
    assert :ok =
             insert(ctx, :events, [ev(6, 1, "$pageview", os: "Mac")],
               columns: @ev,
               types: ev_types()
             )

    assert q(ctx.duck, users) |> hd() |> Enum.take(4) == [u(1), 4, at(1), "Mac"]
    assert q(ctx.duck, hourly) == [["$pageview", 4, 2], ["click", 1, 1]]

    assert q(ctx.duck, "SELECT sum(count) FROM user_event_counts WHERE user_id = {u:UUID}", %{
             "u" => u(1)
           }) == [[4]]

    assert q(ctx.duck, "SELECT sum(event_count), sum(pageview_count) FROM sessions") == [[6, 5]]
  end

  @ov ~w(env_id from_user_id to_user_id from_distinct_id reason version squashed is_deleted created_at)
  test "ket_canon maps through the newest override; a deleted override maps an id to itself",
       ctx do
    canon = fn n ->
      q(ctx.duck, "SELECT ket_canon({u:UUID})::VARCHAR", %{"u" => Ecto.UUID.dump!(u(n))})
    end

    assert canon.(10) == [[u(10)]]

    assert :ok =
             insert(ctx, :user_id_overrides, [[@env, u(10), u(20), "d", 1, 1, 0, 0, @t0]],
               columns: @ov
             )

    assert canon.(10) == [[u(20)]]
    assert canon.(20) == [[u(20)]]

    assert :ok =
             insert(ctx, :user_id_overrides, [[@env, u(10), u(20), "d", "merge", 2, 0, 1, @t0]],
               columns: @ov
             )

    assert canon.(10) == [[u(10)]]
  end

  test "insert_select: columns by position, versioned upsert (a cohort swap)", ctx do
    sel = "SELECT {env:UUID}, {coh:UUID}, unnest({ids:Array(UUID)}), {ver:UInt64}, {del:UInt8}"

    p =
      &%{
        "env" => @env,
        "coh" => u(9),
        "ids" => Enum.map(&1, fn n -> Ecto.UUID.dump!(u(n)) end),
        "ver" => &2,
        "del" => &3
      }

    assert :ok = DuckDB.insert_select(:cohort_members, {sel, p.([1, 2, 3], 1, 0)}, conn: ctx.duck)
    assert :ok = DuckDB.insert_select(:cohort_members, {sel, p.([2], 2, 1)}, conn: ctx.duck)

    # an older version is ignored by the upsert
    assert :ok = DuckDB.insert_select(:cohort_members, {sel, p.([1], 0, 1)}, conn: ctx.duck)

    assert :ok =
             DuckDB.insert_select(:cohort_members, {sel, p.([3], 3, 1)},
               conn: ctx.duck,
               token: "c"
             )

    # a newer version under a seen token: the token, not the version, drops it
    assert :ok =
             DuckDB.insert_select(:cohort_members, {sel, p.([3], 4, 0)},
               conn: ctx.duck,
               token: "c"
             )

    assert q(
             ctx.duck,
             "SELECT user_id::VARCHAR FROM cohort_members WHERE is_deleted = 0 ORDER BY user_id"
           ) ==
             [[u(1)]]

    assert q(ctx.duck, "SELECT count(*) FROM ket_insert_tokens WHERE token = 'c'") == [[1]]
  end

  test "reads bind {name:Type} params; delete and update are synchronous", ctx do
    assert :ok =
             insert(ctx, :heatmap_points, [heat(1, 1), heat(2, 2), heat(3, 3)], columns: @heat)

    sql = """
    SELECT count(*) FROM heatmap_points
    WHERE env_id = {env:UUID} AND x IN (SELECT unnest({xs:Array(UInt16)})) AND ts >= {from:DateTime64(3, 'UTC')}
      AND pathname = {p:String}
    """

    params = %{
      "env" => Ecto.UUID.dump!(@env),
      "xs" => [1, 2],
      "from" => at(2),
      "p" => "/p",
      "unused" => 1
    }

    assert {:ok, %{rows: [[1]], columns: [_]}} = DuckDB.query({sql, params}, conn: ctx.duck)

    assert :ok = DuckDB.delete(:heatmap_points, {"x = {x:UInt16}", %{"x" => 1}}, conn: ctx.duck)

    assert :ok =
             DuckDB.update(:heatmap_points, "y = 0", {"x = {x:UInt16}", %{"x" => 2}},
               conn: ctx.duck
             )

    assert q(ctx.duck, "SELECT x, y FROM heatmap_points ORDER BY x") == [[2, 0], [3, 3]]
    assert :ok = DuckDB.purge_physical(:heatmap_points, conn: ctx.duck)

    assert {:error, %Error{kind: :failed}} =
             DuckDB.query({"SELECT * FROM nope", %{}}, conn: ctx.duck)

    assert :ok = DuckDB.ping(ctx.duck, 5_000)

    assert {:ok, %{rows: [%{"rows" => n}]}} =
             DuckDB.estimate({"SELECT * FROM heatmap_points", %{}}, conn: ctx.duck)

    assert is_integer(n) and n >= 1
  end

  test "deletes run in slices until nothing matches", ctx do
    assert :ok = insert(ctx, :heatmap_points, for(n <- 1..5, do: heat(n)), columns: @heat)
    assert :ok = insert(ctx, :heatmap_points, [heat(6, 2)], columns: @heat)

    assert :ok =
             DuckDB.delete(:heatmap_points, {"x = {x:UInt16}", %{"x" => 1}},
               conn: ctx.duck,
               chunk: 2
             )

    assert q(ctx.duck, "SELECT x FROM heatmap_points") == [[2]]
    # only DSR writes (`mark: true`) ask for the physical purge's rebuild
    assert q(ctx.duck, "SELECT count(*) FROM ket_purge_pending") == [[0]]
  end

  test "the physical purge rebuilds the file: an erased value leaves its bytes; data, views, macros stay",
       ctx do
    {:ok, _} = Owner.write(ctx.duck, &Conn.query(&1, "SET force_compression = 'uncompressed'"))
    secret = for n <- 1..300, do: List.replace_at(heat(n, 1), 6, "/SECRETMARKER#{n}")
    assert :ok = insert(ctx, :heatmap_points, secret ++ [heat(301, 2)], columns: @heat)
    {:ok, _} = Owner.write(ctx.duck, &Conn.query(&1, "CHECKPOINT"))

    bytes = fn ->
      wal =
        case File.read(ctx.duck_path <> ".wal"),
          do: (
            {:ok, b} -> b
            _ -> ""
          )

      File.read!(ctx.duck_path) <> wal
    end

    assert bytes.() =~ "SECRETMARKER", "the marker is in the file before the purge"

    assert :ok = DuckDB.delete(:heatmap_points, {"x = 1", %{}}, conn: ctx.duck, mark: true)
    assert q(ctx.duck, "SELECT table_name FROM ket_purge_pending") == [["heatmap_points"]]
    assert :ok = DuckDB.purge_physical(:heatmap_points, conn: ctx.duck)
    {:ok, _} = Owner.write(ctx.duck, &Conn.query(&1, "CHECKPOINT"))

    refute bytes.() =~ "SECRETMARKER"
    refute File.exists?(ctx.duck_path <> ".rebuild")
    assert q(ctx.duck, "SELECT count(*) FROM ket_purge_pending") == [[0]]
    assert q(ctx.duck, "SELECT x FROM heatmap_points") == [[2]]

    assert [[_]] =
             q(ctx.duck, "SELECT ket_canon({u:UUID})::VARCHAR", %{"u" => Ecto.UUID.dump!(u(1))})

    # nothing pending: no rebuild, and the new file takes writes
    assert :ok = DuckDB.purge_physical(:heatmap_points, conn: ctx.duck)
    assert :ok = insert(ctx, :heatmap_points, [heat(302, 3)], columns: @heat)
    assert q(ctx.duck, "SELECT x FROM heatmap_points ORDER BY x") == [[2], [3]]
  end

  test "a read past its timeout returns on time, while DuckDB still runs the statement", ctx do
    started = System.monotonic_time(:millisecond)

    assert {:error, %Error{kind: :timeout}} =
             DuckDB.query({"SELECT sum(i) FROM range(300000000) t(i)", %{}},
               conn: ctx.duck,
               timeout: 20
             )

    assert System.monotonic_time(:millisecond) - started < 1_000
  end

  test "reads past max_reads wait for a slot; a timed-out waiter never runs, a running one keeps its slot" do
    dir = Path.join(System.tmp_dir!(), "ket_duck_gate_#{System.unique_integer([:positive])}")
    on_exit(fn -> File.rm_rf(dir) end)
    name = :"ket_duck_gate_#{System.unique_integer([:positive])}"

    start_supervised!(
      {Owner,
       name: name,
       path: Path.join(dir, "a.duckdb"),
       threads: 1,
       memory_limit: "256MB",
       max_reads: 1,
       single_node_check: false}
    )

    parent = self()

    holder =
      spawn(fn ->
        Owner.read(name, fn _ ->
          send(parent, :holding)
          receive do: (:done -> :ok)
        end)
      end)

    assert_receive :holding, 5_000

    # the only slot is held: this read waits, times out and is dropped from the queue without running
    assert {:error, %Error{kind: :timeout}} =
             DuckDB.query({"SELECT 1", %{}}, conn: name, timeout: 50)

    send(holder, :done)
    assert {:ok, %{rows: [[2]]}} = DuckDB.query({"SELECT 2", %{}}, conn: name)
    refute_received {_, _}
  end

  test "an open read transaction neither fails the purge nor the backup", ctx do
    assert :ok = insert(ctx, :heatmap_points, [heat(1, 1), heat(2, 2)], columns: @heat)
    parent = self()

    reader =
      spawn(fn ->
        Owner.read(ctx.duck, fn c ->
          {:ok, _} = Duckdbex.query(c, "BEGIN TRANSACTION")
          {:ok, _} = Duckdbex.query(c, "SELECT count(*) FROM heatmap_points")
          send(parent, :open)
          receive do: (:done -> :ok)
        end)
      end)

    assert_receive :open, 5_000
    assert :ok = DuckDB.delete(:heatmap_points, {"x = 1", %{}}, conn: ctx.duck)
    assert :ok = DuckDB.purge_physical(:heatmap_points, conn: ctx.duck)
    assert {:ok, copy} = Backup.run(ctx.duck, checkpoint_retries: 0)
    send(reader, :done)

    {:ok, db} = Duckdbex.open(copy)
    {:ok, c} = Duckdbex.connection(db)
    {:ok, r} = Duckdbex.query(c, "SELECT x FROM ket.heatmap_points")
    assert Duckdbex.fetch_all(r) == [[2]]
  end

  test "render/2 leaves placeholder text inside literals alone and refuses a name with two types" do
    {sql, params} = D.render("SELECT " <> D.lit("it's {x:String}") <> ", {y:UInt8}", %{"y" => 1})
    assert sql =~ "'it''s {x:String}', CAST($y AS "
    assert params == %{"y" => 1}

    assert_raise ArgumentError, ~r/two types/, fn ->
      D.render("SELECT {a:UInt8}, {a:String}", %{"a" => 1})
    end
  end

  test "describe/2 lists the stored columns with their logical types", ctx do
    assert {:ok, cols} = DuckDB.describe(:heatmap_points, conn: ctx.duck)
    assert Enum.map(cols, &hd/1) == Schema.columns(:heatmap_points)
    assert ["type", "Enum8('click' = 1, 'rageclick' = 2)"] in cols
  end

  test "stream/3 hands the result over in chunks", ctx do
    assert :ok = insert(ctx, :heatmap_points, for(n <- 1..3, do: heat(n)), columns: @heat)

    assert {:ok, 3} =
             DuckDB.stream({"SELECT x FROM heatmap_points", %{}}, [conn: ctx.duck], fn chunks ->
               chunks |> Enum.flat_map(& &1.data) |> length()
             end)
  end

  test "backup: a consistent copy of the file, the newest :keep kept", ctx do
    assert :ok = insert(ctx, :heatmap_points, [heat(1)], columns: @heat)
    assert {:ok, first} = Backup.run(ctx.duck, keep: 1)
    assert :ok = insert(ctx, :heatmap_points, [heat(2)], columns: @heat)
    assert {:ok, second} = Backup.run(ctx.duck, keep: 1)

    assert Path.wildcard(Path.join(Path.dirname(second), "*.duckdb")) == [second]
    refute File.exists?(first)

    {:ok, db} = Duckdbex.open(second)
    {:ok, c} = Duckdbex.connection(db)
    {:ok, r} = Duckdbex.query(c, "SELECT count(*) FROM ket.heatmap_points")
    assert Duckdbex.fetch_all(r) == [[2]]
  end

  # review fix (#200): `ket doctor` / `ket schema status` open the file read-only and never create it
  @tag :tmp_dir
  test "server_info and pending_versions neither create nor write the file", %{tmp_dir: dir} do
    boot = [duckdb_path: Path.join(dir, "x.duckdb")]
    assert {:ok, %{version: "new file"}} = DuckDB.server_info(boot)
    assert {:ok, [_ | _]} = DuckDB.pending_versions(boot)
    refute File.exists?(boot[:duckdb_path])

    DuckDB.migrate(boot)
    before = File.read!(boot[:duckdb_path])
    assert {:ok, []} = DuckDB.pending_versions(boot)
    assert {:ok, %{version: "v" <> _}} = DuckDB.server_info(boot)
    assert File.read!(boot[:duckdb_path]) == before
  end

  test "errors map to neutral kinds" do
    assert %Error{kind: :rejected} =
             Conn.error("Conversion Error: Could not convert string 'x' to UUID", :write)

    assert %Error{kind: :failed} =
             Conn.error("Conversion Error: Could not convert string 'x' to UUID", :read)

    assert %Error{kind: :bad_regex} = Conn.error("Invalid Input Error: missing ): (", :read)
    assert %Error{kind: :memory} = Conn.error("Out of Memory Error: failed to allocate", :read)

    assert %Error{kind: :rejected, message: "Failed to cast"} =
             Conn.error(
               ~s({"exception_type":"Invalid Input","exception_message":"Failed to cast"}),
               :write
             )
  end

  test "values: ClickHouse zero values for nil, enum codes, IPv6, lists and maps as JSON" do
    assert Values.rows(
             [
               [
                 nil,
                 nil,
                 nil,
                 2,
                 {0, 0, 0, 0, 0, 0xFFFF, 0x0102, 0x0304},
                 [1.5, 2],
                 %{"a" => 3},
                 nil,
                 true
               ]
             ],
             [
               "UUID",
               "DateTime64(3, 'UTC')",
               "LowCardinality(String)",
               "Enum8('ok' = 1, 'exited' = 2)",
               "IPv6",
               "Array(Float32)",
               "Map(LowCardinality(String), UInt16)",
               "Nullable(Float32)",
               "Bool"
             ]
           ) == [
             [
               @zero,
               "1970-01-01 00:00:00",
               "",
               "exited",
               "::ffff:1.2.3.4",
               "[1.5,2]",
               ~s({"a":3}),
               nil,
               "true"
             ]
           ]

    assert Values.text(Values.ast("FixedString(4)"), <<1, 2>>) == "01020000"

    # times truncated to the column precision, as ClickHouse stores them
    t = ~U[2026-03-01 10:00:00.123456Z]
    assert Values.text(Values.ast("DateTime64(3, 'UTC')"), t) == "2026-03-01T10:00:00.123"
    assert Values.text(Values.ast("DateTime64(4)"), t) == "2026-03-01T10:00:00.1234"
    assert Values.text(Values.ast("DateTime('UTC')"), t) == "2026-03-01T10:00:00"
    assert Values.text(Values.ast("DateTime"), t) == "2026-03-01T10:00:00"

    # nested containers are JSON values, not strings inside the JSON
    assert Values.text(Values.ast("Array(Array(UInt8))"), [[1, 2], []]) == "[[1,2],[]]"

    assert Values.text(Values.ast("Map(String, Array(String))"), %{"a" => ["x"]}) ==
             ~s({"a":["x"]})
  end
end
