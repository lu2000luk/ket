# R17 (03 §17): git ref advertisement with 200 refs: 10 ms p50 / 50 ms p99. Times `info/refs?service=git-receive-pack`
# (v0 advertisement) and a v2 `ls-refs` (symrefs, peel), each including Basic auth with a PAT, in process.
#
#   cd server && KET_APP_DB_URL=file:/tmp/ket-bench-git/app.db MIX_ENV=test mix run bench/git/advertise.exs [quick]
#   Windows: KET_APP_DB_URL=file:/tmp/ket-bench-git/app.db MIX_ENV=test scripts/dmix run bench/git/advertise.exs
#   results (ns) to $KET_BENCH_OUT (default tmp/bench/git/advertise.json)
Code.require_file("setup.exs", __DIR__)
alias Ket.Bench.Git, as: B
import Ket.GitFixture

ctx = B.start!()
{tree_sha, objs} = B.scripts_tree(1, 100)
c = commit(tree_sha, [], "init\n")
head = B.push!(ctx, nil, c, objs)
repo = Ket.Git.Store.repo(ctx.prj.id)
for i <- 1..199, do: :ok = Ket.Git.Store.cas(repo, "refs/heads/feature/b#{i}", nil, head, "bench")

suite =
  Benchee.run(
    %{
      "info/refs receive-pack (200 refs)" => fn ->
        B.req(ctx, :get, "/info/refs?service=git-receive-pack", "")
      end,
      "ls-refs v2 (200 refs)" => fn -> B.req(ctx, :post, "/git-upload-pack", B.ls_refs_body()) end
    },
    B.opts()
  )

stats = B.write_stats(suite, "advertise")
IO.puts("\nR17 git ref advertisement (budget 10 ms p50 / 50 ms p99):")

for {name, %{"median_ns" => med, "p99_ns" => p99}} <- Enum.sort(stats),
    do:
      IO.puts(
        "  #{name}: median #{Float.round(med / 1.0e6, 3)} ms, p99 #{Float.round(p99 / 1.0e6, 3)} ms"
      )
