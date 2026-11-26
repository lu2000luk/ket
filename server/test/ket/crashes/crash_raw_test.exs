defmodule Ket.Crashes.CrashRawTest do
  # The whole path against the dev ClickHouse: router → the disk WAL (a crash_raw record) → the crash_occurrences
  # batcher → a fresh database migrated with the real migrations. The WAL log is a named singleton: not async.
  use Ket.RepoCase, async: false

  import Plug.Conn
  import Plug.Test

  alias Ket.Analytics.CH.Migrator
  alias Ket.Crashes.Spool
  alias Ket.Ingest.{Batcher, RateLimit}
  alias Ket.Ingest.WAL.{Disk, Log}
  alias Ket.{Keys, Tenancy}

  @moduletag :tmp_dir
  @moduletag :capture_log
  @path Path.expand("../../../priv/ch/migrations", __DIR__)
  @fixtures Path.expand("../../fixtures/sentry", __DIR__)
  @host System.get_env("KET_DEPS_HOST", "127.0.0.1")
  @conn [hostname: @host, port: 18_123, username: "ket", password: "ket"]
  @pool :a85_ch

  setup_all do
    db = "a85_#{System.unique_integer([:positive])}"
    {:ok, c} = Ch.start_link(@conn)

    Migrator.run(c,
      database: db,
      path: @path,
      canon_fn: "ket_canon_#{db}",
      dict_user: "ket",
      dict_password: "ket"
    )

    GenServer.stop(c)

    on_exit(fn ->
      {:ok, c} = Ch.start_link(@conn)
      Ch.query!(c, "DROP DATABASE IF EXISTS #{db} SYNC")
      Ch.query!(c, "DROP FUNCTION IF EXISTS ket_canon_#{db}")
    end)

    %{db: db}
  end

  setup %{db: db, tmp_dir: dir} do
    start_supervised!(
      {Ch,
       @conn ++ [name: @pool, database: db, settings: [async_insert: 0, wait_end_of_query: 1]]}
    )

    start_supervised!({Log, dir: dir, disk_free: fn _ -> nil end})

    old = Application.get_env(:ket, :ingest)
    Application.put_env(:ket, :ingest, Keyword.merge(old, wal: Disk, wal_dir: dir))
    Spool.reset()
    :ets.delete_all_objects(:ket_ingest_dedup)
    :ets.delete_all_objects(RateLimit.table())

    on_exit(fn ->
      Application.put_env(:ket, :ingest, old)
      Spool.reset()
    end)

    {:ok, org} = Tenancy.create_org(%{slug: "acme", name: "Acme"})
    {:ok, prj} = Tenancy.create_project(%{org_id: org.id, slug: "app", name: "App"})

    {:ok, env} =
      Tenancy.create_environment(%{
        project_id: prj.id,
        slug: "prod",
        name: "P",
        kind: :production,
        settings: %{"consent" => %{"enforcement" => "trust_sdk"}}
      })

    {:ok, pk, _} = Keys.issue(%{kind: :pk, org_id: org.id, env_id: env.id, name: "pk"})
    {:ok, bin} = Ket.ID.decode(env.id, "env")
    %{pk: pk, env_uuid: Ecto.UUID.cast!(bin)}
  end

  defp post_fixture(name, pk) do
    meta = @fixtures |> Path.join(name <> ".json") |> File.read!() |> Jason.decode!()
    q = meta["query"] |> Map.put("sentry_key", pk) |> URI.encode_query()

    conn(:post, meta["path"] <> "?" <> q, File.read!(Path.join(@fixtures, name <> ".body")))
    |> then(fn c ->
      case meta["headers"]["content-encoding"] do
        nil -> c
        enc -> put_req_header(c, "content-encoding", enc)
      end
    end)
    |> KetWeb.PathDispatch.call(KetWeb.PathDispatch.init([]))
  end

  defp head do
    {:ok, head} = Log.subscribe(self())
    head
  end

  defp caught_up(n \\ 200) do
    cond do
      Log.checkpoints()[:ch_crash_occurrences] == head() -> :ok
      n == 0 -> flunk("the crash batcher did not catch up")
      # a background insert: poll (bounded) instead of sleeping for a fixed time
      true -> Process.sleep(25) && caught_up(n - 1)
    end
  end

  defp q(sql), do: Ch.query!(@pool, sql).rows

  test "a Sentry SDK crash reaches crash_occurrences once; the checkpoint follows the insert",
       ctx do
    for name <- ["node-exception", "python-exception"] do
      assert post_fixture(name, ctx.pk).status == 200
    end

    # a retry of the same event_id is not appended again
    assert post_fixture("node-exception", ctx.pk).status == 200

    {:ok, records, :eof} = Log.read_range(:start, :end, 100)
    assert [[{:crash_raw, _}], [{:crash_raw, _}]] = Enum.map(records, &elem(&1, 2))
    # registered by its first start; nothing consumed yet
    batcher =
      start_supervised!({Batcher, table: :crash_occurrences, log: Log, conn: @pool, flush_ms: 20})

    assert is_pid(batcher)
    caught_up()

    rows =
      q("""
      SELECT exception_type, platform, level, handled, release, toString(issue_id), identity_verified,
             JSONExtractString(payload, 'event_id'), toString(properties.environment),
             symbolicated, distinct_id
      FROM crash_occurrences WHERE env_id = '#{ctx.env_uuid}' ORDER BY platform
      """)

    zero = "00000000-0000-0000-0000-000000000000"

    assert [
             ["Error", "node", "error", 1, "app@1.2.3", ^zero, 0, node_id, "staging", 0, "u_123"],
             [
               "RuntimeError",
               "python",
               "error",
               1,
               "app@1.2.3",
               ^zero,
               0,
               py_id,
               "staging",
               0,
               "u_123"
             ]
           ] = rows

    assert node_id =~ ~r/^[0-9a-f-]{36}$/ and py_id != node_id

    [[payload]] =
      q(
        "SELECT payload FROM crash_occurrences WHERE platform = 'node' AND env_id = '#{ctx.env_uuid}'"
      )

    e = Jason.decode!(payload)
    assert [%{"type" => "TypeError"}, %{"type" => "Error"}] = e["exception"]
    assert [%{"name" => "state.json", "size" => 7, "id" => "att_" <> _}] = e["attachments"]
    assert File.read!(Path.join(Spool.dir(), hd(e["attachments"])["id"])) == ~s({"a":1})

    # a restarted batcher resumes at its checkpoint: no row twice
    stop_supervised!({Batcher, :crash_occurrences})
    start_supervised!({Batcher, table: :crash_occurrences, log: Log, conn: @pool, flush_ms: 20})
    assert post_fixture("go-exception", ctx.pk).status == 200
    caught_up()
    assert q("SELECT count() FROM crash_occurrences WHERE env_id = '#{ctx.env_uuid}'") == [[3]]
  end

  test "non-string attachment headers fall back to defaults instead of failing the crash", ctx do
    body =
      Enum.join(
        [
          ~s({"event_id":"0f1e2d3c4b5a69788796a5b4c3d2e1f0"}),
          ~s({"type":"event"}),
          ~s({"exception":{"values":[{"type":"E","value":"x"}]}}),
          ~s({"type":"attachment","length":3,"filename":{},"content_type":[-1],"attachment_type":7}),
          "abc"
        ],
        "\n"
      )

    conn =
      conn(:post, "/i/v1/sentry/api/7/envelope/?sentry_key=#{ctx.pk}", body)
      |> KetWeb.PathDispatch.call(KetWeb.PathDispatch.init([]))

    assert conn.status == 200
    {:ok, [{_, _, [{:crash_raw, rec}]}], :eof} = Log.read_range(:start, :end, 100)

    assert [%{"name" => "", "content_type" => "", "attachment_type" => "event.attachment"}] =
             rec.attachments
  end
end
