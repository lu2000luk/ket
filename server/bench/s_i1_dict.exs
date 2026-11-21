# Spike S-I1 (02 §7.1, §8 risks, §10.8, §18): override dictionary memory and `ket_canon` cost.
#
#   docker run -d --name ket-s8-ch -p 127.0.0.1:19800:8123 -e CLICKHOUSE_USER=ket -e CLICKHOUSE_PASSWORD=ket \
#     --ulimit nofile=262144:262144 clickhouse/clickhouse-server:25.8.33.6
#   cd server && KET_SPIKE_CH_PORT=19800 mix run --no-start bench/s_i1_dict.exs [OVERRIDES] [EVENTS]
#   (Windows: scripts/dmix run --no-start bench/s_i1_dict.exs ...)
#
# Defaults 5_000_000 overrides, 300_000_000 events. For each layout (`user_id_overrides_latest`
# source, the S-I1 fix): full load time, bytes_allocated, one incremental refresh after 1 % new
# versions, and `uniq(ket_canon(user_id))` vs `uniq(user_id)` over all events (median of 5, CPU
# time from system.query_log). Checks: memory ≤ 600 MB (02 §18) and ≤ 512 MiB (02 §8 budget);
# ket_canon ≤ 30 ns/row CPU (02 §10.8 estimate). The Q3 funnel check itself is bench/query_fixtures.
Code.ensure_loaded?(Ket.Spikes.Identity) or
  Code.require_file("../test/support/spikes/identity.ex", __DIR__)

alias Ket.Spikes.Identity

{:ok, _} = Application.ensure_all_started(:ch)

[overrides, rows] =
  case System.argv() do
    [] -> [5_000_000, 300_000_000]
    [o, r] -> [String.to_integer(o), String.to_integer(r)]
  end

envs = 4
users = div(overrides, envs)
rows >= 2 * overrides or raise "EVENTS must be ≥ 2 × OVERRIDES"

host = System.get_env("KET_DEPS_HOST", "127.0.0.1")
port = String.to_integer(System.get_env("KET_SPIKE_CH_PORT", "19800"))

{:ok, c} =
  Ch.start_link(hostname: host, port: port, username: "ket", password: "ket", timeout: 3_600_000)

db = "si1_bench"
one = fn sql -> hd(hd(Ch.query!(c, sql).rows)) end

Ch.query!(c, "DROP DATABASE IF EXISTS #{db} SYNC")
Identity.setup!(c, db)
# every person merged (merge_every 1): half of each person's events carry the anonymous id
{gen_us, :ok} =
  :timer.tc(fn ->
    Identity.generate!(c, db, rows: rows, envs: envs, users: users, merge_every: 1)
  end)

IO.puts(
  "generated #{rows} events, #{one.("SELECT count() FROM #{db}.user_id_overrides")} overrides in #{div(gen_us, 1_000_000)} s\n"
)

timed = fn sql ->
  id = "si1-#{System.unique_integer([:positive])}"
  Ch.query!(c, sql, [], settings: [query_id: id])
  Ch.query!(c, "SYSTEM FLUSH LOGS")

  hd(
    Ch.query!(
      c,
      "SELECT query_duration_ms, ProfileEvents['UserTimeMicroseconds'] FROM system.query_log WHERE query_id = {id:String} AND type = 'QueryFinish'",
      %{"id" => id}
    ).rows
  )
end

median = fn runs -> runs |> Enum.sort() |> Enum.at(div(length(runs), 2)) end
plain = for _ <- 1..5, do: timed.("SELECT uniq(user_id) FROM #{db}.events")

for layout <- [:complex_key_hashed, :hashed_array, :env_hashed_array] do
  name = "d_#{layout}"
  Identity.dictionary!(c, db, name, layout: layout, lifetime: {1, 1}, update_lag: 1)
  {load_us, _} = :timer.tc(fn -> Ch.query!(c, "SYSTEM RELOAD DICTIONARY #{db}.#{name}") end)

  [bytes, count, type] =
    hd(
      Ch.query!(
        c,
        "SELECT bytes_allocated, element_count, type FROM system.dictionaries WHERE database = '#{db}' AND name = '#{name}'"
      ).rows
    )

  # incremental refresh: 1 % of the keys get a new version
  Ch.query!(c, """
  INSERT INTO #{db}.user_id_overrides
  SELECT env_id, from_user_id, to_user_id, from_distinct_id, reason, version + 1, squashed, is_deleted, now64(3)
  FROM #{db}.user_id_overrides WHERE cityHash64(from_user_id) % 100 = 0
  """)

  t = one.("SELECT now()")
  status = "FROM system.dictionaries WHERE database = '#{db}' AND name = '#{name}'"

  Enum.find(
    Stream.repeatedly(fn ->
      Process.sleep(500) && one.("SELECT loading_start_time > '#{t}' #{status}")
    end),
    &(&1 == 1)
  )

  Process.sleep(2_000)
  refresh_s = one.("SELECT loading_duration #{status}")

  # time ket_canon against a dictionary that does not refresh in the background
  Ch.query!(c, "DROP DICTIONARY #{db}.#{name}")
  Identity.dictionary!(c, db, name, layout: layout, lifetime: {86_400, 86_400})
  Ch.query!(c, "SYSTEM RELOAD DICTIONARY #{db}.#{name}")

  {args, key, call} =
    if layout == :env_hashed_array,
      do: {"(e, u)", "(e, u)", "ket_canon_bench(env_id, user_id)"},
      else: {"(u)", "tuple(u)", "ket_canon_bench(user_id)"}

  Ch.query!(c, "DROP FUNCTION IF EXISTS ket_canon_bench")

  Ch.query!(
    c,
    "CREATE FUNCTION ket_canon_bench AS #{args} -> dictGetOrDefault('#{db}.#{name}', 'to_user_id', #{key}, u)"
  )

  canon = for _ <- 1..5, do: timed.("SELECT uniq(#{call}) FROM #{db}.events")
  [[wall_p, cpu_p], [wall_c, cpu_c]] = [median.(plain), median.(canon)]
  ns_row = (cpu_c - cpu_p) * 1000 / rows

  IO.puts("""
  #{layout} (#{type}): #{count} keys, #{Float.round(bytes / 1_048_576, 1)} MiB (#{div(bytes, max(count, 1))} B/key), full load #{div(load_us, 1000)} ms, incremental refresh #{Float.round(refresh_s, 3)} s
    uniq(user_id) #{wall_p} ms wall / #{div(cpu_p, 1000)} ms CPU; uniq(ket_canon) #{wall_c} ms wall / #{div(cpu_c, 1000)} ms CPU; #{Float.round(ns_row, 1)} ns/row CPU
    #{if bytes <= 600_000_000, do: "PASS", else: "FAIL"} memory ≤ 600 MB; #{if bytes <= 536_870_912, do: "PASS", else: "FAIL"} ≤ 512 MiB budget; #{if ns_row <= 30, do: "PASS", else: "FAIL"} ket_canon ≤ 30 ns/row
  """)

  Ch.query!(c, "DROP DICTIONARY #{db}.#{name}")
end

Ch.query!(c, "DROP FUNCTION IF EXISTS ket_canon_bench")
Ch.query!(c, "DROP DATABASE IF EXISTS #{db} SYNC")
