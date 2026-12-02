defmodule Ket.Analytics.DorisBatcherTest do
  # The WAL → Doris path (11 §7.4) through the real batcher, against the wire-level fakes: strict-mode rejection is
  # bisected down to the bad row, a 5xx is retried with backoff, and a retried batch reuses its labels. async: false:
  # it points the node's analytics backend at Doris and uses the named in-memory WAL log.
  use ExUnit.Case, async: false

  alias Ket.Ingest.{Batcher, Rows}
  alias Ket.IngestWALLogFake, as: Log
  alias Ket.Test.{FakeMySQL, FakeStreamLoad}

  @ts 1_793_000_000_000

  setup do
    boot = Application.get_env(:ket, :boot, [])
    Application.put_env(:ket, :boot, Keyword.put(boot, :analytics_db, :doris))
    on_exit(fn -> Application.put_env(:ket, :boot, boot) end)

    fe =
      FakeMySQL.start(
        handler: fn sql, _ ->
          if sql =~ "DESCRIBE `events`",
            do: {:rows, ~w(Field Type), Enum.map(Rows.columns(:events), &[&1, "x"])},
            else: {:ok, 0, 0}
        end
      )

    sl = FakeStreamLoad.start()

    sql =
      start_supervised!(
        {MyXQL, hostname: "127.0.0.1", port: fe.port, username: "app", password: "pw"}
      )

    start_supervised!({Log, self()})

    test = self()
    id = {__MODULE__, make_ref()}

    :telemetry.attach_many(
      id,
      [[:ket, :ingest, :batcher, :insert], [:ket, :ingest, :batcher, :dropped]],
      fn [_, _, _, kind], m, meta, _ ->
        send(test, {kind, meta.table, meta[:result] || meta[:reason], m.rows})
      end,
      nil
    )

    on_exit(fn -> :telemetry.detach(id) end)

    %{
      fe: fe,
      sl: sl,
      conn: %{sql: sql, http: FakeStreamLoad.http(sl)},
      env: Ket.ID.generate("env")
    }
  end

  defp batcher(conn, opts) do
    opts = [table: :events, log: Log, conn: conn] ++ opts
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

  defp ev(name) do
    {name, @ts, "anon-1", nil, nil, nil, 0, :crypto.strong_rand_bytes(16), "{}", nil, nil, [], [],
     false}
  end

  defp staged(sl) do
    for %{table: "stage_events", rows: rows} <- FakeStreamLoad.loads(sl),
        r <- rows,
        do: r["event"]
  end

  @tag capture_log: true
  test "a row Doris refuses is bisected out; the rest goes in, each half under its own labels",
       ctx do
    FakeStreamLoad.set_reject(ctx.sl, &(&1["event"] == "bad"))
    Log.append(ctx.env, [ev("a"), ev("b"), ev("bad"), ev("c")])
    batcher(ctx.conn, flush_ms: 20)
    await_checkpoint(:ch_events, Log.head())

    assert Enum.sort(staged(ctx.sl)) == ~w(a b c)
    assert_receive {:dropped, :events, :rejected, 1}, 5_000
    # one committed transaction per accepted piece, each with its own label
    labels = FakeMySQL.labels(ctx.fe)
    assert length(labels) >= 2 and labels == Enum.uniq(labels)
  end

  @tag capture_log: true
  test "a 5xx is retried with backoff and loads once", ctx do
    FakeStreamLoad.fail_next(ctx.sl, [503, 502])
    Log.append(ctx.env, [ev("a"), ev("b")])
    batcher(ctx.conn, flush_ms: 20)

    assert_receive {:insert, :events, :error, 2}, 5_000
    assert_receive {:insert, :events, :error, 2}, 5_000
    await_checkpoint(:ch_events, Log.head())
    assert_receive {:insert, :events, :ok, 2}, 5_000
    assert Enum.sort(staged(ctx.sl)) == ~w(a b)
    assert length(FakeMySQL.labels(ctx.fe)) == 1
  end
end
