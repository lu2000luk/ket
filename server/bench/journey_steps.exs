# F13 (05 §11.2, §15, roadmap #117): journey step execution per jobs node, one transaction per step (the compare-and-set
# of the enrollment, the next Step job, the node counters), excluding providers. Budget 5 ms p50 / 50 ms p99;
# throughput PG >= 1k steps/s (est.), SQLite family >= 300 steps/s. Each enrollment walks a chain of `branch` nodes
# (a KEX case on vars) and `kv.set` actions (User Store at the shard owner); steps are run by calling
# `Ket.Messaging.Journeys.Engine.step/1` with the enrollment's current job args, so Oban polling is not measured.
# `$journey_step` events go to a no-op emit seam (server ingest is F1's).
#
# Run only when asked; it needs the app with its repo (it skips under the bench-micro gate's `--no-start`):
#   cd server && KET_APP_DB_URL=file:/tmp/ket-bench-journey/app.db MIX_ENV=test mix run bench/journey_steps.exs [quick]
#   Windows: KET_APP_DB_URL=file:/tmp/ket-bench-journey/app.db MIX_ENV=test scripts/dmix run bench/journey_steps.exs
#   Postgres: KET_APP_DB_URL=postgres://ket:ket@127.0.0.1:15432/ket_bench ... (same command)
# Env: KET_BENCH_USERS (default 500), KET_BENCH_CONCURRENCY (default 8). Writes steps/s, median and p99 (ns) to
# $KET_BENCH_OUT (default tmp/bench/journey_steps.json) for `mix ket.bench.compare`.
import Ecto.Query, only: [from: 2]

alias Ket.Messaging.{Enrollment, Journeys}
alias Ket.Messaging.Journeys.Engine
alias Ket.Tenancy

if :persistent_term.get({Ket.Repo, :impl}, nil) == nil do
  IO.puts("journey_steps: skipped (set KET_APP_DB_URL and run without --no-start)")
  System.halt(0)
end

quick? = "quick" in System.argv()
users = String.to_integer(System.get_env("KET_BENCH_USERS", if(quick?, do: "20", else: "500")))
conc = String.to_integer(System.get_env("KET_BENCH_CONCURRENCY", "8"))
out = System.get_env("KET_BENCH_OUT", "tmp/bench/journey_steps.json")

Application.put_env(:ket, Ket.Messaging.Journeys,
  emit: fn _env, _events -> :ok end,
  profiles: fn _env, _usr -> %{props: %{"plan" => "pro"}} end
)

suffix = System.unique_integer([:positive])
{:ok, org} = Tenancy.create_org(%{slug: "bench-#{suffix}", name: "Bench"})
{:ok, prj} = Tenancy.create_project(%{org_id: org.id, slug: "app", name: "App"})

{:ok, env} =
  Tenancy.create_environment(%{project_id: prj.id, slug: "prod", name: "P", kind: :production})

target = %{org_id: org.id, project_id: prj.id, env_id: env.id}
chain = 20

nodes =
  for i <- 1..chain, into: %{} do
    next = if i < chain, do: "n#{i + 1}"

    node =
      if rem(i, 2) == 1,
        do: %{
          "type" => "branch",
          "cases" => [%{"if" => ~s(vars.plan == "pro"), "next" => next}],
          "else" => next
        },
        else: %{
          "type" => "action",
          "action" => "kv.set",
          "key" => "step",
          "value" => i,
          "next" => next
        }

    {"n#{i}", node}
  end

graph = %{"schema" => 1, "trigger" => %{"type" => "api"}, "start" => "n1", "nodes" => nodes}
{:ok, _} = Journeys.create(target, %{key: "bench", name: "Bench", draft: graph})
{:ok, _j, _v} = Journeys.publish(target, "bench", "bench")

ids =
  for i <- 1..users do
    {:ok, %{enrollment_id: id}} =
      Journeys.enroll(env, "bench", %{app_id: "bench-#{i}"}, %{vars: %{"plan" => "pro"}})

    id
  end

# one enrollment's walk: each step timed; a step another runner (an Oban queue) already took is skipped
walk = fn id ->
  Stream.repeatedly(fn -> Ket.Repo.get(Enrollment, id) end)
  |> Enum.reduce_while([], fn
    %Enrollment{state: "active", node: node, step_seq: seq}, acc ->
      t0 = System.monotonic_time(:nanosecond)
      :ok = Engine.step(%{"enrollment_id" => id, "node" => node, "step_seq" => seq})
      {:cont, [System.monotonic_time(:nanosecond) - t0 | acc]}

    _, acc ->
      {:halt, acc}
  end)
end

t0 = System.monotonic_time(:millisecond)

samples =
  ids
  |> Task.async_stream(walk, max_concurrency: conc, timeout: :infinity)
  |> Enum.flat_map(fn {:ok, s} -> s end)
  |> Enum.sort()

wall = max(System.monotonic_time(:millisecond) - t0, 1)
n = length(samples)
pct = fn p -> Enum.at(samples, min(n - 1, trunc(n * p))) end
median = pct.(0.5)
p99 = pct.(0.99)
rate = Float.round(n * 1000 / wall, 1)

left =
  Ket.Repo.aggregate(
    from(e in Enrollment, where: e.env_id == ^env.id and e.state != "completed"),
    :count
  )

IO.puts(
  "journey steps: #{n} steps (#{users} users x #{chain} nodes, concurrency #{conc}) in #{wall} ms = #{rate} steps/s; " <>
    "median #{Float.round(median / 1.0e6, 3)} ms, p99 #{Float.round(p99 / 1.0e6, 3)} ms (budget 5 ms / 50 ms); " <>
    "#{left} enrollments unfinished"
)

File.mkdir_p!(Path.dirname(out))

File.write!(
  out,
  Jason.encode!(%{"steps" => %{"median" => median, "p99" => p99, "steps_per_s" => rate}})
)
