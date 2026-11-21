# Native offload candidate: GeoIP lookup (01 §11.4, 10-decisions ADR-47). Budget I5 geo ≤ 3 µs p99 per core (02 §16).
# Moves to ket_native (`maxminddb`, DB read into memory, ResourceArc swap on reload) only if p99 > 3 µs here on the
# reference runner (OD-39) and the NIF version is ≥ 3× faster in this same harness (R-17). Not run in CI.
#
#   cd server && MIX_ENV=test mix run --no-start bench/native/geoip.exs          (or: just bench native)
#   Windows: MIX_ENV=test scripts/dmix run --no-start bench/native/geoip.exs
#   ... geoip.exs quick                                             # smoke run, numbers meaningless
#
# Env: KET_BENCH_GEOIP_DB (a City mmdb; default the MaxMind test fixture; use the image's DB-IP City Lite file,
# /var/lib/ket/geoip/dbip-city-lite.mmdb, for representative numbers: its tree is far deeper). Fixture IPs:
# bench/fixtures/native/fixtures.exs `ips/2`.
Code.require_file("../../../bench/fixtures/native/fixtures.exs", __DIR__)
alias Ket.Bench.NativeFixtures, as: F
alias Ket.Ingest.Geo

:erlang.system_flag(:schedulers_online, 1)
{:ok, _} = Application.ensure_all_started(:locus)

db =
  System.get_env("KET_BENCH_GEOIP_DB") ||
    Path.expand("../../test/fixtures/geoip/GeoIP2-City-Test.mmdb", __DIR__)

:ok = :locus.start_loader(:bench_native_city, db)
{:ok, _} = :locus.await_loader(:bench_native_city, 60_000)

ips = F.ips(1000) |> List.to_tuple()

suite =
  Benchee.run(
    %{"lookup" => fn ip -> Geo.lookup(ip, :bench_native_city) end},
    F.bench_opts(
      inputs: %{
        "city hit" => {81, 2, 69, 142},
        "private miss" => {10, 1, 2, 3},
        "random public" => elem(ips, 500)
      }
    )
  )

# a rotating input over 1000 fixture addresses, so caches inside the reader do not flatter one hot address
rotating =
  Benchee.run(
    %{
      "lookup rotating" =>
        {fn i -> Geo.lookup(elem(ips, i), :bench_native_city) end,
         before_each: fn _ -> :erlang.unique_integer([:positive]) |> rem(1000) end}
    },
    F.bench_opts()
  )

stats = F.write_stats(%{scenarios: suite.scenarios ++ rotating.scenarios}, "geoip")

IO.puts("\nADR-47 GeoIP (I5 geo p99 <= 3 µs):")

for {name, %{"p99" => p99, "median" => med}} <- Enum.sort(stats) do
  verdict =
    if p99 > 3_000, do: "MISS -> candidate for ket_native (#149)", else: "holds -> no move"

  IO.puts(
    "  #{name}: median #{Float.round(med / 1000, 2)} µs, p99 #{Float.round(p99 / 1000, 2)} µs: #{verdict}"
  )
end
