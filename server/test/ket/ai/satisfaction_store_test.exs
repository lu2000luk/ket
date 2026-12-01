Code.require_file("../../../../bench/mock-provider/lib/ket_mock_provider.ex", __DIR__)

defmodule Ket.AI.SatisfactionStoreTest do
  # Satisfaction estimation end to end (04 §13.3) against a fresh ClickHouse database and bench/mock-provider:
  # requests through the proxy write provisional estimates, a regenerate closes the previous message's window, the
  # Estimate job finalizes it with the message's $ai_interaction events, the sweep closes by time and re-estimates
  # late signals; the sampled judge answers through ket.judge; the labelled fixture trains and promotes a learned
  # model through the Ops. Shares the key cache, the AI snapshot, the shard and Oban: not async.
  use Ket.AnalyticsCase, repo: true

  import Ecto.Query, only: [from: 2]

  alias Ket.{Actor, Keys, Ops, Tenancy}
  alias Ket.AI.{Aliases, Catalog, Conversations, Providers}
  alias Ket.AI.Satisfaction, as: S
  alias Ket.AI.Satisfaction.{Jobs, Judge, Settings, Store, Writer}
  alias Ket.QueryFixture, as: F
  alias Ket.Tenancy.{Member, Membership}
  alias Ket.Test.AIRecorded

  @fixture Path.expand("../../../../bench/fixtures/ai/satisfaction_labelled.json", __DIR__)

  setup_all do
    fx = F.setup_db()
    on_exit(fn -> F.drop(fx) end)
    Map.take(fx, [:backend, :db, :canon, :w, :r])
  end

  setup fx do
    previous = Application.get_env(:ket, Ket.AI)
    Application.put_env(:ket, Ket.AI, allow_hosts: ["127.0.0.1"], conversation_timeout_ms: 2_000)
    Application.put_env(:ket, Ket.AI.Satisfaction, conn: fx.w, database: fx.db)
    Catalog.invalidate()

    test_pid = self()
    handler = "ai-sat-test-#{System.unique_integer([:positive])}"
    :telemetry.attach(handler, [:ket, :ai, :request], &__MODULE__.forward/4, test_pid)

    on_exit(fn ->
      :telemetry.detach(handler)
      Application.delete_env(:ket, Ket.AI.Satisfaction)
      Catalog.invalidate()

      if previous,
        do: Application.put_env(:ket, Ket.AI, previous),
        else: Application.delete_env(:ket, Ket.AI)
    end)

    opts = Ket.Jobs.options(false, Ket.Application.jobs())
    start_supervised!({Oban, Keyword.put(opts, :testing, :manual)})

    mock = start_supervised!({KetMock.Provider, notify: test_pid})
    up = "http://127.0.0.1:#{KetMock.Provider.port(mock)}"

    {:ok, org} = Tenancy.create_org(%{slug: "acme", name: "Acme"})
    {:ok, prj} = Tenancy.create_project(%{org_id: org.id, slug: "app", name: "App"})

    {:ok, env} =
      Tenancy.create_environment(%{
        project_id: prj.id,
        slug: "dev",
        name: "D",
        kind: :development
      })

    {:ok, sk, _} = Keys.issue(%{kind: :sk, org_id: org.id, env_id: env.id, name: "sk"})

    {:ok, %{row: p}} =
      Providers.create(
        %{org_id: org.id, project_id: prj.id},
        %{slug: "oai", api_type: :openai, base_url: up <> "/v1", api_key: "k"},
        "t"
      )

    bandit =
      start_supervised!(
        {Bandit,
         plug: KetWeb.PathDispatch,
         port: 0,
         ip: :loopback,
         startup_log: false,
         thousand_island_options: [shutdown_timeout: 100]}
      )

    {:ok, {_, port}} = ThousandIsland.listener_info(bandit)

    start_supervised!({Task.Supervisor, name: Ket.AI.Satisfaction.Tasks})
    start_supervised!({Writer, flush_ms: 3_600_000})

    mem = Repo.insert!(%Member{email: "a@b.c"})
    Repo.insert!(%Membership{org_id: org.id, member_id: mem.id, role: "admin"})

    c = %{
      org: org,
      prj: prj,
      env: env.id,
      sk: sk,
      port: port,
      provider: p.id,
      fx: fx,
      admin: %Actor{kind: :member, id: mem.id, org_id: org.id}
    }

    map!(c, "default", "gpt")
    c
  end

  @doc false
  def forward(_event, m, meta, pid), do: send(pid, {:ai, m, meta})

  # --- helpers ------------------------------------------------------------------------------------------------------

  defp map!(c, slug, model) do
    {:ok, _} =
      Aliases.set_targets(c.env, slug, %{
        targets: [%{provider_id: c.provider, upstream_model: model}]
      })
  end

  defp chat(c, messages, headers) do
    {:ok, conn} = Mint.HTTP.connect(:http, "127.0.0.1", c.port, mode: :passive)
    body = JSON.encode!(%{model: "default", messages: messages})

    {:ok, conn, ref} =
      Mint.HTTP.request(
        conn,
        "POST",
        "/ai/v1/chat/completions",
        [{"content-type", "application/json"}, {"authorization", "Bearer " <> c.sk} | headers],
        body
      )

    collect(conn, ref, %{status: nil, headers: [], body: ""})
  end

  defp collect(conn, ref, acc) do
    {:ok, conn, responses} = Mint.HTTP.recv(conn, 0, 10_000)

    acc =
      Enum.reduce(responses, acc, fn
        {:status, ^ref, s}, a -> %{a | status: s}
        {:headers, ^ref, h}, a -> %{a | headers: a.headers ++ h}
        {:data, ^ref, d}, a -> %{a | body: a.body <> d}
        {:done, ^ref}, a -> Map.put(a, :done, true)
        _, a -> a
      end)

    if acc[:done] do
      Mint.HTTP.close(conn)
      acc
    else
      collect(conn, ref, acc)
    end
  end

  defp h(r, name), do: r.headers |> List.keyfind(name, 0) |> then(&(&1 && elem(&1, 1)))
  defp u(t), do: %{role: "user", content: t}
  defp a(t), do: %{role: "assistant", content: t}

  defp app_event do
    assert_receive {:ai, _m, meta}, 10_000
    if meta[:purpose] in ["judge", "decision"], do: app_event(), else: meta
  end

  defp turns!(c, ref, turns),
    do: eventually(fn -> match?({:ok, %{turns: ^turns}}, Conversations.get(c.env, ref)) end)

  # the proxy hands the writer its observation after the response: flush until the rows are there
  defp estimates!(c, ids) do
    eventually(fn ->
      Writer.flush()
      {:ok, rows} = Store.latest(c.env, ids, [])
      map_size(rows) == length(ids)
    end)

    {:ok, rows} = Store.latest(c.env, ids, [])
    rows
  end

  defp eventually(fun, stop \\ System.monotonic_time(:millisecond) + 5_000) do
    cond do
      fun.() -> :ok
      System.monotonic_time(:millisecond) > stop -> flunk("condition not met in time")
      true -> Process.sleep(10) && eventually(fun, stop)
    end
  end

  defp estimate_jobs,
    do:
      Repo.all(
        from j in Oban.Job,
          where: j.worker == "Ket.AI.Satisfaction.Jobs.Estimate",
          order_by: [asc: j.id]
      )

  defp uuid(id) do
    {:ok, {_, bin}} = Ket.ID.decode(id)
    Ecto.UUID.load!(bin)
  end

  defp at(ms),
    do:
      ms |> DateTime.from_unix!(:millisecond) |> DateTime.to_naive() |> NaiveDateTime.to_string()

  defp signal!(c, msg, cnv, ts_ms, props) do
    id = "sig-#{System.unique_integer([:positive])}"
    p = Map.merge(%{"$ai_message_id" => msg, "$ai_conversation_id" => cnv}, props)
    F.events(c.fx, [{id, 1, "$ai_interaction", at(ts_ms), [env: uuid(c.env), props: p]}])
  end

  defp op(c, name, input), do: Ops.run(name, c.admin, input)

  # --- the pipeline ---------------------------------------------------------------------------------------------------

  test "through the proxy: provisional, a regenerate closes the window, the job finalizes, the sweep closes and updates",
       c do
    conv = [{"ket-conversation-id", "chat-1"}]
    r1 = chat(c, [u("how do I sort a list")], conv)
    assert r1.status == 200
    msg1 = h(r1, "ket-message-id")
    cnv = h(r1, "ket-conversation-id")
    assert app_event()[:followup_features] == nil
    turns!(c, "chat-1", 1)

    # the same messages again: a regenerate of msg1
    r2 = chat(c, [u("how do I sort a list")], conv)
    msg2 = h(r2, "ket-message-id")
    assert %{"srv_regenerate" => 1, "followed" => 1} = app_event()[:followup_features]

    rows = estimates!(c, [msg1, msg2])

    assert %{stage: "provisional", model_version: "heuristic-1", conversation_id: ^cnv} =
             rows[msg1]

    assert rows[msg2].stage == "provisional"

    eventually(fn ->
      Writer.flush()
      estimate_jobs() != []
    end)

    [job] = estimate_jobs()

    assert %{
             "env_id" => env,
             "items" => [%{"id" => ^msg1, "followup" => %{"srv_regenerate" => 1}}]
           } = job.args

    assert env == c.env
    assert DateTime.compare(job.scheduled_at, DateTime.utc_now()) == :gt

    # the user also gave a thumbs down before the job ran
    now = System.os_time(:millisecond)
    signal!(c, msg1, cnv, now, %{"signal" => "thumbs", "value" => "down"})
    signal!(c, msg1, cnv, now + 1, %{"signal" => "rating", "value" => 2})
    assert :ok = Jobs.Estimate.perform(job)

    {:ok, %{^msg1 => final}} = Store.latest(c.env, [msg1], [])
    assert %{stage: "final", explicit_rating: 2, label: 0.25, updates: 0} = final
    assert final.features["srv_regenerate"] == 1.0 and final.score < 0.5
    # labels never feed the score: the regenerate alone gives 0.27, nearest the neutral option
    assert final.predicted_value == "neutral" and final.top_factors["regenerate"] == -2.0

    # nothing new: the job is idempotent
    assert {:ok, 0} = S.Estimator.estimate(c.env, job.args["items"], [])

    assert {:ok,
            %{
              estimates: [%{message_id: ^msg1, stage: "final", signals: %{"regenerate" => 1}}],
              next: nil
            }} =
             op(c, "ai_satisfaction.get_estimates", %{"env_id" => c.env, "message_ids" => [msg1]})

    assert {:ok, %{estimates: [_], next: next}} =
             op(c, "ai_satisfaction.get_estimates", %{
               "env_id" => c.env,
               "conversation_id" => cnv,
               "limit" => 1
             })

    assert {:ok, %{estimates: [_], next: nil}} =
             op(c, "ai_satisfaction.get_estimates", %{
               "env_id" => c.env,
               "conversation_id" => cnv,
               "limit" => 1,
               "after" => next
             })

    # a copy received after the final estimate, and msg2's window closing by time
    signal!(c, msg1, cnv, final.ts + 1, %{"signal" => "copy", "chars" => 40})
    # (provisional rows other tests left in this database close too)
    assert {:ok, %{ended: ended, updated: 1}} = Jobs.Sweep.run(window_ms: 0)
    assert ended >= 1

    {:ok, rows} = Store.latest(c.env, [msg1, msg2], [])
    assert %{stage: "updated", updates: 1} = rows[msg1]
    assert rows[msg1].features["copy"] == 1.0
    assert %{stage: "final"} = rows[msg2]
    assert rows[msg2].features["ended"] == 1.0

    assert {:ok, %{ended: 0, updated: 0}} = Jobs.Sweep.run(window_ms: 0)

    assert {:ok,
            %{
              groups: [%{key: nil, messages: 2, labelled: 1, regenerate_rate: 0.5}],
              worst_conversations: [w]
            }} =
             op(c, "ai_satisfaction.summary", %{"env_id" => c.env})

    assert w.conversation_id == cnv and w.messages == 2
  end

  test "a judge call is one request row, counted once", c do
    map!(c, "ket.judge", "gpt")
    AIRecorded.attach()

    assert {:ok, %{satisfaction: 4}} =
             Judge.run(c.env, {"how do I sort", "use sorted()", "thanks!"},
               parent_request_id: "air_parent"
             )

    row = AIRecorded.recorded_once("judge")
    assert row.properties == %{"parent_request_id" => "air_parent"}
    assert AIRecorded.env_requests(c.env) == 1
  end

  test "the sampled judge rates the previous exchange through ket.judge; settings gate it", c do
    map!(c, "ket.judge", "gpt")

    assert {:ok, %{satisfaction: 4, reasons: ["mock judge"]}} =
             Judge.run(c.env, {"how do I sort", "use sorted()", "thanks!"})

    assert_receive {:ai, _, %{purpose: "judge", model: "ket.judge", origin: "ket_feature"}}, 5_000

    assert {:ok, %{judge_sample: +0.0, enabled: true}} =
             op(c, "ai_satisfaction.get_settings", %{"env_id" => c.env})

    assert {:ok, %{judge_sample: 1.0}} =
             op(c, "ai_satisfaction.update_settings", %{"env_id" => c.env, "judge_sample" => 1})

    assert Settings.cached(c.env)["judge_sample"] == 1.0

    conv = [{"ket-conversation-id", "chat-j"}]
    r1 = chat(c, [u("how do I sort")], conv)
    msg1 = h(r1, "ket-message-id")
    turns!(c, "chat-j", 1)
    _ = chat(c, [u("how do I sort"), a("use sorted()"), u("thanks!")], conv)

    eventually(fn ->
      Writer.flush()
      match?([%{args: %{"items" => [%{"judge" => 4}]}}], estimate_jobs())
    end)

    [job] = estimate_jobs()
    assert [%{"id" => ^msg1, "followup" => %{"gratitude" => 1}}] = job.args["items"]
    assert :ok = Jobs.Estimate.perform(job)
    {:ok, %{^msg1 => row}} = Store.latest(c.env, [msg1], [])
    assert %{judge: 4, label: 0.75, explicit_rating: nil} = row
    assert_in_delta row.label_weight, 0.3, 1.0e-6

    # disabled: nothing is written
    {:ok, _} = op(c, "ai_satisfaction.update_settings", %{"env_id" => c.env, "enabled" => false})
    r3 = chat(c, [u("another")], [{"ket-conversation-id", "chat-off"}])
    msg3 = h(r3, "ket-message-id")
    Writer.flush()
    assert {:ok, rows} = Store.latest(c.env, [msg3], [])
    assert rows == %{}
  end

  test "the labelled fixture trains through ClickHouse and the promoted version serves the next estimates",
       c do
    now = System.os_time(:millisecond)
    options = S.default_options()

    rows =
      for m <- @fixture |> File.read!() |> JSON.decode!() |> Map.fetch!("messages") do
        s = m["server"]

        features =
          %{
            status: if(s["status"] == "client_aborted", do: :client_aborted, else: :ok),
            finish_reason: s["finish_reason"],
            out_tokens: s["out_tokens"]
          }
          |> S.server_features()
          |> Map.put("slow", s["slow"])
          |> Map.merge(m["followup"] || %{"ended" => 1})

        {sdk, label} = S.sdk(m["signals"], options)
        features = Map.merge(features, sdk)
        sc = S.score(S.heuristic(), features)
        t = now - m["days_ago"] * 86_400_000 + 3_600_000

        %{
          env_id: c.env,
          project_id: c.prj.id,
          ts: t,
          msg_ts: t,
          message_id: Ket.ID.generate("msg"),
          stage: "final",
          model_version: "heuristic-1",
          score: sc.score,
          confidence: sc.confidence,
          top_factors: sc.top_factors,
          predicted_rating: S.rating(sc.score),
          predicted_value: S.predicted_value(options, sc.score),
          features: features,
          label: label,
          label_weight: 1.0,
          explicit_rating: S.rating(label)
        }
      end

    assert :ok = Store.insert(rows, [])

    assert {:ok, %{current_version: "heuristic-1", versions: []}} =
             op(c, "ai_satisfaction.model_status", %{"project_id" => c.prj.id})

    assert {:ok,
            %{
              status: "promoted",
              reason: nil,
              labels: %{holdout: 412},
              version: %{id: "stm_" <> _ = id}
            }} =
             op(c, "ai_satisfaction.retrain", %{"project_id" => c.prj.id})

    assert {:ok,
            %{current_version: ^id, versions: [%{id: ^id, promoted: true, gate: "promoted"} = v]}} =
             op(c, "ai_satisfaction.model_status", %{"project_id" => c.prj.id})

    assert v.metrics["auc"] >= 0.8 and v.metrics["ece"] <= 0.05

    assert {:ok, %{version: ^id, metrics: %{"n" => 412}}} =
             op(c, "ai_satisfaction.evaluate", %{"project_id" => c.prj.id})

    assert {:ok, %{versions: [%{history: [_, _]}]}} =
             op(c, "ai_satisfaction.model_status", %{"project_id" => c.prj.id})

    assert {:ok, projects} =
             Store.labelled_projects(DateTime.add(DateTime.utc_now(), -1, :day), [])

    assert c.prj.id in projects

    # a new message is estimated with the promoted version (the writer caches it per project for 60 s)
    r = chat(c, [u("hello")], [{"ket-conversation-id", "chat-l"}])
    msg = h(r, "ket-message-id")
    assert %{^msg => %{model_version: ^id}} = estimates!(c, [msg])
  end
end
