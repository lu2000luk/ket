# F13b (05 §11.2, §15, roadmap #117): trigger event -> first journey step executed. Budget 300 ms p50 / 2 s p99. Per
# sample: an accepted event in its WAL form goes through the `Ket.Ingest.FanOut` hook (`Ket.Messaging.Journeys.Triggers.
# handle/2`: index lookup, `where` KEX, entry rules, the enrollment row and its immediate Step job), then that job runs
# (`Ket.Messaging.Jobs.Step.perform/1`, a `kv.set` node). Ingest itself (accept -> after_ack) is F1's and not included;
# the Oban fetch delay is not included either (the job is performed as soon as it is inserted).
#
# Run only when asked; it needs the app with its repo (it skips under the bench-micro gate's `--no-start`):
#   cd server && KET_APP_DB_URL=file:/tmp/ket-bench-jtrigger/app.db MIX_ENV=test mix run bench/journey_trigger.exs [quick]
#   Windows: KET_APP_DB_URL=file:/tmp/ket-bench-jtrigger/app.db MIX_ENV=test scripts/dmix run bench/journey_trigger.exs
# Env: KET_BENCH_EVENTS (default 1000). Writes median and p99 (ns) to $KET_BENCH_OUT (default
# tmp/bench/journey_trigger.json) for `mix ket.bench.compare`.
import Ecto.Query, only: [from: 2]

alias Ket.Messaging.Jobs.Step
alias Ket.Messaging.Journeys
alias Ket.Messaging.Journeys.Triggers
alias Ket.Tenancy

if :persistent_term.get({Ket.Repo, :impl}, nil) == nil do
  IO.puts("journey_trigger: skipped (set KET_APP_DB_URL and run without --no-start)")
  System.halt(0)
end

quick? = "quick" in System.argv()
events = String.to_integer(System.get_env("KET_BENCH_EVENTS", if(quick?, do: "20", else: "1000")))
out = System.get_env("KET_BENCH_OUT", "tmp/bench/journey_trigger.json")

Application.put_env(:ket, Ket.Messaging.Journeys,
  emit: fn _env, _events -> :ok end,
  profiles: fn _env, _usr -> %{props: %{}} end
)

suffix = System.unique_integer([:positive])
{:ok, org} = Tenancy.create_org(%{slug: "bench-#{suffix}", name: "Bench"})
{:ok, prj} = Tenancy.create_project(%{org_id: org.id, slug: "app", name: "App"})

{:ok, env} =
  Tenancy.create_environment(%{project_id: prj.id, slug: "prod", name: "P", kind: :production})

target = %{org_id: org.id, project_id: prj.id, env_id: env.id}

graph = %{
  "schema" => 1,
  "trigger" => %{"type" => "event", "event" => "signup", "where" => ~s(event.props.plan == "pro")},
  "start" => "kv",
  "nodes" => %{
    "kv" => %{
      "type" => "action",
      "action" => "kv.set",
      "key" => "welcomed",
      "value" => true,
      "next" => nil
    }
  }
}

{:ok, _} = Journeys.create(target, %{key: "bench", name: "Bench", draft: graph})
{:ok, _j, _v} = Journeys.publish(target, "bench", "bench")
ctx = %{env_id: env.id, key_kind: :sk, import?: false}

sample = fn i ->
  row =
    {"signup", System.os_time(:millisecond), nil, "bench-#{i}", nil, nil, nil,
     Ecto.UUID.bingenerate(), ~s({"plan":"pro"}), nil, nil, nil, nil, true}

  t0 = System.monotonic_time(:nanosecond)
  :ok = Triggers.handle(ctx, [row])

  job =
    Ket.Repo.one(
      from(j in Oban.Job,
        where: j.worker == "Ket.Messaging.Jobs.Step" and j.state == "available",
        order_by: [desc: j.id],
        limit: 1
      )
    )

  :ok = Step.perform(job)
  System.monotonic_time(:nanosecond) - t0
end

# warm the trigger index and the code paths
for i <- 1..5, do: sample.(-i)

samples = Enum.sort(for i <- 1..events, do: sample.(i))
n = length(samples)
median = Enum.at(samples, div(n, 2))
p99 = Enum.at(samples, min(n - 1, trunc(n * 0.99)))

IO.puts(
  "journey trigger -> first step: #{n} events, median #{Float.round(median / 1.0e6, 3)} ms, " <>
    "p99 #{Float.round(p99 / 1.0e6, 3)} ms (budget 300 ms / 2 s)"
)

File.mkdir_p!(Path.dirname(out))
File.write!(out, Jason.encode!(%{"trigger_to_first_step" => %{"median" => median, "p99" => p99}}))
