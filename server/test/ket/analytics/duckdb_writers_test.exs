defmodule Ket.Analytics.DuckDBWritersTest do
  # Ket's own writers with KET_ANALYTICS_DB=duckdb (#193): the WAL batchers (boot check, exact replay after a crash,
  # rejected rows bisected out), identity overrides through ket_canon, the AI and script observe writers (and the
  # spend rollups), the TTL janitor. The backend is global and the writers are named singletons: async: false.
  use ExUnit.Case, async: false

  import Ket.DuckDBFixture, only: [q: 2, q: 3]

  alias Ket.AI.Observe.Writer, as: AIWriter
  alias Ket.Analytics.DuckDB.Owner
  alias Ket.Analytics.{Janitor, Schema}
  alias Ket.Analytics.Jobs.Backup
  alias Ket.Ingest.{Batcher, Rows}
  alias Ket.IngestWALLogFake, as: Log
  alias Ket.Scripts.Observe.Writer, as: ScriptsWriter
  alias Ket.Users.Identity.Store

  @ts 1_793_000_000_000

  setup do
    Ket.DuckDBFixture.use_duckdb()
    ctx = Ket.DuckDBFixture.start(name: Owner)
    env = Ket.ID.generate("env")
    {:ok, bin} = Ket.ID.decode(env, "env")
    Map.merge(ctx, %{env: env, env_uuid: Ecto.UUID.cast!(bin)})
  end

  describe "batchers" do
    setup do
      start_supervised!({Log, self()})
      id = {__MODULE__, make_ref()}

      :telemetry.attach_many(
        id,
        [[:ket, :ingest, :batcher, :insert], [:ket, :ingest, :batcher, :dropped]],
        &__MODULE__.forward/4,
        self()
      )

      on_exit(fn -> :telemetry.detach(id) end)
      :ok
    end

    test "the boot check passes for every batcher table" do
      for t <- Rows.tables(), do: assert(Rows.verify(:write, t) == :ok, "#{t}")
    end

    test "a crash between insert and checkpoint replays the same cut: no duplicates, rollups counted once",
         ctx do
      pos = for _ <- 1..4, do: Log.append(ctx.env, [ev("$pageview")])
      :ok = Log.checkpoint(:ch_events, {0, 0})
      Log.crash_checkpoints(1, :ch_events)
      batcher(:events, max_rows: 4, flush_ms: 60_000)

      assert_receive {:insert, :events, :ok, 4}, 5_000
      last = Log.end_of(List.last(pos))
      assert_received {:checkpoint, :ch_events, ^last}

      assert q(ctx.duck, "SELECT count(*) FROM events WHERE env_id = {e:UUID}", %{
               "e" => ctx.env_uuid
             }) == [[4]]

      assert q(ctx.duck, "SELECT sum(count) FROM event_hourly WHERE env_id = {e:UUID}", %{
               "e" => ctx.env_uuid
             }) == [[4]]

      assert q(ctx.duck, "SELECT sum(event_count) FROM users WHERE env_id = {e:UUID}", %{
               "e" => ctx.env_uuid
             }) == [[4]]
    end

    test "flag exposures and heatmap points replayed after a crash are exact", ctx do
      heat = ev("$heatmap", props: ~s({"$viewport_width":400,"$heatmap_points":[[1,2,1]]}))
      flag = ev("$flag_exposure", props: ~s({"$flag":"f"}))
      for _ <- 1..2, do: Log.append(ctx.env, [heat, flag])

      for t <- [:heatmap_points, :flag_exposures] do
        :ok = Log.checkpoint(:"ch_#{t}", {0, 0})
        Log.crash_checkpoints(1, :"ch_#{t}")
        batcher(t, flush_ms: 20)
        await_checkpoint(:"ch_#{t}", Log.head())
      end

      e = %{"e" => ctx.env_uuid}

      assert q(ctx.duck, "SELECT count(*) FROM heatmap_points WHERE env_id = {e:UUID}", e) == [
               [2]
             ]

      assert q(ctx.duck, "SELECT sum(exposures) FROM flag_exposures WHERE env_id = {e:UUID}", e) ==
               [[2]]
    end

    @tag capture_log: true
    test "a row DuckDB rejects is bisected out and reported; the rest lands", ctx do
      Log.append(ctx.env, [ev("$pageview"), ev("bad", props: "{not json"), ev("$pageview")])
      batcher(:events, flush_ms: 20)
      await_checkpoint(:ch_events, Log.head())

      assert q(ctx.duck, "SELECT count(*) FROM events WHERE env_id = {e:UUID}", %{
               "e" => ctx.env_uuid
             }) == [[2]]

      assert_received {:dropped, :events, :rejected, 1}

      assert eventually(fn ->
               q(ctx.duck, "SELECT code, count FROM ingest_warnings WHERE env_id = {e:UUID}", %{
                 "e" => ctx.env_uuid
               }) == [["batch_rejected", 1]]
             end)
    end
  end

  def forward([_, _, _, :insert], m, meta, pid),
    do: send(pid, {:insert, meta.table, meta.result, m.rows})

  def forward([_, _, _, :dropped], m, meta, pid),
    do: send(pid, {:dropped, meta.table, meta.reason, m.rows})

  defp batcher(table, opts) do
    opts = [table: table, log: Log, conn: :write] ++ opts
    start_supervised!(Supervisor.child_spec({Batcher, opts}, id: make_ref()))
  end

  defp await_checkpoint(consumer, pos) do
    receive do
      {:checkpoint, ^consumer, ^pos} -> :ok
      {:checkpoint, ^consumer, _} -> await_checkpoint(consumer, pos)
    after
      10_000 -> flunk("no checkpoint #{inspect(pos)} for #{consumer}")
    end
  end

  defp ev(name, opts \\ []) do
    {name, Keyword.get(opts, :ts, @ts), Keyword.get(opts, :anon, "anon-1"), opts[:app],
     opts[:session], nil, Keyword.get(opts, :consent, 0), :crypto.strong_rand_bytes(16),
     Keyword.get(opts, :props, "{}"), opts[:set], opts[:set_once], Keyword.get(opts, :unset, []),
     [], Keyword.get(opts, :verified, false)}
  end

  # a background write: poll (bounded) instead of sleeping for a fixed time
  defp eventually(fun, n \\ 100) do
    cond do
      fun.() -> true
      n == 0 -> false
      true -> receive(after: (20 -> eventually(fun, n - 1)))
    end
  end

  test "identity overrides insert through DuckDB and ket_canon follows them", ctx do
    env = Ecto.UUID.dump!(ctx.env_uuid)
    {from, to} = {:crypto.strong_rand_bytes(16), :crypto.strong_rand_bytes(16)}
    now = DateTime.utc_now()

    :ok = Store.insert!([[env, from, to, "anon", 1, 1, 0, 0, now]])
    canon = fn -> q(ctx.duck, "SELECT ket_canon({u:UUID})::VARCHAR", %{"u" => from}) end
    assert canon.() == [[Ecto.UUID.cast!(to)]]

    # an unmerge (newer version, is_deleted) maps the id back to itself
    :ok = Store.insert!([[env, from, to, "anon", 3, 2, 0, 1, now]])
    assert canon.() == [[Ecto.UUID.cast!(from)]]
    assert q(ctx.duck, "SELECT reason FROM user_id_overrides", %{}) == [["merge"]]
  end

  test "the AI observe writer stores request rows; the spend rollups follow", ctx do
    start_supervised!({AIWriter, conn: :write, read_conn: :read, flush_ms: 3_600_000})

    key = Ket.ID.generate("key")

    for _ <- 1..2 do
      AIWriter.push(ai_row(ctx.env, key), nil)
    end

    :ok = AIWriter.flush()
    e = %{"e" => ctx.env_uuid}

    assert q(
             ctx.duck,
             "SELECT count(*), sum(input_tokens) FROM ai_requests WHERE env_id = {e:UUID}",
             e
           ) == [[2, 200]]

    assert q(
             ctx.duck,
             "SELECT sum(requests), sum(tokens), sum(cost_micros) FROM ai_spend_daily WHERE env_id = {e:UUID}",
             e
           ) ==
             [[2, 200, 2_000]]

    assert q(ctx.duck, "SELECT sum(requests) FROM ai_spend_15m WHERE env_id = {e:UUID}", e) == [
             [2]
           ]

    # a content token: a retry after a timeout that did commit is dropped, not counted twice
    assert q(
             ctx.duck,
             "SELECT count(*) FROM ket_insert_tokens WHERE token LIKE '%:ai_requests:%'"
           ) ==
             [[1]]
  end

  test "compressed bytes in String columns (AI bodies, crash payloads) round-trip as BLOB", ctx do
    bytes = <<0x28, 0xB5, 0x2F, 0xFD, 0xFF, 0x00, 0xC3>>
    hex = Base.encode16(bytes)
    cols = ~w(env_id ts request_id request response)
    by_name = Map.new(Schema.table(:ai_bodies).columns, &{&1.name, &1.type})
    types = Enum.map(cols, &Map.fetch!(by_name, &1))
    row = fn -> [ctx.env_uuid, DateTime.utc_now(), Ecto.UUID.generate(), bytes, nil] end

    # the direct insert and the WAL path (encode, then insert_encoded)
    :ok = Ket.Analytics.insert(:ai_bodies, [row.()], columns: cols, types: types)

    :ok =
      Ket.Analytics.insert_encoded(:ai_bodies, Ket.Analytics.encode([row.()], types),
        columns: cols
      )

    assert q(
             ctx.duck,
             "SELECT hex(request), hex(response) FROM ai_bodies WHERE env_id = {e:UUID}",
             %{
               "e" => ctx.env_uuid
             }
           ) == [[hex, ""], [hex, ""]]
  end

  defp ai_row(env, key) do
    %{
      env_id: env,
      ts: DateTime.utc_now() |> DateTime.truncate(:millisecond),
      request_id: Ket.ID.generate("air"),
      conversation_id: "",
      message_id: "",
      user_id: nil,
      app_user_id: "",
      key_id: key,
      key_kind: "sk",
      provider_slug: "p",
      provider_id: Ket.ID.generate("prv"),
      model: "m",
      alias: "",
      alias_id: nil,
      upstream_model: "m",
      route_reason: "direct",
      status: "ok",
      http_status: 200,
      error: "",
      stream: false,
      input: 100,
      output: 0,
      cache_read: 0,
      cache_write_5m: 0,
      cache_write_1h: 0,
      reasoning: 0,
      cost_micros: 1_000,
      upstream_cost_micros: nil,
      usage_estimated: false,
      latency_ms: 1,
      ttft_ms: 0,
      upstream_ms: 0,
      overhead_us: 0,
      retention_days: 30,
      api_type: "openai",
      ingress_format: "oa_chat",
      egress_format: "oa_chat",
      translated: false,
      attempts: 1,
      abort_action: "",
      finish_reason: "",
      client: "",
      trace_id: "",
      properties: %{},
      log_level: "metadata",
      log_level_source: "env",
      body_key: ""
    }
  end

  test "the script observe writer stores invocations and log lines", ctx do
    start_supervised!({ScriptsWriter, conn: :write, flush_ms: 3_600_000})
    inv = Ket.ID.generate("inv")

    row = %{
      env_id: ctx.env,
      ts: DateTime.utc_now() |> DateTime.truncate(:millisecond),
      inv_id: inv,
      script_id: Ket.ID.generate("scr"),
      version_id: Ket.ID.generate("scv"),
      deployment_id: nil,
      hook: "events.ingest",
      hook_class: "background",
      runtime: "external",
      external_ref: "exec-4711",
      trigger_id: "t",
      user_id: nil,
      status: "error",
      error_name: "TypeError",
      error_message: "x",
      error_frame: "",
      wall_us: 10,
      queue_us: 1,
      cpu_us: nil,
      bridge_calls: 0,
      bridge_us: 0,
      effects: 0,
      attempt: 1,
      cold: true,
      node: "n",
      proc: 0,
      log_lines: 1,
      ctx_ref: "",
      request_id: ""
    }

    log = %{
      env_id: ctx.env,
      ts: System.os_time(:millisecond),
      inv_id: inv,
      script_id: row.script_id,
      version_id: row.version_id,
      seq: 0,
      level: "warn",
      message: "hello",
      attrs: "{}"
    }

    ScriptsWriter.push(row, [log], nil)
    :ok = ScriptsWriter.flush()
    e = %{"e" => ctx.env_uuid}

    assert q(
             ctx.duck,
             "SELECT hook_class, status, cold, cpu_us, deployment_id, runtime, external_ref FROM script_invocations WHERE env_id = {e:UUID}",
             e
           ) ==
             [["background", "error", true, nil, nil, "external", "exec-4711"]]

    assert q(ctx.duck, "SELECT level, message FROM script_logs WHERE env_id = {e:UUID}", e) == [
             ["warn", "hello"]
           ]

    assert q(ctx.duck, "SELECT count(*) FROM ket_insert_tokens WHERE token LIKE '%:script_%'") ==
             [[2]]
  end

  test "the janitor expires rows past their TTL (per-row retention, fixed TTLs) and old insert tokens",
       ctx do
    cols =
      ~w(env_id ts uuid user_id session_id host pathname viewport_bucket type x y retention_days)

    types = Schema.types(:heatmap_points)
    now = ~U[2026-06-01 00:00:00.000Z]

    row = fn days_ago, keep ->
      [
        ctx.env_uuid,
        DateTime.add(now, -days_ago * 86_400, :second),
        Ecto.UUID.generate(),
        nil,
        nil,
        "h",
        "/",
        0,
        "click",
        0,
        0,
        keep
      ]
    end

    :ok =
      Ket.Analytics.insert(:heatmap_points, [row.(10, 30), row.(40, 30), row.(40, 90)],
        columns: cols,
        types: types,
        token: "old"
      )

    w = ~w(env_id ts code event count sample lib)

    :ok =
      Ket.Analytics.insert(
        :ingest_warnings,
        [
          [ctx.env_uuid, DateTime.add(now, -31 * 86_400, :second), "c", "e", 1, "", ""],
          [ctx.env_uuid, now, "c", "e", 1, "", ""]
        ],
        columns: w,
        types: Schema.types(:ingest_warnings)
      )

    # a write goes through the writer (a read connection runs SELECTs only)
    :ok =
      Ket.Analytics.update(
        "ket_insert_tokens",
        "inserted_at = {t:DateTime64(3)}",
        {"token = 'old'", %{"t" => DateTime.add(now, -8 * 86_400, :second)}},
        conn: ctx.duck
      )

    assert {:ok, tables} = Janitor.run(now)
    assert "events" in tables and "heatmap_points" in tables

    assert q(ctx.duck, "SELECT retention_days FROM heatmap_points ORDER BY ts", %{}) == [
             [90],
             [30]
           ]

    assert q(ctx.duck, "SELECT count(*) FROM ingest_warnings", %{}) == [[1]]
    assert q(ctx.duck, "SELECT count(*) FROM ket_insert_tokens", %{}) == [[0]]

    # ClickHouse expires rows itself: the janitor does nothing there
    Application.put_env(
      :ket,
      :boot,
      Keyword.put(Application.get_env(:ket, :boot), :analytics_db, :clickhouse)
    )

    assert {:ok, []} = Janitor.run(now)
  end

  test "a daily backup copy through Ket.Analytics; none on ClickHouse", ctx do
    assert {:ok, path} = Ket.Analytics.backup(keep: 1)
    assert Path.dirname(path) == Path.join(ctx.duck_dir, "backups")
    # the job keeps KET_DUCKDB_BACKUPS copies (default 2)
    assert :ok = Backup.perform(%Oban.Job{args: %{}})
    assert :ok = Backup.perform(%Oban.Job{args: %{}})
    assert [_, _] = Path.wildcard(Path.join(Path.dirname(path), "*.duckdb"))
  end
end
