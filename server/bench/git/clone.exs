# R19 (03 §17): `git clone` of a 50-script / 5 MB repo: 0.5 s p50 / 2 s p99, ≤ 64 MB. Times the v2 `fetch` (want HEAD,
# done) through upload-pack: the walk, the no-delta pack of stored deflated objects, side-band framing. Run with
# `memory_time` so the peak per clone shows next to the 64 MB budget.
#
#   cd server && KET_APP_DB_URL=file:/tmp/ket-bench-git/app.db MIX_ENV=test mix run bench/git/clone.exs [quick]
#   Windows: KET_APP_DB_URL=file:/tmp/ket-bench-git/app.db MIX_ENV=test scripts/dmix run bench/git/clone.exs
#   results (ns) to $KET_BENCH_OUT (default tmp/bench/git/clone.json)
Code.require_file("setup.exs", __DIR__)
alias Ket.Bench.Git, as: B
import Ket.GitFixture

ctx = B.start!()

# 50 scripts of 100 KB: 5 MB of source (repetitive, so the stored deflated objects are small; the walk, the row reads
# and the side-band framing are what is timed)
{tree_sha, objs} = B.scripts_tree(50, 100_000)
head = B.push!(ctx, nil, commit(tree_sha, [], "init\n"), objs)
body = B.fetch_body(head)

suite =
  Benchee.run(
    %{"clone 50 scripts / 5 MB" => fn -> B.req(ctx, :post, "/git-upload-pack", body) end},
    B.opts()
  )

stats = B.write_stats(suite, "clone")
IO.puts("\nR19 git clone of a 50-script / 5 MB repo (budget 0.5 s p50 / 2 s p99):")

for {name, %{"median_ns" => med, "p99_ns" => p99}} <- stats,
    do:
      IO.puts(
        "  #{name}: median #{Float.round(med / 1.0e6, 3)} ms, p99 #{Float.round(p99 / 1.0e6, 3)} ms"
      )
