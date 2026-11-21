# Native offload candidate: ClickHouse result decode for >= 1M-row charts (01 §11.4, 10-decisions ADR-50). Rule: a NIF
# decoder only when a Q row (02 §16) whose insight returns >= 1M rows misses its budget and decode is a large part of
# it. This harness decodes RowBinaryWithNamesAndTypes bodies the way `ch` does for `Ket.CH.Read` (hourly buckets ×
# 200-value breakdown: DateTime, String, UInt64, UInt64, Float64) and prints decode time per 1M rows, to set against
# the failing Q row's budget (e.g. Q1 p50 1 s). Not run in CI.
#
#   cd server && MIX_ENV=test mix run --no-start bench/native/ch_result_decode.exs     (or: just bench native)
#   Windows: MIX_ENV=test scripts/dmix run --no-start bench/native/ch_result_decode.exs
#   ... ch_result_decode.exs quick                                                   # smoke run (100k rows)
#
# Fixture bodies: bench/fixtures/native/fixtures.exs `chart_result/2`, generated at start (not timed).
Code.require_file("../../../bench/fixtures/native/fixtures.exs", __DIR__)
alias Ket.Bench.NativeFixtures, as: F

:erlang.system_flag(:schedulers_online, 1)
sizes = if F.quick?(), do: [10_000, 100_000], else: [100_000, 1_000_000]
inputs = for n <- sizes, into: %{}, do: {"rows-#{n}", F.chart_result(n)}

for {_, {body, n}} <- inputs, do: ^n = length(Ch.RowBinary.decode_rows(body))

suite =
  Benchee.run(
    %{
      "decode_rows" => fn {body, _} -> Ch.RowBinary.decode_rows(body) end,
      "decode_names_and_rows" => fn {body, _} -> Ch.RowBinary.decode_names_and_rows(body) end
    },
    F.bench_opts(inputs: inputs, time: if(F.quick?(), do: 0.05, else: 20))
  )

stats = F.write_stats(suite, "ch_result_decode")

IO.puts("\nADR-50 CH result decode (move when a >= 1M-row Q row misses and decode dominates it):")

for {name, {body, n}} <- Enum.sort(inputs) do
  %{"median" => med, "p99" => p99} = stats["decode_rows/#{name}"]
  per_m = med / n * 1_000_000 / 1_000_000

  IO.puts(
    "  #{name} (#{div(byte_size(body), 1024)} KiB): median #{Float.round(med / 1_000_000, 1)} ms, " <>
      "p99 #{Float.round(p99 / 1_000_000, 1)} ms, #{Float.round(per_m, 1)} ms per 1M rows"
  )
end
