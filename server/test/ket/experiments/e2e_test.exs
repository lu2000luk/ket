defmodule Ket.Experiments.E2ETest do
  # An experiment end to end from a fixture (05 §8, #69): exposures and events from
  # `test/fixtures/experiments/e2e_checkout.json` in a fresh ClickHouse database, metric definitions, the pipeline,
  # results with guardrails (one-sided harm test, banners, the webhook alert once per new breach, the opt-in stop),
  # the readout, and the lifecycle draft -> running -> stopped -> concluded with conclude shipping the winner through
  # flags.update; over Ops, REST (`/api/v1`) and an MCP actor. Oban and the app env are node-global: not async.
  use Ket.AnalyticsCase, repo: true

  alias Ket.{Actor, Experiments, Ops, Tenancy}
  alias Ket.Experiments.Experiment
  alias Ket.Flags.{Eval, Payload, Store}
  alias Ket.QueryFixture, as: F
  alias Ket.Tenancy.{Member, Membership}

  @fixture Path.expand("../../fixtures/experiments/e2e_checkout.json", __DIR__)
  @zero "00000000-0000-0000-0000-000000000000"

  setup_all do
    fx = F.setup_db()
    Application.put_env(:ket, Experiments, ch: fx.w, database: fx.db, canon_fn: fx.canon)

    on_exit(fn ->
      Application.delete_env(:ket, Experiments)
      F.drop(fx)
    end)

    %{fx: fx, spec: @fixture |> File.read!() |> Jason.decode!()}
  end

  setup c do
    {:ok, org} = Tenancy.create_org(%{slug: "acme", name: "Acme"})
    {:ok, prj} = Tenancy.create_project(%{org_id: org.id, slug: "app", name: "App"})

    {:ok, env} =
      Tenancy.create_environment(%{project_id: prj.id, slug: "stg", name: "S", kind: :staging})

    mem = Repo.insert!(%Member{email: "a@b.c"})
    Repo.insert!(%Membership{org_id: org.id, member_id: mem.id, role: "admin"})

    opts = Ket.Jobs.options(false, Ket.Application.jobs())
    start_supervised!({Oban, Keyword.put(opts, :testing, :manual)})

    admin = %Actor{kind: :member, id: mem.id, org_id: org.id}
    mcp = %Actor{kind: :mcp, id: "key_x", org_id: org.id, on_behalf_of: mem.id}

    c = Map.merge(c, %{prj: prj, env: env.id, admin: admin, mcp: mcp})

    op!(c, "flags.create", %{project_id: prj.id, key: "f", name: "F", value_type: "boolean"})

    op!(c, "flags.update", %{
      env_id: env.id,
      key: "f",
      rules: [%{expr: "true", split: [["off", 50_000], ["on", 50_000]]}]
    })

    op!(c, "flags.toggle", %{env_id: env.id, key: "f", enabled: true})
    c
  end

  defp op!(c, name, params, actor \\ nil) do
    case Ops.run(name, actor || c.admin, params) do
      {:ok, out} -> out
      other -> flunk("#{name}: #{inspect(other)}")
    end
  end

  defp uuid(id, prefix) do
    {:ok, bin} = Ket.ID.decode(id, prefix)
    Ecto.UUID.load!(bin)
  end

  # the fixture's exposures and events, generated in ClickHouse (`numbers()`), never row by row
  defp seed(c, exp, start) do
    %{fx: fx, spec: spec} = c
    n = spec["units_per_arm"]
    envu = uuid(c.env, "env")
    t0 = start |> Calendar.strftime("%Y-%m-%d %H:%M:%S.%f") |> String.slice(0, 23)

    for {variant, arm} <- spec["arms"] do
      units = """
      SELECT toUUID(concat('00000000-0000-0000-0000-',
               leftPad(lower(hex(toUInt64(#{arm["first_user"]} + number))), 12, '0'))) AS uid,
             toDateTime64('#{t0}', 3, 'UTC') + toIntervalSecond(3600 + number) AS ts, number
      FROM numbers(#{n})
      """

      Ch.query!(fx.w, """
      INSERT INTO #{fx.db}.flag_exposures (env_id, flag_key, day, user_id, variant, flag_id, experiment_id,
        first_ts, last_ts, exposures, distinct_id, rule_id, flag_version, client_id, retention_days)
      SELECT toUUID('#{envu}'), 'f', toDate(ts), uid, '#{variant}', toUUID('#{uuid(exp.flag_id, "flg")}'),
        toUUID('#{uuid(exp.id, "exp")}'), ts, ts, 1, 'd', 'r1', 1, toUUID('#{@zero}'), 365
      FROM (#{units})
      """)

      for {event, pct} <- arm["events"] do
        props = props(spec, event)

        Ch.query!(
          fx.w,
          """
          INSERT INTO #{fx.db}.events (env_id, ts, event, uuid, distinct_id, user_id, session_id, is_bot,
            retention_days, received_at, properties)
          SELECT toUUID('#{envu}'), ts + toIntervalHour(#{spec["event_after_hours"][event]}), '#{event}',
            generateUUIDv4(number), 'd', uid, toUUID('#{@zero}'), 0, 365, ts, CAST('#{props}' AS JSON)
          FROM (#{units}) WHERE number % 100 < #{pct}
          """,
          [],
          settings: [insert_deduplicate: 0]
        )
      end
    end
  end

  defp props(spec, "purchase"), do: ~s({"revenue": #{spec["purchase_revenue"]}})
  defp props(_spec, _event), do: "{}"

  defp webhooks(type),
    do:
      Repo.all(from j in Oban.Job, where: j.worker == "Ket.Webhooks.Dispatch", select: j.args)
      |> Enum.filter(&(&1["type"] == type))

  # the 1/min limit of experiments.analyze: the test moves the last analysis back instead of waiting
  defp age_analysis(id),
    do:
      Repo.update_all(from(x in Experiment, where: x.id == ^id),
        set: [analyzed_at: DateTime.add(DateTime.utc_now(), -120)]
      )

  test "exposures -> metrics -> pipeline -> results with guardrails -> lifecycle -> ship", c do
    expected = c.spec["expected"]
    p = c.prj.id

    for {key, kind, d, extra} <- [
          {"purchase", "conversion", %{event: "purchase"}, %{}},
          {"revenue", "mean", %{event: "purchase", agg: "sum", property: "revenue"}, %{}},
          {"crash", "conversion", %{event: "crash"}, %{direction: "decrease"}},
          {"errors", "conversion", %{event: "error"}, %{direction: "decrease"}}
        ] do
      op!(
        c,
        "metrics.create",
        Map.merge(%{project_id: p, key: key, name: key, kind: kind, definition: d}, extra)
      )
    end

    # draft: nothing to analyze, the readout says so
    exp =
      op!(c, "experiments.create", %{
        env_id: c.env,
        key: "checkout",
        name: "Checkout",
        flag: "f",
        rule_id: "r1",
        primary_metric: "purchase",
        secondary_metrics: ["revenue"],
        guardrail_metrics: ["crash"],
        stop_on_guardrail: true
      })

    assert %{verdict: "no_data", facts: []} =
             op!(c, "experiments.readout", %{env_id: c.env, id: "checkout"})

    assert {:error, %{code: :invalid_input}} =
             Ops.run("experiments.analyze", c.admin, %{env_id: c.env, id: "checkout"})

    # running: the analysis window opens `start_hours_ago`
    assert %{status: :running, stop_reason: nil} =
             op!(c, "experiments.start", %{env_id: c.env, id: "checkout"})

    assert [%{"object" => %{"key" => "checkout", "restart" => false}}] =
             webhooks("experiment.started")

    start =
      DateTime.utc_now()
      |> DateTime.add(-c.spec["start_hours_ago"] * 3600)
      |> DateTime.truncate(:millisecond)

    Repo.update_all(from(x in Experiment, where: x.id == ^exp.id), set: [started_at: start])
    seed(c, exp, start)

    # 1. no breach: the primary metric wins, the flat guardrail holds
    r1 = op!(c, "experiments.analyze", %{env_id: c.env, id: "checkout"}).result
    assert r1.srm.ok and r1.srm.units == expected["units"] and r1.multi_exposed == 0
    assert r1.guardrails.breached == [] and r1.banners == []

    [primary, revenue, crash] = r1.metrics
    assert %{key: "purchase", role: "primary", variants: [off, on]} = primary
    assert_in_delta off.mean, expected["purchase_mean"]["off"], 1.0e-9
    assert_in_delta on.mean, expected["purchase_mean"]["on"], 1.0e-9
    assert %{significant: true, outcome: "win", cs: [lo, _]} = on
    assert lo > 0
    assert %{key: "revenue", exploratory: true, variants: [rev_off, rev_on]} = revenue
    assert_in_delta rev_off.mean, expected["revenue_mean"]["off"], 1.0e-9
    assert_in_delta rev_on.mean, expected["revenue_mean"]["on"], 1.0e-9
    assert %{key: "crash", role: "guardrail", variants: [_, %{harm: %{breached: false}}]} = crash

    ro = op!(c, "experiments.readout", %{env_id: c.env, id: "checkout"})
    assert %{verdict: v, recommended_variant: "on", banners: []} = ro
    assert v == expected["verdict_before_breach"]
    assert ro.summary =~ "Primary metric purchase: on vs off +200.00 %"
    assert ro.summary =~ "Guardrails (crash): no harm detected."
    assert ro.summary =~ "Recommendation: ship on."

    assert %{significant: true, outcome: "win", relative: true} =
             Enum.find(ro.facts, &(&1.key == "purchase"))

    assert webhooks("experiment.guardrail_breached") == []

    # 2. a harmed guardrail joins while running: one-sided harm test breached, banners, alert, opt-in stop
    op!(c, "experiments.update", %{
      env_id: c.env,
      id: "checkout",
      guardrail_metrics: ["crash", "errors"]
    })

    age_analysis(exp.id)
    r2 = op!(c, "experiments.analyze", %{env_id: c.env, id: "checkout"}).result

    assert [%{metric: met, key: "errors", variant: "on"}] = r2.guardrails.breached
    errors = Enum.find(r2.metrics, &(&1.key == "errors"))

    assert %{direction: "decrease", variants: [_, %{harm: %{breached: true, bound: bound}}]} =
             errors

    # decrease-is-better: harm is an increase, the lower end of the harm interval is past 0
    assert bound > 0

    assert ["guardrail_breached", "stopped_on_guardrail"] = Enum.map(r2.banners, & &1.code)
    assert Enum.all?(r2.banners, &(&1.level == "error"))

    assert %{status: :stopped, stop_reason: "guardrail", stopped_at: %DateTime{}} =
             op!(c, "experiments.get", %{env_id: c.env, id: "checkout"})

    assert [
             %{
               "object" => %{"new" => [%{"metric" => ^met, "variant" => "on"}], "stopped" => true}
             }
           ] =
             webhooks("experiment.guardrail_breached")

    assert [%{"object" => %{"reason" => "guardrail", "breached" => [_]}}] =
             webhooks("experiment.stopped")

    assert [%{actor_kind: "system", op: "experiments.stop", resource_id: rid}] =
             Repo.all(
               from a in Ket.Audit.Entry,
                 where: a.resource_type == "experiments" and a.actor_kind == "system"
             )

    assert rid == exp.id
    # the flag payload no longer tags exposures with the experiment
    %{payload: pl} = c.env |> Store.list_for_payload() |> Payload.build(server: true)
    assert Enum.find(pl["flags"], &(&1["key"] == "f"))["exp"] == nil

    # the readout recommends control; an MCP actor sees the same
    assert %{verdict: "guardrail_breached", recommended_variant: "off"} =
             ro2 = op!(c, "experiments.readout", %{env_id: c.env, id: "checkout"}, c.mcp)

    assert ro2.summary =~ "Guardrail errors: harm detected in on."
    assert ro2.verdict == expected["verdict_after_breach"]

    assert [_, _] = ro2.banners

    assert %{results: [%{result: %{"guardrails" => %{"breached" => [_]}}}, _]} =
             op!(c, "experiments.results", %{env_id: c.env, id: "checkout", limit: 5}, c.mcp)

    # 3. a stopped experiment can still be analyzed (window ends at the stop); the same breach alerts once
    age_analysis(exp.id)

    assert %{result: %{guardrails: %{breached: [_]}}} =
             op!(c, "experiments.analyze", %{env_id: c.env, id: "checkout"})

    assert length(webhooks("experiment.guardrail_breached")) == 1
    assert length(webhooks("experiment.stopped")) == 1

    # 4. conclude ships the winner through flags.update (the owner overrides the readout)
    assert %{experiment: %{status: :concluded, decision: %{"ship" => "on"}}, flag: flag} =
             op!(c, "experiments.conclude", %{
               env_id: c.env,
               id: "checkout",
               variant: "on",
               comment: "errors fixed in 2.1"
             })

    assert [%{"id" => "r1", "serve" => "on"} = rule] = flag.rules
    refute Map.has_key?(rule, "split")
    p2 = Payload.build(Store.list_for_payload(c.env), server: true).payload

    for u <- ~w(u1 u2 u3 u4 u5),
        do:
          assert(
            %{variant: "on", experiment_id: nil} =
              Eval.evaluate(p2, "f", %{"user" => %{"appId" => u}})
          )

    assert [%{"object" => %{"decision" => %{"ship" => "on"}}}] = webhooks("experiment.concluded")

    # concluded: read-only results (the final analysis already ran), the readout names the shipped variant
    assert {:error, %{code: :conflict}} =
             Ops.run("experiments.analyze", c.admin, %{env_id: c.env, id: "checkout"})

    assert %{status: "concluded", shipped_variant: "on"} =
             op!(c, "experiments.readout", %{env_id: c.env, id: "checkout"})
  end

  test "a concluded experiment without an analysis since it stopped takes one final analysis",
       c do
    op!(c, "metrics.create", %{
      project_id: c.prj.id,
      key: "purchase",
      name: "P",
      kind: "conversion",
      definition: %{event: "purchase"}
    })

    exp =
      op!(c, "experiments.create", %{
        env_id: c.env,
        key: "x",
        name: "X",
        flag: "f",
        rule_id: "r1",
        primary_metric: "purchase"
      })

    op!(c, "experiments.start", %{env_id: c.env, id: "x"})
    start = DateTime.add(DateTime.utc_now(), -c.spec["start_hours_ago"] * 3600)
    Repo.update_all(from(e in Experiment, where: e.id == ^exp.id), set: [started_at: start])
    seed(c, exp, start)

    assert %{status: :stopped, stop_reason: "manual"} =
             op!(c, "experiments.stop", %{env_id: c.env, id: "x"})

    assert [%{"object" => %{"reason" => "manual"}}] = webhooks("experiment.stopped")

    op!(c, "experiments.conclude", %{env_id: c.env, id: "x", variant: "on", apply_flag: false})

    assert %{result: %{srm: %{ok: true}}} =
             op!(c, "experiments.analyze", %{env_id: c.env, id: "x"})

    assert {:error, %{code: :conflict}} =
             Ops.run("experiments.analyze", c.admin, %{env_id: c.env, id: "x"})

    # the flag kept its split (apply_flag false)
    assert {:ok, %{rules: [%{"split" => [_, _]}]}} = Store.get(c.env, "f")
  end

  # the `/api/v1` Op router is not mounted yet (KetWeb.PathDispatch answers 404 until KetWeb.Endpoint exists): REST
  # exposure is each Op's `http` route in the generated OpenAPI document
  test "every experiments, metrics and layers Op is on REST (OpenAPI) and MCP" do
    paths = KetWeb.ApiSpec.spec().paths

    ops =
      Enum.filter(
        Ops.all(),
        &String.starts_with?(&1.name, ["experiments.", "metrics.", "layers."])
      )

    names = Enum.map(ops, & &1.name)

    for n <-
          ~w(experiments.readout experiments.analyze experiments.conclude experiments.restart metrics.create
                layers.create),
        do: assert(n in names)

    for op <- ops do
      assert :mcp in op.exposure and :rest in op.exposure, op.name
      assert {method, "/api/v1/" <> _ = path} = op.http
      oapi = Regex.replace(~r/:([a-z_][a-z0-9_]*)/, path, "{\\1}")
      assert %{operationId: id} = Map.fetch!(paths[oapi], method)
      assert id == op.name
    end
  end
end
