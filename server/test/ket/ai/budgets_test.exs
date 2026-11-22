defmodule Ket.AI.BudgetsTest do
  # Budgets, rate limits and virtual key policy (04 §10.2–§10.4) below the proxy: admission against the live spend
  # counters, strict reservations, rolling-minute rpm/tpm, concurrency (also for a crashed holder), threshold
  # alerts once per window, cohort budgets from the membership cache, row validation and the vk helpers.
  # Shares the spend and limit tables: not async.
  use Ket.RepoCase, async: false

  alias Ket.AI.{Budgets, Spend}
  alias Ket.AI.Budgets.Concurrency
  alias Ket.Tenancy

  setup do
    if Process.whereis(Spend) == nil, do: start_supervised!(Spend)
    if Process.whereis(Concurrency) == nil, do: start_supervised!(Concurrency)
    :ok = Spend.reset()
    :ets.delete_all_objects(:ket_ai_limits)
    :ets.insert(:ket_ai_limits, {:nodes, 1})
    opts = Ket.Jobs.options(false, Ket.Application.jobs())
    start_supervised!({Oban, Keyword.put(opts, :testing, :manual)})

    {:ok, org} = Tenancy.create_org(%{slug: "acme", name: "Acme"})
    {:ok, prj} = Tenancy.create_project(%{org_id: org.id, slug: "app", name: "App"})

    {:ok, env} =
      Tenancy.create_environment(%{
        project_id: prj.id,
        slug: "prod",
        name: "P",
        kind: :production
      })

    key = Ket.ID.generate("key")
    %{env: env.id, prj: prj.id, key: key}
  end

  defp snap(c), do: %{limits: Budgets.compile(c.env), env: %{tz: "UTC", project_id: c.prj}}

  defp req(c, extra \\ %{}),
    do:
      Map.merge(
        %{
          env_id: c.env,
          project_id: c.prj,
          tz: "UTC",
          key_id: c.key,
          kind: :sk,
          user_id: nil,
          alias_id: nil,
          model: "oai/gpt",
          est_tokens: 100,
          est_cost: 0
        },
        extra
      )

  defp spend(c, tokens, cost \\ 0, ids \\ %{}),
    do:
      Spend.add(c.env, Map.merge(%{key: c.key}, ids), System.os_time(:millisecond), tokens, cost)

  defp budget!(c, attrs) do
    {:ok, b} = Budgets.create_budget(c.env, Map.merge(%{name: "b", period: :day}, attrs))
    b
  end

  test "soft budgets: block at the limit, notify passes, downgrade names the cheaper model", c do
    budget!(c, %{scope: :env, limit_tokens: 1_000})
    assert {:ok, _} = Budgets.admit(snap(c), req(c))

    spend(c, 1_000)

    assert {:error, %Ket.Error{code: :budget_exceeded, status: 402}, []} =
             Budgets.admit(snap(c), req(c))

    {:ok, _} =
      Budgets.update_budget(c.env, hd(Budgets.compile(c.env).budgets).id, %{action: "notify"})

    assert {:ok, %{downgrade: nil}} = Budgets.admit(snap(c), req(c))

    {:ok, _} =
      Budgets.update_budget(c.env, hd(Budgets.compile(c.env).budgets).id, %{
        action: "downgrade:oai/mini"
      })

    assert {:ok, %{downgrade: "oai/mini", budget_id: "bdg_" <> _}} =
             Budgets.admit(snap(c), req(c))

    # already on the cheaper model: it passes
    assert {:ok, %{downgrade: nil}} = Budgets.admit(snap(c), req(c, %{model: "oai/mini"}))
  end

  test "key and user scopes: a NULL scope_id is each key or user on its own", c do
    budget!(c, %{scope: :user, limit_cost_micros: 500})
    a = Ket.ID.derive_user(c.env, :app_user, "a")
    b = Ket.ID.derive_user(c.env, :app_user, "b")

    spend(c, 10, 500, %{user: a})
    assert {:error, %{code: :budget_exceeded}, _} = Budgets.admit(snap(c), req(c, %{user_id: a}))
    assert {:ok, _} = Budgets.admit(snap(c), req(c, %{user_id: b}))
    # no user: the user budget does not apply
    assert {:ok, _} = Budgets.admit(snap(c), req(c))

    # an app user id as scope_id is the same user as its usr_ id
    budget!(c, %{scope: :user, scope_id: "b", limit_tokens: 5})
    spend(c, 5, 0, %{user: b})
    assert {:error, %{code: :budget_exceeded}, _} = Budgets.admit(snap(c), req(c, %{user_id: b}))
  end

  test "strict: each request reserves its worst case until released", c do
    budget!(c, %{scope: :key, scope_id: c.key, limit_tokens: 1_000, mode: :strict})
    s = snap(c)

    assert {:ok, a1} = Budgets.admit(s, req(c, %{est_tokens: 600}))
    assert {:error, %{code: :budget_exceeded}, _} = Budgets.admit(s, req(c, %{est_tokens: 600}))
    :ok = Budgets.release(a1)
    assert {:ok, a2} = Budgets.admit(s, req(c, %{est_tokens: 600}))
    :ok = Budgets.release(a2)

    # two ai nodes: each may reserve half of what is left
    :ets.insert(:ket_ai_limits, {:nodes, 2})
    assert {:error, %{code: :budget_exceeded}, _} = Budgets.admit(s, req(c, %{est_tokens: 600}))
    assert {:ok, a3} = Budgets.admit(s, req(c, %{est_tokens: 400}))
    :ok = Budgets.release(a3)
  end

  test "rate limits: rpm and tpm over the rolling minute, 429 with retry-after and ratelimit headers",
       c do
    {:ok, _} = Budgets.create_rate_limit(c.env, %{name: "k", scope: :key, rpm: 2})
    s = snap(c)

    assert {:ok, %{headers: h}} = Budgets.admit(s, req(c))
    assert {"ratelimit-limit", "2"} in h
    assert {"ratelimit-remaining", "1"} in h
    assert {:ok, _} = Budgets.admit(s, req(c))

    assert {:error, %{code: :rate_limited, status: 429}, headers} = Budgets.admit(s, req(c))
    assert {"ratelimit-remaining", "0"} in headers
    assert {_, retry} = List.keyfind(headers, "retry-after", 0)
    assert String.to_integer(retry) in 1..60

    # another key has its own counter only with a NULL scope_id; this limit names one key
    assert {:ok, _} = Budgets.admit(s, req(c, %{key_id: Ket.ID.generate("key")}))

    {:ok, _} = Budgets.create_rate_limit(c.env, %{name: "t", scope: :env, tpm: 1_000})
    s = snap(c)
    other = Ket.ID.generate("key")
    assert {:ok, adm} = Budgets.admit(s, req(c, %{key_id: other, est_tokens: 900}))
    # the estimate is corrected down to the real usage
    Budgets.settle(adm, 100)
    assert {:ok, _} = Budgets.admit(s, req(c, %{key_id: other, est_tokens: 800}))

    assert {:error, %{code: :rate_limited}, _} =
             Budgets.admit(s, req(c, %{key_id: other, est_tokens: 200}))
  end

  test "concurrency: a slot is held until release, and a crashed holder gives it back", c do
    {:ok, _} = Budgets.create_rate_limit(c.env, %{name: "c", scope: :env, concurrency: 1})
    s = snap(c)

    assert {:ok, adm} = Budgets.admit(s, req(c))
    assert {:error, %{code: :rate_limited}, _} = Budgets.admit(s, req(c))
    :ok = Budgets.release(adm)
    :ok = Budgets.release(adm)

    parent = self()

    {pid, ref} =
      spawn_monitor(fn ->
        {:ok, _} = Budgets.admit(s, req(c))
        send(parent, :held)
      end)

    assert_receive :held
    assert_receive {:DOWN, ^ref, :process, ^pid, _}
    # the watch cast, then the DOWN it causes, are handled before the second call returns
    Concurrency.sweep()
    Concurrency.sweep()
    assert {:ok, adm} = Budgets.admit(s, req(c))
    Budgets.release(adm)
  end

  test "thresholds send ai.budget.threshold once per window", c do
    budget!(c, %{scope: :env, limit_tokens: 1_000, alert_thresholds: [50, 80, 100]})
    parent = self()
    handler = "budgets-test-#{System.unique_integer([:positive])}"

    :telemetry.attach(
      handler,
      [:ket, :ai, :budget, :threshold],
      fn _, %{threshold: t}, _, _ -> send(parent, {:threshold, t}) end,
      nil
    )

    on_exit(fn -> :telemetry.detach(handler) end)

    spend(c, 850)
    :ok = Budgets.after_request(snap(c), req(c))
    assert_receive {:threshold, 50}
    assert_receive {:threshold, 80}
    refute_receive {:threshold, 100}, 50

    :ok = Budgets.after_request(snap(c), req(c))
    refute_receive {:threshold, _}, 50

    assert [%{args: %{"type" => "ai.budget.threshold", "object" => %{"threshold" => 50}}}, _] =
             Ket.Repo.all(Oban.Job) |> Enum.sort_by(& &1.id)

    spend(c, 200)
    :ok = Budgets.after_request(snap(c), req(c))
    assert_receive {:threshold, 100}
  end

  test "cohort budgets apply to members once the membership is known", c do
    coh = Ket.ID.generate("coh")
    budget!(c, %{scope: :cohort, scope_id: coh, limit_tokens: 10})
    u = Ket.ID.derive_user(c.env, :app_user, "a")
    other = Ket.ID.derive_user(c.env, :app_user, "b")
    spend(c, 10, 0, %{user: u})
    spend(c, 10, 0, %{user: other})

    :ets.insert(
      :ket_ai_limits,
      {{:coh, c.env, coh, u}, true, System.monotonic_time(:millisecond)}
    )

    assert {:error, %{code: :budget_exceeded}, _} = Budgets.admit(snap(c), req(c, %{user_id: u}))

    # unknown membership: not applied (looked up in the background)
    assert {:ok, _} = Budgets.admit(snap(c), req(c, %{user_id: other}))
  end

  test "rows are validated", c do
    assert {:error, %{code: :invalid_input}} =
             Budgets.create_budget(c.env, %{name: "x", scope: :env, period: :day})

    assert {:error, %{code: :invalid_input}} =
             Budgets.create_budget(c.env, %{
               name: "x",
               scope: :env,
               scope_id: "a",
               period: :day,
               limit_tokens: 1
             })

    assert {:error, %{code: :invalid_input}} =
             Budgets.create_budget(c.env, %{
               name: "x",
               scope: :key,
               scope_id: "nope",
               period: :day,
               limit_tokens: 1
             })

    assert {:error, %{code: :invalid_input}} =
             Budgets.create_budget(c.env, %{
               name: "x",
               scope: :env,
               period: :day,
               limit_tokens: 1,
               action: "drop"
             })

    for unit <- [:minute, :hour, :day, :week, :month, :year],
        do:
          assert(
            {:ok, _} =
              Budgets.create_budget(c.env, %{
                name: "#{unit}",
                scope: :env,
                period: unit,
                limit_tokens: 1
              })
          )

    assert {:error, %{code: :invalid_input}} =
             Budgets.create_rate_limit(c.env, %{name: "x", scope: :env})

    assert {:error, %{code: :not_found}} = Budgets.get_budget(c.env, Ket.ID.generate("bdg"))
  end

  test "virtual key helpers: models, origins, callback hosts" do
    vk = %{
      allowed: MapSet.new(["cheap", "oai/gpt"]),
      raw: false,
      origins: ["https://app.example.com"],
      callback_hosts: ["hooks.example.com", "*.acme.dev"]
    }

    assert Budgets.model_allowed?(vk, "cheap")
    assert Budgets.model_allowed?(vk, "oai/gpt")
    refute Budgets.model_allowed?(vk, "oai/other")
    assert Budgets.model_allowed?(%{vk | raw: true}, "oai/other")
    refute Budgets.model_allowed?(%{vk | raw: true}, "smart")

    assert Budgets.origin_allowed?(vk, "https://app.example.com")
    refute Budgets.origin_allowed?(vk, "https://evil.example")
    assert Budgets.origin_allowed?(%{vk | origins: ["*"]}, "https://any.example")

    assert Budgets.callback_allowed?(vk, "https://hooks.example.com/v")
    assert Budgets.callback_allowed?(vk, "https://a.b.acme.dev/x")
    refute Budgets.callback_allowed?(vk, "https://acme.dev/x")
    refute Budgets.callback_allowed?(vk, "http://hooks.example.com/v")
    refute Budgets.callback_allowed?(vk, "https://evil.example/hooks.example.com")
  end

  test "estimate: input plus the output cap" do
    assert Budgets.estimate(%{"max_tokens" => 50}, 10) == 60
    assert Budgets.estimate(%{"max_completion_tokens" => 70, "max_tokens" => 50}, 10) == 80
    assert Budgets.estimate(%{"generationConfig" => %{"maxOutputTokens" => 5}}, 10) == 15
    assert Budgets.estimate(%{}, 10) == 4106
    # review D #82: a client max_tokens is clamped, tighter for a virtual key
    assert Budgets.estimate(%{"max_tokens" => 1_000_000_000_000}, 10) == 10 + 131_072
    assert Budgets.estimate(%{"max_tokens" => 100_000}, 10, :vk) == 10 + 32_768
    assert Budgets.estimate(%{"max_tokens" => 50}, 10, :vk) == 60
  end

  test "review D #82: a rejected request refunds the rpm/tpm it took; the key's own limit goes first",
       c do
    {:ok, rl} = Budgets.create_rate_limit(c.env, %{name: "e", scope: :env, rpm: 3, tpm: 1_000})

    vk = %Ket.AI.VirtualKey{
      key_id: c.key,
      env_id: c.env,
      allowed_aliases: [],
      allowed_origins: [],
      callback_hosts: [],
      rate_limits: %{"rpm" => 1}
    }

    s = %{
      limits: Budgets.compile_rows(c.env, [], [rl], [vk]),
      env: %{tz: "UTC", project_id: c.prj}
    }

    assert {:ok, _} = Budgets.admit(s, req(c, %{kind: :vk}))

    for _ <- 1..5,
        do: assert({:error, %{code: :rate_limited}, _} = Budgets.admit(s, req(c, %{kind: :vk})))

    other = Ket.ID.generate("key")
    assert {:ok, _} = Budgets.admit(s, req(c, %{key_id: other, est_tokens: 800}))
    # tpm rejects after rpm was taken: the rpm is given back
    assert {:error, %{code: :rate_limited}, _} =
             Budgets.admit(s, req(c, %{key_id: other, est_tokens: 200}))

    assert {:ok, _} = Budgets.admit(s, req(c, %{key_id: other, est_tokens: 1}))

    assert {:error, %{code: :rate_limited}, _} =
             Budgets.admit(s, req(c, %{key_id: other, est_tokens: 1}))
  end

  test "review D #82: alert marks live until the window ends and are capped per budget and window",
       c do
    b = budget!(c, %{scope: :env, period: :hour, limit_tokens: 1_000, alert_thresholds: [50]})
    spend(c, 600)
    :ok = Budgets.after_request(snap(c), req(c))
    now = System.os_time(:second)

    assert [[wend]] = :ets.match(:ket_ai_limits, {{:alert, b.id, :_, :_, 50}, :"$1"})
    assert wend > now and wend <= now + 3_600
    assert [{_, 1, ^wend}] = :ets.match_object(:ket_ai_limits, {{:alertn, b.id, :_}, :_, :_})

    # an ended window's marks are swept
    :ets.insert(:ket_ai_limits, {{:alert, b.id, "", 0, 50}, now - 1})
    :ets.insert(:ket_ai_limits, {{:alertn, b.id, 0}, 3, now - 1})
    Concurrency.sweep()
    assert [] = :ets.lookup(:ket_ai_limits, {:alert, b.id, "", 0, 50})
    assert [] = :ets.lookup(:ket_ai_limits, {:alertn, b.id, 0})

    # at the cap no more marks or jobs
    u = budget!(c, %{scope: :user, period: :hour, limit_tokens: 10, alert_thresholds: [50]})
    a = Ket.ID.derive_user(c.env, :app_user, "a")
    spend(c, 10, 0, %{user: a})
    [[start]] = :ets.match(:ket_ai_limits, {{:alertn, b.id, :"$1"}, :_, :_})
    :ets.insert(:ket_ai_limits, {{:alertn, u.id, start}, 1_000, now + 3_600})
    jobs = length(Ket.Repo.all(Oban.Job))
    :ok = Budgets.after_request(snap(c), req(c, %{user_id: a}))
    assert [] = :ets.match(:ket_ai_limits, {{:alert, u.id, :_, :_, :_}, :_})
    assert length(Ket.Repo.all(Oban.Job)) == jobs
  end

  test "review D #82: stale cohort entries are kept (served while refreshed); admit surfaces real errors",
       c do
    k = {:coh, c.env, "coh_x", "usr_x"}
    :ets.insert(:ket_ai_limits, {k, true, System.monotonic_time(:millisecond) - 120_000})
    Concurrency.sweep()
    assert [{^k, true, _}] = :ets.lookup(:ket_ai_limits, k)

    {:ok, _} = Budgets.create_rate_limit(c.env, %{name: "e", scope: :env, rpm: 3, tpm: 1_000})
    # a malformed admission request is a bug, not "no limits table": it must not pass unchecked
    assert_raise ArgumentError, fn ->
      Budgets.admit(snap(c), req(c, %{env_id: c.env, est_tokens: :bad}))
    end
  end
end
