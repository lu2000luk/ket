# Spike S-I3 (02 §7.2, §16 I7, §18): events with `properties JSON` inserted as JSON text in RowBinary.
#
#   (single ClickHouse 25.8 node, e.g. the ket-s8-ch container from bench/s_i1_dict.exs)
#   cd server && KET_SPIKE_CH_PORT=19800 mix run --no-start bench/s_i3_json_insert.exs [ROWS]
#   (Windows: scripts/dmix run --no-start bench/s_i3_json_insert.exs ...)
#
# Default 10_000_000 rows in 100k-row batches, 4 concurrent inserts (the Ket.CH.Write pool size).
# Properties are the web fixture's (Ket.Fixtures.KPK) context + properties as JSON text; the batches
# are RowBinary-encoded before the clock starts (the edge pays that, not ClickHouse). Settings:
# input_format_binary_read_json_as_string = 1, json_type_escape_dots_in_keys = 1, insert_deduplicate = 0
# (the batches repeat). Checks: ≥ 500k rows/s (S-I3); batch p99 ≤ 1 s and ≥ 150k rows/s (I7).
for {mod, file} <- [
      {Ket.Spikes.Identity, "spikes/identity.ex"},
      {Ket.Fixtures.KPK, "fixtures/kpk.ex"}
    ],
    not Code.ensure_loaded?(mod),
    do: Code.require_file("../test/support/#{file}", __DIR__)

alias Ket.Fixtures.KPK

{:ok, _} = Application.ensure_all_started(:ch)

rows = String.to_integer(List.first(System.argv(), "10000000"))
batch = min(100_000, rows)
host = System.get_env("KET_DEPS_HOST", "127.0.0.1")
port = String.to_integer(System.get_env("KET_SPIKE_CH_PORT", "19800"))

{:ok, c} =
  Ch.start_link(
    hostname: host,
    port: port,
    username: "ket",
    password: "ket",
    pool_size: 4,
    timeout: 600_000
  )

db = "si3_bench"

Ch.query!(c, "DROP DATABASE IF EXISTS #{db} SYNC")
Ket.Spikes.Identity.setup!(c, db)

cols =
  ~w(env_id ts event uuid distinct_id user_id anonymous_id session_id os browser url host pathname properties received_at retention_days)

types =
  [
    "UUID",
    "DateTime64(3, 'UTC')",
    "LowCardinality(String)",
    "UUID",
    "String",
    "UUID",
    "String",
    "UUID"
  ] ++
    [
      "LowCardinality(String)",
      "LowCardinality(String)",
      "String",
      "LowCardinality(String)",
      "String",
      "String"
    ] ++
    ["DateTime64(3, 'UTC')", "UInt16"]

events = List.to_tuple(KPK.web_events(1000))

jsons =
  List.to_tuple(
    for e <- Tuple.to_list(events),
        do: Jason.encode!(KPK.json(Map.merge(e.context || %{}, e.properties)))
  )

env = :crypto.strong_rand_bytes(16)

blocks =
  for b <- 0..min(9, div(rows - 1, batch)) do
    for i <- 0..(batch - 1) do
      e = elem(events, rem(i, 1000))
      ts = DateTime.from_unix!(e.ts + b * 1000 + i, :millisecond)
      props = elem(jsons, rem(i, 1000))
      user = :crypto.hash(:md5, [env, "a", Integer.to_string(rem(i, 5000))])

      [
        env,
        ts,
        e.event,
        :crypto.strong_rand_bytes(16),
        "a#{rem(i, 5000)}",
        user,
        "a#{rem(i, 5000)}",
        e.session_id,
        "Mac OS X",
        "Chrome",
        "https://ket.example/dashboard",
        "ket.example",
        "/dashboard",
        props,
        ts,
        3650
      ]
    end
    |> Ch.RowBinary.encode_rows(types)
    |> IO.iodata_to_binary()
  end

IO.puts(
  "#{length(blocks)} distinct #{batch}-row blocks, #{div(Enum.sum(Enum.map(blocks, &byte_size/1)), length(blocks) * batch)} B/row RowBinary"
)

sql = "INSERT INTO #{db}.events (#{Enum.join(cols, ", ")}) FORMAT RowBinary"

settings = [
  input_format_binary_read_json_as_string: 1,
  json_type_escape_dots_in_keys: 1,
  insert_deduplicate: 0
]

n = div(rows, batch)

{total_us, lat} =
  :timer.tc(fn ->
    0..(n - 1)//1
    |> Task.async_stream(
      fn k ->
        block = Enum.at(blocks, rem(k, length(blocks)))
        elem(:timer.tc(fn -> Ch.query!(c, sql, block, encode: false, settings: settings) end), 0)
      end,
      max_concurrency: 4,
      timeout: :infinity,
      ordered: false
    )
    |> Enum.map(fn {:ok, us} -> us end)
  end)

sorted = Enum.sort(lat)
p = fn q -> div(Enum.at(sorted, max(0, ceil(length(sorted) * q) - 1)), 1000) end
rate = round(n * batch / (total_us / 1_000_000))
count = hd(hd(Ch.query!(c, "SELECT count() FROM #{db}.events").rows))

IO.puts("""
#{n * batch} rows (#{count} in table) in #{div(total_us, 1000)} ms: #{rate} rows/s; batch p50 #{p.(0.5)} ms, p99 #{p.(0.99)} ms
#{if rate >= 500_000, do: "PASS", else: "FAIL"} ≥ 500k rows/s (S-I3)
#{if p.(0.99) <= 1000 and rate >= 150_000, do: "PASS", else: "FAIL"} I7: batch p99 ≤ 1 s and ≥ 150k rows/s
""")

Ch.query!(c, "DROP DATABASE IF EXISTS #{db} SYNC")
