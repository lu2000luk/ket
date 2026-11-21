# Native offload candidate: git pack index / delta resolve (01 §11.4, 03 §21, 10-decisions ADR-51). Rule: `gix-pack`
# in ket_native only if R18 (`git push` of one changed script, 100 ms p50 / 300 ms p99 excl. the build) misses.
# `Ket.Git` lands with roadmap #158; until then this harness times the work an Elixir indexer cannot avoid on a
# received pack (entry headers, `:zlib` inflate, SHA-1 of every object), the floor of any `Ket.Git` pack path. Once
# `Ket.Git.Pack.index/1` exists, it is timed on the same packs as well. Not run in CI.
#
#   cd server && MIX_ENV=test mix run --no-start bench/native/git_pack.exs     (or: just bench native)
#   Windows: MIX_ENV=test scripts/dmix run --no-start bench/native/git_pack.exs
#   ... git_pack.exs quick                                                   # smoke run
#
# Fixture packs: bench/fixtures/native/fixtures.exs `git_pack/2` (undeltified script-sized blobs): 1 object (the R18
# push) and 500 objects (an initial push of a large project).
Code.require_file("../../../bench/fixtures/native/fixtures.exs", __DIR__)
alias Ket.Bench.NativeFixtures, as: F

defmodule GitPackBench do
  @moduledoc false
  import Bitwise

  # walks every entry: header varint, inflate to the object, object id; the floor of `index-pack` work
  def index(<<"PACK", 2::32, count::32, _::binary>> = pack, entries) do
    ends = Enum.map(tl(entries), fn {_, off, _} -> off end) ++ [byte_size(pack) - 20]

    idx =
      for {{sha, off, size}, next} <- Enum.zip(entries, ends) do
        # the fixtures are blobs (type 3)
        {3, ^size, hdr} = header(binary_part(pack, off, min(10, next - off)))
        obj = :zlib.uncompress(binary_part(pack, off + hdr, next - off - hdr))

        ^sha =
          :crypto.hash(:sha, ["blob ", Integer.to_string(size), 0, obj])
          |> Base.encode16(case: :lower)

        {sha, off}
      end

    ^count = length(idx)
    idx
  end

  defp header(<<0::1, type::3, low::4, _::binary>>), do: {type, low, 1}

  defp header(<<1::1, type::3, low::4, rest::binary>>) do
    {size, used} = size(rest, low, 4, 1)
    {type, size, used}
  end

  defp size(<<more::1, b::7, rest::binary>>, acc, shift, used) do
    acc = acc ||| b <<< shift
    if more == 0, do: {acc, used + 1}, else: size(rest, acc, shift + 7, used + 1)
  end
end

:erlang.system_flag(:schedulers_online, 1)
inputs = for n <- [1, 500], into: %{}, do: {"objects-#{n}", F.git_pack(n)}

for {_, {pack, idx}} <- inputs,
    do: length(GitPackBench.index(pack, idx)) == length(idx) || raise("bad fixture")

jobs =
  %{"index floor (inflate + sha1)" => fn {pack, idx} -> GitPackBench.index(pack, idx) end}
  |> then(fn jobs ->
    # shortcut: Ket.Git.Pack.index/1 is the expected #158 entry point; adjust the call when that module lands.
    if Code.ensure_loaded?(Ket.Git.Pack) and function_exported?(Ket.Git.Pack, :index, 1),
      do:
        Map.put(jobs, "Ket.Git.Pack.index/1", fn {pack, _} ->
          apply(Ket.Git.Pack, :index, [pack])
        end),
      else: jobs
  end)

suite = Benchee.run(jobs, F.bench_opts(inputs: inputs))
stats = F.write_stats(suite, "git_pack")

IO.puts(
  "\nADR-51 git pack (move when R18 misses: 100 ms p50 / 300 ms p99 for a one-script push):"
)

for {name, %{"median" => med, "p99" => p99}} <- Enum.sort(stats) do
  IO.puts(
    "  #{name}: median #{Float.round(med / 1_000_000, 3)} ms, p99 #{Float.round(p99 / 1_000_000, 3)} ms"
  )
end

IO.puts(
  "  The one-object floor is part of R18; a miss there with this floor >= 30 % of it makes gix-pack a candidate (#149)."
)
