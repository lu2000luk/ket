defmodule Ket.Scripts.HookCatalogTest do
  use ExUnit.Case, async: true

  alias Ket.Scripts.Bridge.Catalog, as: Ops
  alias Ket.Scripts.HookCatalog, as: C
  alias Mix.Tasks.Ket.Gen.Hooks, as: GenHooks

  # Pinned: an index never changes once released (append new families at the end).
  @indexes ~w(events.trigger events.transform users.created users.identified users.merged users.deleted
              sessions.ended cohorts.entered cohorts.left crash.report crash.beforeGroup crash.issueCreated
              crash.regressed feedback.submitted feedback.surveyResponse ai.conversation.newMessage
              ai.conversation.started ai.conversation.ended ai.onRequest.initialPickModel ai.onRequest.beforeSend
              ai.onRequest.onError ai.provider.convertRequest ai.provider.convertResponse ai.provider.convertStream
              ai.provider.convertError ai.onResponse ai.satisfactionEstimated ai.budgetExceeded ai.eval.score
              flags.evaluate schedules.cron jobs.run computed.compute http.route webhooks.receive
              messaging.beforeSend journeys.node insights.transform policies.target policies.decide
              dataset.preprocess ai.onRequest.resolveAlias messaging.provider.send messaging.provider.callback
              ui.props krm.statusChanged krm.checkChanged krm.configApplied
              railway.deployChanged railway.replicasChanged railway.scaleApplied
              cloudflare.workerException cloudflare.deployChanged cloudflare.deliveryChanged)

  @keyed ~w(events.trigger cohorts.entered cohorts.left ai.provider.convertRequest ai.provider.convertResponse
            ai.provider.convertStream ai.provider.convertError flags.evaluate schedules.cron jobs.run
            computed.compute http.route webhooks.receive journeys.node insights.transform policies.target
            policies.decide messaging.provider.send messaging.provider.callback ui.props)

  @sync_only ~w(ai.provider.convertRequest ai.provider.convertResponse ai.provider.convertStream
                ai.provider.convertError journeys.node insights.transform dataset.preprocess messaging.provider.send
                messaging.provider.callback)

  defp reason(hook_id) do
    assert {:error, %Ket.Error{code: :invalid_input, details: %{reason: r}}} = C.parse_id(hook_id)
    r
  end

  test "indexes are unique and pinned" do
    assert Enum.map(C.families(), &{&1.id, &1.index}) == Enum.with_index(@indexes)
  end

  test "cacheable families (03 §6.4): a result, not http.route or a provider conversion" do
    cacheable = for f <- C.families(), f.cacheable?, do: f.id

    assert "ai.onRequest.initialPickModel" in cacheable and "flags.evaluate" in cacheable
    assert "computed.compute" in cacheable

    refute Enum.any?(
             cacheable,
             &(&1 == "http.route" or String.starts_with?(&1, "ai.provider.") or
                 &1 == "crash.report")
           )

    {:ok, pick} = C.family("ai.onRequest.initialPickModel")
    assert pick.dep_roots == ~w(user config env input request conversation)
    {:ok, flag} = C.family("flags.evaluate")
    assert flag.dep_roots == ~w(user config env input)

    # R-27: the stage-4b resolver is cacheable with the AI request roots, has no effects and fails open
    {:ok, ra} = C.family("ai.onRequest.resolveAlias")
    assert ra.cacheable? and ra.dep_roots == pick.dep_roots
    assert %{effects_allowed: [], fail_mode: :open, fanout: :pick} = ra.sync
    assert {ra.sync.default_timeout_ms, ra.sync.max_timeout_ms} == {20, 200}
    {:ok, route} = C.family("http.route")
    assert route.dep_roots == []
  end

  test "every family has exactly the §6.1 fields" do
    for f <- C.families() do
      assert Map.keys(f) |> Enum.sort() ==
               Enum.sort(
                 ~w(id index api fires call_site keyed? request_path? always_durable? no_background
                            sync background ctx_schema ops_allowed max_handlers tier cacheable? dep_roots test)a
               )

      assert Map.keys(f.sync) |> Enum.sort() ==
               Enum.sort(
                 ~w(default_timeout_ms max_timeout_ms decide_default_timeout_ms decide_max_timeout_ms
                            fail_mode allow_fail_closed? fanout waits_before result_schema effects_allowed)a
               )

      assert f.sync.default_timeout_ms <= f.sync.max_timeout_ms
      assert f.sync.fail_mode in [:open, :closed, :log, :retry]
      assert f.tier in [:v1, :later]
      assert C.family(f.id) == {:ok, f}
    end

    assert C.family("nope") == :error
  end

  test "grammar: every family, sync and background, keyed and unkeyed" do
    for f <- C.families() do
      key = if f.keyed?, do: "k.with:dots and spaces"
      suffix = if key, do: ":" <> key, else: ""

      assert C.parse_id(f.id <> suffix) == {:ok, %{family: f.id, variant: :sync, key: key}}

      if f.id in @sync_only do
        assert reason(f.id <> ".background" <> suffix) == "no_background_variant"
      else
        assert C.parse_id(f.id <> ".background" <> suffix) ==
                 {:ok, %{family: f.id, variant: :background, key: key}}
      end

      if f.keyed? do
        assert reason(f.id) == "key_required"
        assert reason(f.id <> ":") == "key_required"
      else
        assert reason(f.id <> ":x") == "key_forbidden"
      end
    end

    assert Enum.filter(C.families(), & &1.keyed?) |> Enum.map(& &1.id) |> Enum.sort() ==
             Enum.sort(@keyed)

    assert Enum.filter(C.families(), & &1.no_background) |> Enum.map(& &1.id) |> Enum.sort() ==
             Enum.sort(@sync_only)

    assert C.parse_id("journeys.node:lead_score") ==
             {:ok, %{family: "journeys.node", variant: :sync, key: "lead_score"}}

    assert reason("journeys.node.background:lead_score") == "no_background_variant"

    assert C.parse_id("http.route.background:GET /x/:id") ==
             {:ok, %{family: "http.route", variant: :background, key: "GET /x/:id"}}

    for bad <- [
          "crash.nope",
          "crash",
          "",
          ".background",
          "crash.report.background.background",
          "events:signup"
        ],
        do: assert(reason(bad) == "unknown_hook")

    assert reason(42) == "unknown_hook"
  end

  test "background entries are derived from sync" do
    for f <- C.families() do
      cond do
        f.no_background ->
          assert f.background == nil and f.ops_allowed.background == nil
          assert C.variant(f, :background) == nil

        f.always_durable? ->
          assert f.background.effects_allowed == f.sync.effects_allowed
          assert C.variant(f, :background) == %{C.variant(f, :sync) | variant: :background}
          assert C.variant(f, :sync).durable?

        true ->
          expected =
            Enum.reject(
              f.sync.effects_allowed,
              &(&1 in C.background_rejected() or &1 =~ ~r/^messaging\./)
            )

          assert f.background.effects_allowed == expected
          v = C.variant(f, :background)
          assert {v.default_timeout_ms, v.max_timeout_ms} == {5_000, 30_000}
          assert {v.durable.default_timeout_ms, v.durable.max_timeout_ms} == {30_000, 900_000}
          assert v.result_schema == nil and v.max_handlers == 20
      end
    end

    {:ok, before_send} = C.family("ai.onRequest.beforeSend")
    assert C.variant(before_send, :background).effects_allowed == []
    {:ok, report} = C.family("crash.report")
    refute "crash.skip_alerts" in report.background.effects_allowed
    assert "crash.set_priority" in report.background.effects_allowed
    {:ok, messaging} = C.family("messaging.beforeSend")
    assert messaging.background.effects_allowed == []
  end

  test "sync variant: §6.2 values and §5.4 limits" do
    {:ok, f} = C.family("ai.conversation.newMessage")
    v = C.variant(f, :sync)
    assert {v.default_timeout_ms, v.max_timeout_ms} == {50, 500}
    assert {v.decide_default_timeout_ms, v.decide_max_timeout_ms} == {400, 1_000}
    assert v.max_handlers == 3 and v.limits.bridge_calls == 10 and v.fanout == :chain

    {:ok, f} = C.family("ai.provider.convertStream")
    assert %{max_handlers: 1, fanout: :single, fail_mode: :closed} = C.variant(f, :sync)

    # R-28: script email providers, one handler per slug, no cache, no transactional send from inside
    for {id, timeouts} <- [
          {"messaging.provider.send", {10_000, 30_000}},
          {"messaging.provider.callback", {2_000, 10_000}}
        ] do
      {:ok, f} = C.family(id)
      v = C.variant(f, :sync)
      assert %{max_handlers: 1, fanout: :single, fail_mode: :closed, effects_allowed: []} = v
      assert {v.default_timeout_ms, v.max_timeout_ms} == timeouts
      refute f.cacheable? or f.request_path?
      refute "messages.send" in f.ops_allowed.sync
      assert "net.fetch" in f.ops_allowed.sync
    end

    # 05 §11.1.1 (R-28): one handler per slug; the definition's own timeout bounds it (up to the durable 15 min)
    {:ok, f} = C.family("journeys.node")

    assert %{max_handlers: 1, fanout: :single, fail_mode: :closed, max_timeout_ms: 900_000} =
             C.variant(f, :sync)

    assert f.sync.effects_allowed == ["journeys.set_var"] and
             f.sync.result_schema == "JourneyNodeResult"

    {:ok, f} = C.family("users.deleted")

    assert %{default_timeout_ms: 60_000, max_timeout_ms: 900_000, durable?: true} =
             C.variant(f, :sync)

    {:ok, f} = C.family("insights.transform")
    assert f.ops_allowed.sync == []

    {:ok, f} = C.family("ai.onRequest.beforeSend")
    assert C.variant(f, :sync).allow_fail_closed?
  end

  test "every effect and op name is known" do
    ops = MapSet.new(Ops.names())

    for f <- C.families(), v <- [:sync, :background] do
      fx = (Map.fetch!(f, v) || %{effects_allowed: []}).effects_allowed

      assert fx -- C.effects() == [],
             "#{f.id} #{v}: unknown effects #{inspect(fx -- C.effects())}"

      assert Enum.uniq(fx) == fx
    end

    for f <- C.families(),
        v <- [:sync, :background],
        op <- f.ops_allowed[v] || [],
        do: assert(op in ops, "#{f.id} #{v}: unknown op #{op}")

    assert C.background_rejected() -- C.effects() == []
  end

  test "committed hooks.json and docs/reference/hooks.md are up to date (run `mix ket.gen.hooks`)" do
    for {path, text} <- GenHooks.outputs() do
      assert File.read!(path) == text, "#{path} is stale: run `mix ket.gen.hooks`"
    end

    assert %{"families" => fams} = Jason.decode!(C.hooks_json())
    assert length(fams) == length(C.families())
  end

  test "request-path sync hooks may not toggle flags; other variants may (03 §9.4)" do
    for f <- C.families(), f.id != "insights.transform" do
      sync = f.ops_allowed.sync
      assert "user.kv.get" in sync, f.id

      for op <-
            ~w(flags.set_state flags.set_rollout_plan flags.pause_rollout flags.advance_rollout) do
        if f.request_path?, do: refute(op in sync, f.id), else: assert(op in sync, f.id)
      end

      assert "flags.get_rollout_plan" in sync, f.id

      if bg = f.ops_allowed.background, do: assert("flags.set_state" in bg, f.id)
    end

    assert C.limits(:request_path).bridge_calls == 10
    assert C.limits(:durable).response_bytes == 33_554_432
  end
end
