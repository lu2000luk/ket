# Spike S8 (01 §14, 02 §8.4 / §18): the literal-mapping squash on the 3-replica cluster.
#
#   docker compose -f deploy/compose/ch-cluster.yml up -d --wait
#   cd server && mix run --no-start bench/s8_squash.exs [ROWS] [MERGES] [mutation|lightweight]
#   (Windows: scripts/dmix run --no-start bench/s8_squash.exs ...)
#
# Defaults are ds-1b: 1_000_000_000 events, 2_000_000 merges, mode mutation. `lightweight` creates
# the table with block number/offset columns and squashes with `UPDATE … SET` (patch parts, beta on 25.8).
# Checks (02 §18): squash ≤ 1 h CH time, read p99 regression ≤ 20 %, ≤ 1 statement per partition,
# replicas identical. Reports write amplification from system.part_log.
Code.ensure_loaded?(Ket.Spikes.Identity) or
  Code.require_file("../test/support/spikes/identity.ex", __DIR__)

alias Ket.Spikes.Identity

{:ok, _} = Application.ensure_all_started(:ch)

[rows, merges, mode] =
  case System.argv() do
    [] -> [1_000_000_000, 2_000_000, "mutation"]
    [r, m] -> [String.to_integer(r), String.to_integer(m), "mutation"]
    [r, m, mode] -> [String.to_integer(r), String.to_integer(m), mode]
  end

mode = String.to_existing_atom(mode)
envs = 4
merge_every = 5
users = div(merges * merge_every, envs)

rows >= 2 * envs * users or
  raise "ROWS must be ≥ 2 × MERGES × #{merge_every} so every person has both ids"

host = System.get_env("KET_DEPS_HOST", "127.0.0.1")

conn = fn port ->
  elem(
    Ch.start_link(
      hostname: host,
      port: port,
      username: "ket",
      password: "ket",
      timeout: 3_600_000
    ),
    1
  )
end

[c1, c2, _] = conns = Enum.map(19_123..19_125, conn)
db = "s8_bench"
one = fn c, sql -> hd(hd(Ch.query!(c, sql).rows)) end

sync = fn ->
  for c <- conns,
      t <- ["events", "user_id_overrides"],
      do: Ch.query!(c, "SYSTEM SYNC REPLICA #{db}.#{t}")
end

Ch.query!(c1, "DROP DATABASE IF EXISTS #{db} ON CLUSTER ket_cluster SYNC")
Identity.setup!(c1, db, cluster: "ket_cluster", lightweight: mode == :lightweight)

{gen_us, :ok} =
  :timer.tc(fn ->
    Identity.generate!(c1, db, rows: rows, envs: envs, users: users, merge_every: merge_every)
  end)

sync.()

IO.puts(
  "generated #{rows} events, #{one.(c1, "SELECT count() FROM #{db}.user_id_overrides")} overrides in #{div(gen_us, 1_000_000)} s"
)

table_bytes =
  one.(
    c1,
    "SELECT sum(bytes_on_disk) FROM system.parts WHERE database = '#{db}' AND table = 'events' AND active"
  )

expected = Identity.checksum(c1, db, canonical: true)

# read probe on another replica than the one issuing the squash
read_sql = """
SELECT uniq(user_id) FROM #{db}.events
WHERE env_id = reinterpretAsUUID(sipHash128('env', 0)) AND event = '$pageview'
  AND ts >= '2026-09-01' AND ts < '2026-10-01'
"""

probe = fn c, n -> for _ <- 1..n, do: elem(:timer.tc(fn -> Ch.query!(c, read_sql) end), 0) end
p99 = fn us -> us |> Enum.sort() |> Enum.at(max(0, ceil(length(us) * 0.99) - 1)) |> div(1000) end
base = probe.(c2, 50)

to_change =
  one.(
    c1,
    "SELECT count() FROM #{db}.events WHERE user_id IN (SELECT from_user_id FROM #{db}.user_id_overrides)"
  )

t0 = one.(c1, "SELECT now64(6)")
parent = self()

loop = fn c, loop ->
  receive do
    :stop -> send(parent, :stopped)
  after
    0 -> send(parent, {:lat, hd(probe.(c, 1))}) && loop.(c, loop)
  end
end

reader = spawn(fn -> loop.(conn.(19_124), loop) end)
result = Identity.squash!(c1, db, cluster: "ket_cluster", mode: mode, replicas: conns)
send(reader, :stop)
receive do: (:stopped -> :ok)
# reads while the squash ran, then 50 more with its result in place (patch parts still unmerged)
during =
  Stream.repeatedly(fn ->
    receive do
      {:lat, us} -> us
    after
      0 -> nil
    end
  end)
  |> Enum.take_while(& &1)

during = during ++ probe.(c2, 50)
sync.()

for c <- conns, do: Ch.query!(c, "SYSTEM FLUSH LOGS")

work =
  for c <- conns do
    Ch.query!(
      c,
      """
      SELECT hostName(), count(), sum(duration_ms), sum(ProfileEvents['WriteBufferFromFileDescriptorWriteBytes']), sum(size_in_bytes)
      FROM system.part_log
      WHERE database = {d:String} AND table = 'events' AND event_time_microseconds >= {t:DateTime64(6)}
        AND event_type IN ('MutatePart', 'NewPart', 'DownloadPart')
      """,
      %{"d" => db, "t" => t0}
    ).rows
    |> hd()
  end

sums = for c <- conns, do: Identity.checksum(c, db)
consistent = Enum.all?(sums, &(&1 == expected))

IO.puts("""

mode #{mode}: #{result.overrides} overrides, #{length(result.partitions)} partitions, #{result.statements} statements
discover #{result.discover_ms} ms, squash until done on all replicas #{result.squash_ms} ms
table #{div(table_bytes, 1_048_576)} MiB on disk, #{rows} rows; rows rewritten to a canonical id: #{to_change}
""")

for [host, parts, ms, written, size] <- work do
  IO.puts(
    "  #{host}: #{parts} parts written in #{ms} ms CH time, #{div(written, 1_048_576)} MiB written " <>
      "(#{Float.round(written / max(table_bytes, 1), 3)}× table, #{div(written, max(to_change, 1))} B per changed row), " <>
      "new part size #{div(size, 1_048_576)} MiB"
  )
end

max_ch_s = work |> Enum.map(fn [_, _, ms, _, _] -> ms end) |> Enum.max() |> div(1000)
regression = (p99.(during) - p99.(base)) / max(p99.(base), 1)

IO.puts("""

read p99 before #{p99.(base)} ms, during/after #{p99.(during)} ms (#{round(regression * 100)} %)
#{if max_ch_s <= 3600, do: "PASS", else: "FAIL"} squash ≤ 1 h CH time (#{max_ch_s} s on the busiest replica)
#{if regression <= 0.2, do: "PASS", else: "FAIL"} read p99 regression ≤ 20 %
#{if result.statements == length(result.partitions), do: "PASS", else: "FAIL"} ≤ 1 statement per partition (#{result.statements} for #{length(result.partitions)})
#{if consistent, do: "PASS", else: "FAIL"} all replicas equal the expected canonical checksum
""")

Ch.query!(c1, "DROP DATABASE IF EXISTS #{db} ON CLUSTER ket_cluster SYNC")
