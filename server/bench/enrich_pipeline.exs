# #24 Done-when "Enrichment adds < budget per event" (02 §16: part of I4's <= 15 µs/event edge CPU; the lookups
# themselves are I5, bench/enrich.exs): `Ket.Ingest.Enrich.run/3` over KPK-decoded web batches, one core.
#
#   cd server && MIX_ENV=test mix run --no-start bench/enrich_pipeline.exs
#   (Windows: MIX_ENV=test scripts/dmix run --no-start bench/enrich_pipeline.exs)
#   ... bench/enrich_pipeline.exs quick                              # smoke run, numbers meaningless
#
# Prints µs per event (median, p99) for each batch size. Every event carries the fixture's 12-key web context, a
# `$current_url` with UTM params and a `$referrer`, so promotion, URL parsing and the properties re-encode all run.
# Writes medians and p99 (ns per batch) to $KET_BENCH_OUT as JSON for `mix ket.bench.compare`. The `governance-*`
# entries run the same batches under a governed env (02 §13: blocked names, 3 PII keys hashed in properties and set,
# strict schema), the cost step 8 adds.
Code.ensure_loaded?(Ket.Fixtures.KPK) or
  Code.require_file("../test/support/fixtures/kpk.ex", __DIR__)

alias Ket.Fixtures.KPK
alias Ket.Ingest.{Enrich, EnvConfig}

quick? = System.argv() == ["quick"]
out = System.get_env("KET_BENCH_OUT", "tmp/bench/enrich_pipeline.json")
:erlang.system_flag(:schedulers_online, 1)

# real UA parsing through its cache; no GeoIP database is loaded (bench/enrich.exs measures geo)
{:ok, _} = Application.ensure_all_started([:ua_inspector, :locus])
{:ok, _} = Ket.Ingest.UA.start_link([])

env = Ket.ID.generate("env")

cfg = %{
  EnvConfig.default()
  | store_ip: :truncated,
    device_types: MapSet.new(~w(desktop mobile tablet))
}

governed = %{
  cfg
  | blocked_events: MapSet.new(["spam"]),
    pii: %{"email" => :hash, "$current_url" => :hash, "plan" => :drop},
    pii_key: :crypto.strong_rand_bytes(32),
    strict_schema: true,
    known_events: MapSet.new(["signup"])
}

meta = %{
  env_id: env,
  key_kind: :pk,
  key_id: "key_bench",
  ip: "203.0.113.9",
  user_agent:
    "Mozilla/5.0 (Macintosh; Intel Mac OS X 15_1) AppleWebKit/605.1.15 Version/18.1 Safari/605.1.15",
  received_at: System.os_time(:millisecond),
  ts_offset_ms: 0
}

inputs =
  for n <- [1, 50, 1000], into: %{} do
    events =
      for e <- KPK.web_events(n) do
        Map.update(e, :properties, %{}, fn p ->
          Map.merge(p, %{
            "$current_url" =>
              "https://ket.dev/pricing?utm_source=news&utm_medium=email&gclid=abc",
            "$referrer" => "https://www.google.com/search?q=ket"
          })
        end)
      end

    {:ok, batch} = Ket.Wire.decode(KPK.frame(events))
    {"web-#{n}", {for(ev <- batch.events, do: Tuple.insert_at(ev, 13, false)), n}}
  end

suite =
  Benchee.run(
    %{
      "Enrich.run/3" => fn {events, _n} -> Enrich.run(events, cfg, meta) end,
      "Enrich.run/3 governed" => fn {events, _n} -> Enrich.run(events, governed, meta) end
    },
    inputs: inputs,
    time: if(quick?, do: 0.2, else: 5),
    warmup: if(quick?, do: 0.1, else: 2),
    print: [fancy_config: false]
  )

stats =
  for s <- suite.scenarios, into: %{} do
    st = s.run_time_data.statistics
    {_, n} = inputs[s.input_name]

    IO.puts(
      "#{s.name} #{s.input_name}: #{Float.round(st.median / n / 1000, 2)} µs/event median, " <>
        "#{Float.round(st.percentiles[99] / n / 1000, 2)} µs/event p99"
    )

    key = if s.name == "Enrich.run/3", do: s.input_name, else: "governance-" <> s.input_name
    {key, %{"median" => st.median, "p99" => st.percentiles[99]}}
  end

File.mkdir_p!(Path.dirname(out))
File.write!(out, Jason.encode!(stats))
