# F14 (05 §11.3, §16, roadmap #116): the send pipeline's decision, steps 1–8 (dedupe, address, consent, topic,
# suppression, frequency cap at the shard owner, quiet hours, the messaging.beforeSend lookup) plus the delivery row
# and its Oban job, excluding the provider send. Budget 3 ms p50 / 20 ms p99, 500 sends/s/node (est.).
# Scenarios: a transactional email, and a marketing email with a topic, a cap and quiet hours on another channel
# (every check runs). Each send is a new user, so caps never saturate; the profile is passed in, as journeys do.
#
# Run only when asked; it needs the app with its repo (it skips under the bench-micro gate's `--no-start`):
#   cd server && KET_APP_DB_URL=file:/tmp/ket-bench-send/app.db MIX_ENV=test mix run bench/send_pipeline.exs [quick]
#   Windows: KET_APP_DB_URL=file:/tmp/ket-bench-send/app.db MIX_ENV=test scripts/dmix run bench/send_pipeline.exs
# Writes medians and p99 (ns) to $KET_BENCH_OUT (default tmp/bench/send_pipeline.json) for `mix ket.bench.compare`.
alias Ket.Messaging.{Connections, Send, Subscriptions, Suppressions}
alias Ket.Tenancy

if :persistent_term.get({Ket.Repo, :impl}, nil) == nil do
  IO.puts("send_pipeline: skipped (set KET_APP_DB_URL and run without --no-start)")
  System.halt(0)
end

quick? = "quick" in System.argv()
out = System.get_env("KET_BENCH_OUT", "tmp/bench/send_pipeline.json")
suffix = System.unique_integer([:positive])
{:ok, org} = Tenancy.create_org(%{slug: "bench-#{suffix}", name: "Bench"})
{:ok, prj} = Tenancy.create_project(%{org_id: org.id, slug: "app", name: "App"})

{:ok, env} =
  Tenancy.create_environment(%{project_id: prj.id, slug: "prod", name: "P", kind: :production})

target = %{org_id: org.id, project_id: prj.id, env_id: env.id}

{:ok, _} =
  Connections.connect(target, %{
    provider: "postmark",
    name: "bench",
    config: %{"from" => "news@example.com"},
    secrets: %{"api_key" => "bench"}
  })

{:ok, _} = Subscriptions.create_topic(target, %{key: "news", name: "News", channels: ["email"]})

for i <- 1..1_000,
    do: :ok = Suppressions.add(env.id, "email", "gone#{i}@example.com", "hard_bounce")

env = Tenancy.lock_environment(env)

{:ok, _} =
  Tenancy.update_environment(env, %{
    settings: %{
      "messaging" => %{
        "caps" => [
          %{"channel" => "email", "category" => "marketing", "max" => 3, "per_ms" => 604_800_000},
          %{"channel" => "*", "category" => "marketing", "max" => 10, "window" => "day"}
        ],
        "quiet_hours" => %{
          "channels" => ["slack"],
          "from" => "21:00",
          "to" => "08:00",
          "fallback_tz" => "Europe/Rome"
        }
      }
    }
  })

send = fn category, topic ->
  n = System.unique_integer([:positive])

  {:ok, %{status: "queued"}} =
    Send.deliver(%Send{
      env_id: env.id,
      user_id: Ket.ID.derive_user(env.id, :app_user, "bench-#{n}"),
      channel: "email",
      category: category,
      topic: topic,
      source: "journey",
      profile: %{
        props: %{"$email" => "u#{n}@example.com", "$marketing_opt_out" => false},
        country: "US"
      },
      message: %{"subject" => "Hello", "html" => "<p>Hello</p>", "text" => "Hello"},
      vars: %{"plan" => "pro"}
    })
end

suite =
  Benchee.run(
    %{
      "transactional email" => fn -> send.("transactional", nil) end,
      "marketing email (topic, caps, quiet hours)" => fn -> send.("marketing", "news") end
    },
    warmup: if(quick?, do: 0.05, else: 2),
    time: if(quick?, do: 0.2, else: 10),
    print: [fancy_config: false]
  )

stats =
  for s <- suite.scenarios, into: %{} do
    st = s.run_time_data.statistics

    IO.puts(
      "#{s.name}: median #{Float.round(st.median / 1.0e6, 3)} ms, p99 #{Float.round(st.percentiles[99] / 1.0e6, 3)} ms " <>
        "(budget 3 ms / 20 ms)"
    )

    {s.name, %{"median" => st.median, "p99" => st.percentiles[99]}}
  end

File.mkdir_p!(Path.dirname(out))
File.write!(out, Jason.encode!(stats))
