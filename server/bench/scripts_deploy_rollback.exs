# Roadmap #52 gate (03 §9.5, §17): deploy → rollback live on every node in ≤ 2 s p99. Builds two versions of a script
# through the real pipeline (esbuild, a sandbox workerd for the manifest; no npm imports, so no esm.sh), then times
# `scripts.rollback` and `scripts.deploy` as the Op caller sees them: commit, registry installed on every node,
# prewarm of the version on its top-2 processes done. Also checks each swap by invoking the live version.
#
#   cd server && KET_APP_DB_URL=file:/tmp/ket-bench-dr/app.db MIX_ENV=test mix run bench/scripts_deploy_rollback.exs
#   Windows: KET_APP_DB_URL=file:/tmp/ket-bench-dr/app.db MIX_ENV=test scripts/dmix run bench/scripts_deploy_rollback.exs
#   KET_BENCH_SWAPS=200 (default 100), KET_WORKERD_PROCS=4 (default 2); results (ns) to $KET_BENCH_OUT
alias Ket.{Actor, Ops, Repo, Tenancy}
alias Ket.Scripts.{Build, Runtime, Store, Version}

swaps = String.to_integer(System.get_env("KET_BENCH_SWAPS", "100"))
procs = System.get_env("KET_WORKERD_PROCS", "2")
out = System.get_env("KET_BENCH_OUT", "tmp/bench/scripts_deploy_rollback.json")

:persistent_term.get({Repo, :impl}, nil) || raise "set KET_APP_DB_URL so the app starts its repo"
dir = Path.join(System.tmp_dir!(), "ket-bench-dr-#{System.unique_integer([:positive])}")
File.mkdir_p!(Path.join(dir, "rt"))
File.chmod!(Path.join(dir, "rt"), 0o700)
Application.put_env(:ket, Ket.Storage, root: Path.join(dir, "objects"))

{:ok, boot} =
  Ket.Config.from_env(%{
    "KET_WORKERD_PROCS" => procs,
    "KET_SCRIPTS_SANDBOX_PROCS" => "1",
    "KET_WORKERD_MODE" => "nocgroup"
  })

{:ok, _} = Runtime.start_link(Keyword.put(boot, :runtime_dir, Path.join(dir, "rt")))
{:ok, _} = Ket.Scripts.Dispatch.start_link(boot)
Stream.repeatedly(fn -> Process.sleep(50) && Runtime.check() end) |> Enum.find(&(&1 == :ok))

suffix = System.unique_integer([:positive])
{:ok, org} = Tenancy.create_org(%{slug: "bench-#{suffix}", name: "Bench"})
{:ok, prj} = Tenancy.create_project(%{org_id: org.id, slug: "app", name: "App"})

{:ok, env} =
  Tenancy.create_environment(%{project_id: prj.id, slug: "prod", name: "prod", kind: :production})

actor = %Actor{kind: :system, id: "system", org_id: org.id}

{:ok, s} =
  Store.create_script(%{
    project_id: prj.id,
    slug: "bench",
    name: "Bench",
    runtime: :js,
    origin: :cli,
    created_by: "system"
  })

build = fn n ->
  src = ~s|capabilities({ kv: "write" });\ncrash.report = () => "v#{n}";\n|

  {:ok, %{id: id}} =
    Ops.run("script_versions.create", actor, %{
      project_id: prj.id,
      script_id: s.id,
      files: %{"index.ts" => src}
    })

  :ok = Build.await(id, 60_000)
  {:ok, %Version{status: :ready} = v} = Store.get_version(prj.id, id)
  v
end

[v1, v2] = Enum.map([1, 2], build)

live = fn v ->
  body = %{
    v: 1,
    env: env.id,
    ctx: %{user: %{id: "usr_1"}, project: %{timezone: "UTC"}},
    config: %{v: 1, vars: %{}, models: [], clients: []}
  }

  {:ok, %{"result" => r}} =
    Runtime.invoke(Version.version_key(v, env.id), "crash.report", body, deadline_ms: 2_000)

  r
end

{:ok, _} = Ops.run("scripts.deploy", actor, %{env_id: env.id, script_id: s.id, version_id: v1.id})

timed = fn f ->
  t0 = System.monotonic_time(:nanosecond)
  {:ok, %{ready: true}} = f.()
  System.monotonic_time(:nanosecond) - t0
end

{deploys, rollbacks} =
  Enum.reduce(1..swaps, {[], []}, fn _, {ds, rs} ->
    d =
      timed.(fn ->
        Ops.run("scripts.deploy", actor, %{env_id: env.id, script_id: s.id, version_id: v2.id})
      end)

    "v2" = live.(v2)

    r =
      timed.(fn ->
        Ops.run("scripts.rollback", actor, %{
          env_id: env.id,
          script_id: s.id,
          to_version_id: v1.id
        })
      end)

    "v1" = live.(v1)
    {[d | ds], [r | rs]}
  end)

stat = fn xs ->
  sorted = Enum.sort(xs)

  %{
    "median" => Enum.at(sorted, div(length(sorted), 2)),
    "p99" => Enum.at(sorted, min(length(sorted) - 1, round(length(sorted) * 0.99)))
  }
end

stats = %{"deploy" => stat.(deploys), "rollback" => stat.(rollbacks)}
File.mkdir_p!(Path.dirname(out))
File.write!(out, Jason.encode!(stats))

for {name, %{"median" => m, "p99" => p}} <- stats,
    do:
      IO.puts(
        "#{name}: median #{div(m, 1_000_000)} ms, p99 #{div(p, 1_000_000)} ms (budget p99 2000 ms)"
      )

if stats["rollback"]["p99"] > 2_000_000_000, do: System.halt(1)
