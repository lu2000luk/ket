defmodule Ket.Spikes.SI3JsonTest do
  # Spike S-I3 (docs/spikes/S-I1-S-I3.md), functional half: the 02 §7.2 `properties JSON` column fed
  # as JSON text in RowBinary through `ch`. Needs a single ClickHouse 25.8 node:
  #   KET_SPIKE_CH_PORT=19800 mix test --only ch_spike
  use ExUnit.Case, async: true

  alias Ket.Spikes.Identity

  @moduletag :ch_spike

  @host System.get_env("KET_DEPS_HOST", "127.0.0.1")
  @port String.to_integer(System.get_env("KET_SPIKE_CH_PORT", "19800"))
  @types [
    "UUID",
    "DateTime64(3, 'UTC')",
    "LowCardinality(String)",
    "UUID",
    "String",
    "UUID",
    "String",
    "UInt16"
  ]
  @escape [json_type_escape_dots_in_keys: 1]

  setup do
    db = "si3_#{Base.encode16(:crypto.strong_rand_bytes(5), case: :lower)}"
    {:ok, conn} = Ch.start_link(hostname: @host, port: @port, username: "ket", password: "ket")
    Identity.setup!(conn, db)

    on_exit(fn ->
      {:ok, c} = Ch.start_link(hostname: @host, port: @port, username: "ket", password: "ket")
      Ch.query!(c, "DROP DATABASE IF EXISTS #{db} SYNC")
    end)

    %{conn: conn, db: db}
  end

  test "RowBinary JSON text round-trips nested properties; typed subcolumns and the JSON index work",
       %{conn: conn, db: db} do
    props = %{
      "plan" => "pro",
      "n" => 42,
      "f" => 1.5,
      "ok" => true,
      "tags" => ["a", "b"],
      "nested" => %{"x" => %{"y" => "z"}},
      "$ai_conversation_id" => "c1"
    }

    insert!(conn, db, [Jason.encode!(props)])
    assert read(conn, db) == [props]

    assert %{rows: [["z", "Int64", 1]]} =
             Ch.query!(conn, """
             SELECT properties.nested.x.y::String, dynamicType(properties.n),
               (SELECT count() FROM #{db}.events WHERE properties.`$ai_conversation_id`::String = 'c1')
             FROM #{db}.events
             """)

    # nulls and empty objects are not stored: the key disappears
    insert!(conn, db, [~s({"keep":1,"gone":null,"empty":{}})])
    assert Enum.at(read(conn, db, "WHERE properties.keep = 1"), 0) == %{"keep" => 1}
  end

  test "dotted keys without escaping: nested on read, collisions reject the whole batch", %{
    conn: conn,
    db: db
  } do
    insert!(conn, db, [~s({"a.b":1})])
    assert read(conn, db) == [%{"a" => %{"b" => 1}}]

    assert_raise Ch.Error, ~r/Duplicate path found during parsing JSON object: a\.b/, fn ->
      insert!(conn, db, [~s({"ok":1}), ~s({"a.b":1,"a":{"b":2}})])
    end

    assert length(read(conn, db)) == 1
  end

  test "json_type_escape_dots_in_keys = 1 round-trips dotted keys when set on insert and select",
       %{conn: conn, db: db} do
    props = %{
      "a.b" => 1,
      "a" => %{"b" => 2},
      "x.y.z" => "s",
      ".lead" => 1,
      "trail." => 2,
      "a..b" => 3,
      "o" => %{"k.v" => true},
      "$current.url" => "u"
    }

    insert!(conn, db, [Jason.encode!(props)], @escape)
    assert read(conn, db, "", @escape) == [props]

    # stored and addressed as %2E; without the setting on select the escaped form leaks out
    assert %{rows: [[1, 2]]} =
             Ch.query!(conn, "SELECT properties.`a%2Eb`, properties.a.b FROM #{db}.events")

    assert %{"a%2Eb" => 1, "o" => %{"k%2Ev" => true}} = hd(read(conn, db))
  end

  test "escaping is not injective: a literal %2E key reads back as a dot and collides", %{
    conn: conn,
    db: db
  } do
    insert!(conn, db, [~s({"a%2Eb":1})], @escape)
    assert read(conn, db, "", @escape) == [%{"a.b" => 1}]

    assert_raise Ch.Error, ~r/Duplicate path/, fn ->
      insert!(conn, db, [~s({"a%2Eb":1,"a.b":2})], @escape)
    end
  end

  test "duplicate keys are rejected unless type_json_skip_duplicated_paths = 1 (first wins)",
       %{conn: conn, db: db} do
    assert_raise Ch.Error, ~r/Duplicate path found during parsing JSON object: k/, fn ->
      insert!(conn, db, [~s({"k":1,"k":2})])
    end

    insert!(conn, db, [~s({"k":1,"k":2,"a.b":1,"a":{"b":2}})], type_json_skip_duplicated_paths: 1)
    assert read(conn, db) == [%{"k" => 1, "a" => %{"b" => 1}}]
  end

  defp insert!(conn, db, jsons, settings \\ []) do
    env = Ecto.UUID.generate()
    now = DateTime.utc_now()

    rows =
      for json <- jsons do
        [env, now, "$pageview", Ecto.UUID.generate(), "a1", Ecto.UUID.generate(), json, 3650]
      end

    Ch.query!(
      conn,
      "INSERT INTO #{db}.events (env_id, ts, event, uuid, distinct_id, user_id, properties, retention_days) FORMAT RowBinary",
      rows,
      types: @types,
      settings: [input_format_binary_read_json_as_string: 1] ++ settings
    )
  end

  defp read(conn, db, where \\ "", settings \\ []) do
    sql = "SELECT toString(properties) FROM #{db}.events #{where} ORDER BY ts, uuid"
    for [json] <- Ch.query!(conn, sql, [], settings: settings).rows, do: Jason.decode!(json)
  end
end
