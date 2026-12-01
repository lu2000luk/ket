defmodule Ket.Compliance.CrashKeysTest do
  # Regression (close/final bug a): the DSR finds a crash's attachment objects in the payload exactly as production
  # stores it. The crash pipeline hands the batcher a zstd-compressed WAL payload; `Ket.Ingest.Rows` decompresses
  # it before encoding, so the row holds JSON text, which `:crash_keys` reads. The row here goes through that real
  # path (Rows.encode + insert_encoded), not a hand-written JSON insert, on every backend of the shared suite;
  # Doris (no server in tests) is checked on its Stream Load body.
  use Ket.AnalyticsCase, repo: true

  alias Ket.Compliance.DSR.CH
  alias Ket.Compliance.{ExportSink, Subject}
  alias Ket.Ingest.Rows
  alias Ket.QueryFixture, as: F
  alias Ket.Storage

  @moduletag :tmp_dir

  setup_all do
    fx = F.setup_db()
    on_exit(fn -> F.drop(fx) end)
    %{fx: fx}
  end

  setup %{fx: fx, tmp_dir: dir} do
    Application.put_env(:ket, Ket.Storage, root: dir)
    on_exit(fn -> Application.delete_env(:ket, Ket.Storage) end)

    conn =
      case fx.backend do
        :clickhouse ->
          {:ok, ch} = Ch.start_link(F.conn() ++ [database: fx.db])
          ch

        _ ->
          fx.w
      end

    env_id = Ket.ID.encode("env", Ecto.UUID.dump!(F.env()))
    scope = %{org_id: "org_x", project_id: "prj_x", env_id: env_id}
    %{conn: conn, env_id: env_id, scope: scope}
  end

  defp object(scope, name) do
    key = Storage.key(scope, "attachments", name, nil)
    {:ok, _} = Storage.put(key, "data of #{name}")
    key
  end

  # the WAL entry the crash pipeline (Ket.Crashes.Pipeline.process/2) leaves for the batcher
  defp crash_raw(distinct, dump, payload) do
    zero = <<0::128>>
    now = DateTime.utc_now()

    columns = %{
      ts: now,
      uuid: :crypto.strong_rand_bytes(16),
      issue_id: :crypto.strong_rand_bytes(16),
      fingerprint: :crypto.strong_rand_bytes(16),
      user_id: zero,
      distinct_id: distinct,
      session_id: zero,
      device_id: zero,
      client_id: zero,
      release: "",
      platform: "javascript",
      level: "error",
      priority: 0,
      handled: 0,
      exception_type: "Error",
      message: "boom",
      frames: "[]",
      os: "",
      os_version: "",
      device_model: "",
      app_version: "",
      country_code: "",
      dump_key: dump,
      symbolicated: 0,
      properties: "{}",
      received_at: now,
      retention_days: 90,
      identity_verified: 0
    }

    {:crash_raw,
     %{columns: columns, payload: IO.iodata_to_binary(:zstd.compress(Jason.encode!(payload)))}}
  end

  defp payload(keys),
    do: %{
      "attachments" =>
        Enum.map(keys, &%{"key" => &1, "name" => "a, \"b\" é", "stored" => true}) ++
          [%{"name" => "dropped", "stored" => false}],
      "message" => "naïve é \\ \"quoted\""
    }

  test "a production-written crash row yields its attachment and minidump keys", c do
    mine = for n <- 1..2, do: object(c.scope, "att-#{n}")
    dump = object(c.scope, "dump")
    other = object(c.scope, "other-att")

    entries = [
      crash_raw("u_1", dump, payload(mine)),
      crash_raw("b_1", "", payload([other]))
    ]

    {2, data} = Rows.encode(:crash_occurrences, c.env_id, entries)

    :ok =
      Ket.Analytics.insert_encoded("#{c.fx.db}.crash_occurrences", data,
        columns: Rows.columns(:crash_occurrences),
        conn: c.fx.w,
        settings: Rows.settings(:crash_occurrences)
      )

    subject = %Subject{env_id: c.env_id, app_user_ids: ["u_1"]}
    sink = ExportSink.new()

    try do
      assert {:ok, 3} =
               CH.export_objects([{"crash_occurrences", :crash_keys}], subject, sink,
                 conn: c.conn
               )

      exported = sink.dir |> Path.join("objects") |> File.ls!() |> Enum.join(" ")
      for k <- [dump | mine], do: assert(exported =~ Path.basename(k))
      refute exported =~ "other-att"
    after
      ExportSink.discard(sink)
    end

    assert :ok =
             CH.delete_objects([{"crash_occurrences", :crash_keys}], [subject], conn: c.conn)

    for k <- [dump | mine], do: assert({:error, _} = Storage.get(k))
    assert {:ok, _} = Storage.get(other)
  end

  test "the Doris Stream Load body of a crash row carries the payload as JSON text", c do
    key = Storage.key(c.scope, "attachments", "att-doris", nil)
    Ket.Analytics.put_backend(:doris)

    try do
      {1, body} =
        Rows.encode(:crash_occurrences, c.env_id, [crash_raw("u_1", "", payload([key]))])

      [line] = String.split(body, "\n", trim: true)
      row = Jason.decode!(line)
      json = row |> Map.values() |> Enum.find(&(is_binary(&1) and &1 =~ "attachments"))
      assert [%{"key" => ^key} | _] = Jason.decode!(json)["attachments"]
    after
      Ket.Analytics.put_backend(c.backend)
    end
  end
end
