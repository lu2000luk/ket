# R18 (03 §17): `git push` of one changed script (excluding the R9 build): 100 ms p50 / 300 ms p99, ≤ 64 MB per push.
# A 50-script repo; every iteration pushes one new commit that changes one script (new blob, its dir tree, scripts/
# tree, root tree, commit: a 5-object pack) through receive-pack: parse, index, fsck, connectivity, store, the
# git_refs.update Op (CAS, ref log, audit), report-status. The real git client run is the `git-interop` tests.
#
#   cd server && KET_APP_DB_URL=file:/tmp/ket-bench-git/app.db MIX_ENV=test mix run bench/git/push.exs [quick]
#   Windows: KET_APP_DB_URL=file:/tmp/ket-bench-git/app.db MIX_ENV=test scripts/dmix run bench/git/push.exs
#   results (ns) to $KET_BENCH_OUT (default tmp/bench/git/push.json)
Code.require_file("setup.exs", __DIR__)
alias Ket.Bench.Git, as: B
import Ket.GitFixture

ctx = B.start!()
{tree_sha, objs} = B.scripts_tree(50, 2_000)
head = B.push!(ctx, nil, commit(tree_sha, [], "init\n"), objs)
:persistent_term.put(:ket_bench_git_head, head)
known = MapSet.new(objs, &sha/1)

push_one = fn ->
  parent = :persistent_term.get(:ket_bench_git_head)
  n = System.unique_integer([:positive])
  # only s1 changes: the other 49 dirs keep their tree ids, so the pack carries 5 objects
  {root, all} = B.scripts_tree(50, 2_000, "v#{n}")
  c = commit(root, [parent], "change s1 #{n}\n")
  new = B.push!(ctx, parent, c, Enum.reject(all, &MapSet.member?(known, sha(&1))))
  :persistent_term.put(:ket_bench_git_head, new)
end

suite = Benchee.run(%{"push one changed script (50-script repo)" => push_one}, B.opts())
stats = B.write_stats(suite, "push")
IO.puts("\nR18 git push of one changed script (budget 100 ms p50 / 300 ms p99, excl. build):")

for {name, %{"median_ns" => med, "p99_ns" => p99}} <- stats,
    do:
      IO.puts(
        "  #{name}: median #{Float.round(med / 1.0e6, 3)} ms, p99 #{Float.round(p99 / 1.0e6, 3)} ms"
      )
