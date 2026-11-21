# I5 (02 §16): enrichment lookups per core. Budgets: UA cache hit <= 2 µs, UA miss <= 500 µs (p99), geo <= 3 µs.
# Not run in CI. A geo miss of the budget on the reference runner makes GeoIP a `ket_native` candidate (R-17, #149).
#
#   cd server && MIX_ENV=test mix run --no-start bench/enrich.exs
#   (Windows: MIX_ENV=test scripts/dmix run --no-start bench/enrich.exs)
#   ... bench/enrich.exs quick                                       # smoke run, numbers meaningless
#
# Env: KET_BENCH_GEOIP_DB (City mmdb; default the MaxMind test fixture, use a real DB-IP City Lite file for
# representative numbers: its tree is far deeper).
alias Ket.Ingest.{Bots, Geo, UA}

quick? = System.argv() == ["quick"]
:erlang.system_flag(:schedulers_online, 1)

{:ok, _} = Application.ensure_all_started([:ua_inspector, :locus])
{:ok, _} = UA.start_link([])

db =
  System.get_env("KET_BENCH_GEOIP_DB") ||
    Path.expand("../test/fixtures/geoip/GeoIP2-City-Test.mmdb", __DIR__)

:ok = :locus.start_loader(:bench_city, db)
{:ok, _} = :locus.await_loader(:bench_city, 60_000)

chrome =
  "Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/120.0.0.0 Safari/537.36"

iphone =
  "Mozilla/5.0 (iPhone; CPU iPhone OS 17_1 like Mac OS X) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/17.1 Mobile/15E148 Safari/604.1"

UA.parse(chrome)

Benchee.run(
  %{
    "ua hit" => fn -> UA.parse(chrome) end,
    # a fresh string each run: the full parse plus one cache insert
    "ua miss" =>
      {fn ua -> UA.parse(ua) end,
       before_each: fn _ -> iphone <> " r/#{System.unique_integer([:positive])}" end},
    "geo" => fn -> Geo.lookup({81, 2, 69, 142}, :bench_city) end,
    "geo miss (private)" => fn -> Geo.lookup({10, 0, 0, 1}, :bench_city) end,
    "bots (cached human UA, no ASN db)" => fn -> Bots.classify(chrome, {81, 2, 69, 142}) end
  },
  time: if(quick?, do: 0.2, else: 5),
  warmup: if(quick?, do: 0.1, else: 2),
  percentiles: [50, 99]
)
