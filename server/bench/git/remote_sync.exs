# R20 (03 §17): linked remote, webhook → new commit imported (excluding the build): 5 s p50. Times one
# `Ket.Scripts.GitRemotes.sync/2` (what the webhook's `Ket.Scripts.Jobs.SyncRemote` runs) after a new commit on a
# local bare repo served over smart HTTP v2 by `git upload-pack` (`Ket.Test.FakeGitRemote`): ls-refs, a depth-1
# fetch of a 50-script tree under `ket/`, the subtree import and the env-branch move. Builds are
# `Ket.Test.FakeBuilder` (test config), so the number is Ket's own work plus the local git host. Needs `git`.
#
#   cd server && KET_APP_DB_URL=file:/tmp/ket-bench-git/app.db MIX_ENV=test mix run bench/git/remote_sync.exs [quick]
#   Windows: KET_APP_DB_URL=file:/tmp/ket-bench-git/app.db MIX_ENV=test scripts/dmix run bench/git/remote_sync.exs
#   results (ns) to $KET_BENCH_OUT (default tmp/bench/git/remote_sync.json)
Code.require_file("setup.exs", __DIR__)
alias Ket.Bench.Git, as: B
alias Ket.Test.FakeGitRemote, as: Fake

System.find_executable("git") || raise "the R20 harness needs the git binary"
ctx = B.start!()
root = Path.join(System.tmp_dir!(), "ket-bench-remote-#{System.unique_integer([:positive])}")
File.mkdir_p!(root)
Application.put_env(:ket, Ket.Git.Client, allow_http: true, allow_hosts: ["127.0.0.1"])

{:ok, _} =
  Ket.Tenancy.create_environment(%{
    project_id: ctx.prj.id,
    slug: "dev",
    name: "dev",
    kind: :development
  })

{:ok, _} =
  Ket.Tenancy.create_environment(%{
    project_id: ctx.prj.id,
    slug: "production",
    name: "production",
    kind: :production
  })

m =
  Ket.Repo.insert!(%Ket.Tenancy.Member{
    email: "remote-#{System.unique_integer([:positive])}@example.com"
  })

Ket.Repo.insert!(%Ket.Tenancy.Membership{org_id: ctx.org.id, member_id: m.id, role: "admin"})
admin = %Ket.Actor{kind: :member, id: m.id, org_id: ctx.org.id}

work = Fake.repo!(root, "app.git")

files =
  Map.new(
    1..50,
    &{"ket/scripts/s#{&1}/index.ts", "// s#{&1}\n" <> String.duplicate("x", 2_000) <> "\n"}
  )

Fake.commit!(work, "main", Map.put(files, "README.md", "app\n"))

{:ok, bandit} =
  Bandit.start_link(plug: {Fake, root: root}, port: 0, ip: :loopback, startup_log: false)

{:ok, {_, port}} = ThousandIsland.listener_info(bandit)

{:ok, r} =
  Ket.Ops.run("git_remotes.create", admin, %{
    project_id: ctx.prj.id,
    url: "http://127.0.0.1:#{port}/app.git",
    kind: "github",
    path_prefix: "ket",
    branch_map: [%{remote: "main", local: "env/dev"}],
    auto_deploy: "stable",
    webhook: false,
    sync: false
  })

{:ok, %{status: "ok"}} = Ket.Scripts.GitRemotes.sync(r.id, "webhook")
counter = :counters.new(1, [])

suite =
  Benchee.run(
    %{
      "sync: one changed script of 50 (depth-1 fetch + import + env branch)" =>
        {fn _ ->
           {:ok, %{status: "ok", branches: [%{status: "ok"}]}} =
             Ket.Scripts.GitRemotes.sync(r.id, "webhook")
         end,
         before_each: fn _ ->
           :counters.add(counter, 1, 1)
           n = :counters.get(counter, 1)
           Fake.commit!(work, "main", %{"ket/scripts/s1/index.ts" => "// s1 #{n}\n"})
         end}
    },
    B.opts()
  )

stats = B.write_stats(suite, "remote_sync")
IO.puts("\nR20 linked remote sync, excluding the build (budget 5 s p50):")

for {name, %{"median_ns" => med, "p99_ns" => p99}} <- Enum.sort(stats),
    do:
      IO.puts(
        "  #{name}: median #{Float.round(med / 1.0e6, 1)} ms, p99 #{Float.round(p99 / 1.0e6, 1)} ms"
      )

File.rm_rf(root)
