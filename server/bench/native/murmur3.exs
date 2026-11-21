# Native offload candidate: murmur3 bucketing (01 §11.4, 10-decisions ADR-49). Rule: a 20-line NIF on the normal
# scheduler only if F2 misses (one flag 1.5 µs p50 / 5 µs p99, 05 §15) and the hash is >= 30 % of it. This harness
# times `Ket.Flags.Hash.bucket/3` over fixture units of real length mixes and one-flag evaluations that hash twice
# (rollout + variant split), and prints the hash share of an evaluation. Not run in CI.
#
#   cd server && MIX_ENV=test mix run --no-start bench/native/murmur3.exs     (or: just bench native)
#   Windows: MIX_ENV=test scripts/dmix run --no-start bench/native/murmur3.exs
#   ... murmur3.exs quick                                                   # smoke run
#
# Fixture units: bench/fixtures/native/fixtures.exs `units/2` (app ids, UUID strings, emails, integers).
Code.require_file("../../../bench/fixtures/native/fixtures.exs", __DIR__)
alias Ket.Bench.NativeFixtures, as: F
alias Ket.Flags.{Eval, Hash, Payload}

:erlang.system_flag(:schedulers_online, 1)
units = F.units(1000) |> List.to_tuple()

flag = %{
  id: "flg_bench",
  key: "checkout",
  value_type: "string",
  variants: [%{"key" => "a", "value" => "A"}, %{"key" => "b", "value" => "B"}],
  salt: "salt-checkout",
  version: 1,
  enabled: true,
  off_variant: "a",
  default_serve: %{"rollout" => 50_000, "split" => [["a", 50_000], ["b", 50_000]]},
  rules: [],
  targets: %{},
  prerequisites: [],
  locality: "local"
}

loaded = Eval.load(Payload.build([flag], server: true).payload)
next = fn _ -> elem(units, :erlang.unique_integer([:positive]) |> rem(1000)) end

suite =
  Benchee.run(
    %{
      "bucket" => {fn unit -> Hash.bucket("salt-checkout", "r", unit) end, before_each: next},
      "murmur3 raw" => {fn unit -> Hash.murmur3(unit) end, before_each: next},
      "evaluate_one" =>
        {fn unit -> Eval.evaluate(loaded, "checkout", %{"user" => %{"appId" => unit}}) end,
         before_each: next}
    },
    F.bench_opts()
  )

stats = F.write_stats(suite, "murmur3")
hash = stats["bucket"]
eval = stats["evaluate_one"]
share = 2 * hash["median"] / eval["median"]
f2_miss = eval["median"] > 1_500 or eval["p99"] > 5_000

IO.puts("\nADR-49 murmur3 (move when F2 misses and the hash is >= 30 % of it):")

IO.puts(
  "  bucket median #{Float.round(hash["median"] / 1000, 3)} µs; evaluate_one median #{Float.round(eval["median"] / 1000, 3)} µs, " <>
    "p99 #{Float.round(eval["p99"] / 1000, 3)} µs (F2 #{if f2_miss, do: "MISS", else: "holds"}); two hashes = " <>
    "#{Float.round(share * 100, 1)} % of an evaluation: " <>
    if(f2_miss and share >= 0.3, do: "candidate for ket_native (#149)", else: "no move")
)
