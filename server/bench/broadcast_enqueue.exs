# F16 (05 §15, roadmap #118): broadcast enqueue of 1M recipients: the plan job pages the audience (1000 per page,
# 50 pages per job, then a continuation) and each chunk job enrolls its page with one insert_all plus its first step
# jobs in one transaction. Budget ≤ 10 min (Postgres, est.) / ≤ 60 min (SQLite family) for 1M. The audience comes
# from the members seam (synthetic usr_ ids), so cohort materialization is not measured; step jobs are inserted but
# not run (sending is F13/F14). In place of `e2e/broadcast_1m`.
#
# Run only when asked; it needs the app with its repo (it skips under the bench-micro gate's `--no-start`):
#   cd server && KET_APP_DB_URL=file:/tmp/ket-bench-bcast/app.db MIX_ENV=test mix run bench/broadcast_enqueue.exs [quick]
#   Windows: KET_APP_DB_URL=file:/tmp/ket-bench-bcast/app.db MIX_ENV=test scripts/dmix run bench/broadcast_enqueue.exs
#   Postgres: KET_APP_DB_URL=postgres://ket:ket@127.0.0.1:15432/ket_bench ... (same command)
# Env: KET_BENCH_USERS (default 1000000; quick 5000), KET_BENCH_CONCURRENCY (chunk jobs at once, default 4).
# Writes the wall time and enrollments/s to $KET_BENCH_OUT (default tmp/bench/broadcast_enqueue.json).
import Ecto.Query, only: [from: 2]

alias Ket.Messaging.{Broadcasts, Enrollment}
alias Ket.Repo
alias Ket.Tenancy

if :persistent_term.get({Ket.Repo, :impl}, nil) == nil do
  IO.puts("broadcast_enqueue: skipped (set KET_APP_DB_URL and run without --no-start)")
  System.halt(0)
end

quick? = "quick" in System.argv()

users =
  String.to_integer(System.get_env("KET_BENCH_USERS", if(quick?, do: "5000", else: "1000000")))

conc = String.to_integer(System.get_env("KET_BENCH_CONCURRENCY", "4"))
out = System.get_env("KET_BENCH_OUT", "tmp/bench/broadcast_enqueue.json")

suffix = System.unique_integer([:positive])
{:ok, org} = Tenancy.create_org(%{slug: "bench-#{suffix}", name: "Bench"})
{:ok, prj} = Tenancy.create_project(%{org_id: org.id, slug: "app", name: "App"})

{:ok, env} =
  Tenancy.create_environment(%{project_id: prj.id, slug: "prod", name: "P", kind: :production})

target = %{org_id: org.id, project_id: prj.id, env_id: env.id}

{:ok, coh} =
  Ket.Cohorts.create(prj.id, %{
    name: "Bench",
    key: "bench",
    definition: %{rules: [%{scope: "user", prop: "plan", op: "eq", value: "pro"}]}
  })

# the audience: `after` is the index of the last member given
Application.put_env(:ket, Broadcasts,
  members: fn env_id, _cohort, after_id ->
    from = if after_id, do: String.to_integer(after_id) + 1, else: 1
    to = min(from + 999, users)

    ids =
      if from > users,
        do: [],
        else: for(i <- from..to, do: Ket.ID.derive_user(env_id, :app_user, "b#{i}"))

    {:ok, %{members: ids, next: if(to < users and ids != [], do: Integer.to_string(to))}}
  end
)

graph = %{
  "schema" => 1,
  "trigger" => %{"type" => "broadcast", "cohort" => coh.id},
  "start" => "exit",
  "nodes" => %{"exit" => %{"type" => "exit"}}
}

{:ok, _} = Broadcasts.create(target, %{key: "bench", name: "Bench", draft: graph})

worker = fn mod -> mod |> Module.split() |> Enum.join(".") end
plan_w = worker.(Ket.Messaging.Jobs.BroadcastPlan)
chunk_w = worker.(Ket.Messaging.Jobs.BroadcastChunk)

# runs the queued plan and chunk jobs of this broadcast directly (no Oban polling), until none is left
run_jobs = fn run_jobs ->
  jobs =
    Repo.all(
      from(j in Oban.Job,
        where: j.worker in [^plan_w, ^chunk_w] and j.state == "available",
        order_by: j.id,
        limit: 200
      )
    )

  if jobs != [] do
    jobs
    |> Task.async_stream(
      fn j ->
        :ok =
          if j.worker == plan_w, do: Broadcasts.plan(j.args), else: Broadcasts.chunk(j.args)

        Repo.update_all(from(x in Oban.Job, where: x.id == ^j.id), set: [state: "completed"])
      end,
      max_concurrency: conc,
      timeout: :infinity
    )
    |> Stream.run()

    run_jobs.(run_jobs)
  end
end

t0 = System.monotonic_time(:millisecond)
{:ok, j, _v} = Broadcasts.schedule(target, "bench", %{}, "bench")
run_jobs.(run_jobs)
wall = max(System.monotonic_time(:millisecond) - t0, 1)

enrolled = Repo.aggregate(from(e in Enrollment, where: e.journey_id == ^j.id), :count)
rate = Float.round(enrolled * 1000 / wall, 1)

IO.puts(
  "broadcast enqueue: #{enrolled}/#{users} enrolled in #{wall} ms = #{rate} enrollments/s " <>
    "(budget for 1M: 10 min Postgres / 60 min SQLite)"
)

File.mkdir_p!(Path.dirname(out))
File.write!(out, Jason.encode!(%{"broadcast_enqueue" => %{"wall_ms" => wall, "per_s" => rate}}))
