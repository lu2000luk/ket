defmodule Ket.Flags.RolloutsTest do
  # 05 §5.1: incremental rollout plans on a controlled clock (every call takes `now`), the plan never fighting a
  # human, the Ops, and that applied steps only ever add units.
  use Ket.RepoCase, async: true

  import Ecto.Query, only: [from: 2]

  alias Ket.{Actor, Error, Ops, Tenancy}
  alias Ket.Audit.Entry
  alias Ket.Flags.{Eval, Payload, Revision, RolloutPlan, Rollouts, Store}
  alias Ket.Flags.Jobs.RolloutTick
  alias Ket.Tenancy.{Member, ProjectGrant}

  @sys %Actor{kind: :system}
  @mem %Actor{kind: :member, id: "mem_01h455vb4pex5vsknk084sn02q"}
  @day 86_400_000
  @hour 3_600_000
  @t0 ~U[2026-12-01 09:00:00.000000Z]
  @rome %{"tz" => "Europe/Rome", "days" => [1, 2, 3, 4, 5], "from" => "09:00", "to" => "17:00"}

  setup do
    {:ok, org} = Tenancy.create_org(%{slug: "acme", name: "Acme"})
    {:ok, p} = Tenancy.create_project(%{org_id: org.id, slug: "app", name: "App"})

    {:ok, prod} =
      Tenancy.create_environment(%{project_id: p.id, slug: "prod", name: "P", kind: :production})

    {:ok, _} = Store.create(p.id, %{key: "f", name: "F", value_type: "boolean"}, @sys)

    {:ok, _} =
      Store.update(
        prod.id,
        "f",
        %{
          rules: [
            %{"expr" => ~s(user.props.plan == "pro"), "serve" => "on"},
            %{"expr" => "true", "rollout" => 0, "split" => [["on", 100_000]]}
          ]
        },
        @sys
      )

    {:ok, _} = Store.toggle(prod.id, "f", true, @sys)
    %{org: org, p: p, prod: prod.id}
  end

  defp set(c, rule_id, plan, now \\ @t0, actor \\ @mem),
    do: Rollouts.set(c.prod, "f", %{rule_id: rule_id, plan: plan}, actor, now)

  defp set!(c, rule_id, plan, now \\ @t0) do
    {:ok, p} = set(c, rule_id, plan, now)
    p
  end

  defp plan!(c, rule_id \\ "r2") do
    {:ok, p} = Rollouts.get(c.prod, %{key: "f", rule_id: rule_id})
    p
  end

  defp rule(c, id) do
    {:ok, f} = Store.get(c.prod, "f")
    Enum.find(f.rules, &(&1["id"] == id))
  end

  defp at(ms), do: DateTime.add(@t0, ms, :millisecond)

  defp invalid(result) do
    assert {:error, %Error{code: :invalid_input, details: %{errors: [e]}}} = result
    e.path
  end

  describe "steps plans" do
    test "advance on schedule, once each, audited as system on behalf of the creator", c do
      plan = %{
        "mode" => "steps",
        "steps" => [
          %{"at" => "2026-12-01T10:00:00Z", "rollout" => 1000},
          %{"after_ms" => @day, "rollout" => 10_000},
          %{"after_ms" => @day, "rollout" => 100_000}
        ]
      }

      p = set!(c, "r2", plan)
      assert %{status: :active, current_step: 0, next_at: ~U[2026-12-01 10:00:00.000000Z]} = p
      assert rule(c, "r2")["rollout"] == 0

      assert [
               %{step: 0, rollout: 1000, applied: false, due_at: ~U[2026-12-01 10:00:00.000000Z]},
               %{step: 1, rollout: 10_000, due_at: ~U[2026-12-02 10:00:00.000000Z]},
               %{step: 2, rollout: 100_000, due_at: ~U[2026-12-03 10:00:00.000000Z]}
             ] = Rollouts.schedule(p)

      assert Rollouts.tick(~U[2026-12-01 09:59:59.999999Z]) == 0
      assert Rollouts.tick(~U[2026-12-01 10:00:00.000000Z]) == 1
      assert rule(c, "r2")["rollout"] == 1000
      # the step moved next_at: the same minute again applies nothing
      assert Rollouts.tick(~U[2026-12-01 10:00:30.000000Z]) == 0

      assert %{current_step: 1, applied_rollout: 1000, next_at: ~U[2026-12-02 10:00:00.000000Z]} =
               plan!(c)

      assert Rollouts.tick(~U[2026-12-02 09:59:00.000000Z]) == 0
      assert Rollouts.tick(~U[2026-12-02 10:00:00.000000Z]) == 1
      assert rule(c, "r2")["rollout"] == 10_000
      assert Rollouts.tick(~U[2026-12-03 10:00:00.000000Z]) == 1
      assert rule(c, "r2")["rollout"] == 100_000
      assert %{status: :completed, current_step: 3, next_at: nil} = plan!(c)
      assert Rollouts.tick(~U[2027-01-01 00:00:00.000000Z]) == 0

      {:ok, [rev | _]} = Store.revisions(c.prod, "f")
      assert {rev.actor_kind, rev.actor_id} == {"system", "system"}

      steps = Repo.all(from e in Entry, where: e.op == "flags.rollout_step")

      assert steps |> Enum.map(& &1.changes["current_step"]) |> Enum.sort() == [
               [0, 1],
               [1, 2],
               [2, 3]
             ]

      assert Enum.all?(
               steps,
               &match?(
                 %{actor_kind: "system", on_behalf_of: "mem_01h455vb4pex5vsknk084sn02q"},
                 &1
               )
             )

      assert hd(steps).env_id == c.prod
    end

    test "a first step due now is applied at once; a serve rule becomes a split", c do
      p = set!(c, "r1", %{"mode" => "steps", "steps" => [%{"rollout" => 5000}]})
      assert %{status: :completed, current_step: 1} = p
      r1 = rule(c, "r1")

      assert {r1["rollout"], r1["split"], Map.has_key?(r1, "serve")} ==
               {5000, [["on", 100_000]], false}
    end

    test "$default: a variant default gets the plan's split", c do
      plan = %{
        "mode" => "steps",
        "steps" => [%{"rollout" => 2000}, %{"after_ms" => @hour, "rollout" => 4000}],
        "split" => [["on", 100_000]]
      }

      set!(c, "$default", plan)
      {:ok, f} = Store.get(c.prod, "f")
      assert f.default_serve == %{"rollout" => 2000, "split" => [["on", 100_000]]}
      assert Rollouts.tick(at(@hour)) == 1
      {:ok, f} = Store.get(c.prod, "f")
      assert f.default_serve["rollout"] == 4000
    end

    test "applied steps only add units, and keep the rest of the state", c do
      plan = %{
        "mode" => "steps",
        "steps" => [
          %{"rollout" => 1000},
          %{"after_ms" => @hour, "rollout" => 10_000},
          %{"after_ms" => @hour, "rollout" => 50_000},
          %{"after_ms" => @hour, "rollout" => 100_000}
        ]
      }

      set!(c, "r2", plan)

      sets =
        for i <- 0..3 do
          if i > 0, do: assert(Rollouts.tick(at(i * @hour)) == 1)
          on(c)
        end

      assert sets
             |> Enum.chunk_every(2, 1, :discard)
             |> Enum.all?(fn [a, b] -> MapSet.subset?(a, b) end)

      assert MapSet.size(List.last(sets)) == 300
      assert MapSet.size(Enum.at(sets, 2)) in 100..200
      assert rule(c, "r1")["serve"] == "on"
    end
  end

  defp on(c) do
    %{payload: payload} = Payload.build(Store.list_for_payload(c.prod), env: c.prod, version: 1)
    loaded = Eval.load(payload)

    for i <- 1..300,
        Eval.evaluate(loaded, "f", %{"user" => %{"appId" => "u#{i}"}}).variant == "on",
        into: MapSet.new(),
        do: i
  end

  describe "linear plans" do
    test "from, from + step, ... to, every every_ms", c do
      plan = %{
        "mode" => "linear",
        "from" => 1000,
        "to" => 100_000,
        "step" => 25_000,
        "every_ms" => @hour
      }

      p = set!(c, "r2", plan)
      assert %{current_step: 1, applied_rollout: 1000} = p

      assert Enum.map(Rollouts.schedule(p), &{&1.rollout, &1.applied, &1.due_at}) == [
               {1000, true, nil},
               {26_000, false, at(@hour)},
               {51_000, false, at(2 * @hour)},
               {76_000, false, at(3 * @hour)},
               {100_000, false, at(4 * @hour)}
             ]

      for {h, r} <- [{1, 26_000}, {2, 51_000}, {3, 76_000}, {4, 100_000}] do
        assert Rollouts.tick(at(h * @hour)) == 1
        assert rule(c, "r2")["rollout"] == r
      end

      assert plan!(c).status == :completed
    end

    test "start_at delays the first step", c do
      plan = %{
        "mode" => "linear",
        "from" => 0,
        "to" => 100_000,
        "step" => 50_000,
        "every_ms" => @day,
        "start_at" => "2026-12-02T09:00:00Z"
      }

      assert %{current_step: 0, next_at: ~U[2026-12-02 09:00:00.000000Z]} = set!(c, "r2", plan)
      assert Rollouts.tick(~U[2026-12-02 09:00:00.000000Z]) == 1
      assert plan!(c).next_at == ~U[2026-12-03 09:00:00.000000Z]
    end
  end

  describe "business hours" do
    test "a due step waits for the next window in the plan's time zone (DST included)" do
      p = %{"business_hours" => @rome}
      assert Date.day_of_week(~D[2026-12-05]) == 6
      # Saturday → Monday 09:00 Rome (CET, UTC+1)
      assert Rollouts.in_hours(~U[2026-12-05 10:00:00.000000Z], p) ==
               ~U[2026-12-07 08:00:00.000000Z]

      assert Rollouts.in_hours(~U[2026-12-07 07:00:00.000000Z], p) ==
               ~U[2026-12-07 08:00:00.000000Z]

      assert Rollouts.in_hours(~U[2026-12-07 12:34:00.000000Z], p) ==
               ~U[2026-12-07 12:34:00.000000Z]

      # `to` is exclusive: 17:00 Rome on Monday → Tuesday 09:00
      assert Rollouts.in_hours(~U[2026-12-07 16:00:00.000000Z], p) ==
               ~U[2026-12-08 08:00:00.000000Z]

      # summer (CEST, UTC+2)
      assert Rollouts.in_hours(~U[2027-06-07 06:00:00.000000Z], p) ==
               ~U[2027-06-07 07:00:00.000000Z]

      assert Rollouts.in_hours(~U[2027-06-07 07:00:00.000000Z], p) ==
               ~U[2027-06-07 07:00:00.000000Z]

      assert Rollouts.in_hours(@t0, %{}) == @t0
    end

    test "next_at honors them", c do
      plan = %{
        "mode" => "steps",
        "steps" => [
          %{"at" => "2026-12-05T10:00:00Z", "rollout" => 1000},
          %{"after_ms" => @hour, "rollout" => 2000}
        ],
        "business_hours" => @rome
      }

      assert set!(c, "r2", plan).next_at == ~U[2026-12-07 08:00:00.000000Z]
      assert Rollouts.tick(~U[2026-12-06 12:00:00.000000Z]) == 0
      assert Rollouts.tick(~U[2026-12-07 08:00:00.000000Z]) == 1
      assert plan!(c).next_at == ~U[2026-12-07 09:00:00.000000Z]
    end
  end

  describe "never fights a human (05 §5.1)" do
    setup c do
      plan = %{
        "mode" => "steps",
        "steps" => [%{"rollout" => 1000}, %{"after_ms" => @day, "rollout" => 5000}]
      }

      %{plan: set!(c, "r2", plan)}
    end

    test "a manual rollout change pauses the plan; resume continues from the current step", c do
      {:ok, _} = Store.update(c.prod, "f", %{targets: %{"on" => ["u9"]}}, @mem)
      assert plan!(c).status == :active

      {:ok, f} = Store.get(c.prod, "f")
      rules = Enum.map(f.rules, &if(&1["id"] == "r2", do: Map.put(&1, "rollout", 3000), else: &1))
      {:ok, _} = Store.update(c.prod, "f", %{rules: rules}, @mem)

      assert %{
               status: :paused,
               next_at: nil,
               halt_reason: %{"reason" => "manual_override", "by" => by}
             } =
               plan!(c)

      assert by == @mem.id
      assert Rollouts.tick(at(2 * @day)) == 0
      assert rule(c, "r2")["rollout"] == 3000

      assert {:ok, %{status: :active, next_at: next}} =
               Rollouts.resume(c.prod, %{key: "f", rule_id: "r2"}, @mem, at(2 * @day))

      assert next == at(2 * @day)
      assert Rollouts.tick(at(2 * @day)) == 1
      assert rule(c, "r2")["rollout"] == 5000
      assert plan!(c).status == :completed
    end

    test "the kill switch pauses it; turning the flag on does not", c do
      {:ok, _} = Store.toggle(c.prod, "f", false, @mem)
      assert %{status: :paused, halt_reason: %{"reason" => "kill_switch"}} = plan!(c)
      {:ok, _} = Rollouts.resume(c.prod, %{key: "f", rule_id: "r2"}, @mem, at(@day))
      {:ok, _} = Store.toggle(c.prod, "f", true, @mem)
      assert plan!(c).status == :active
    end

    test "removing the rule pauses it", c do
      {:ok, f} = Store.get(c.prod, "f")
      {:ok, _} = Store.update(c.prod, "f", %{rules: Enum.take(f.rules, 1)}, @mem)
      assert %{status: :paused, halt_reason: %{"reason" => "rule_missing"}} = plan!(c)
    end

    test "a tick does not apply a plan paused or replaced after it was selected", c do
      stale = plan!(c)
      {:ok, f} = Store.get(c.prod, "f")
      rules = Enum.map(f.rules, &if(&1["id"] == "r2", do: Map.put(&1, "rollout", 3000), else: &1))
      {:ok, _} = Store.update(c.prod, "f", %{rules: rules}, @mem)

      refute Rollouts.tick_one(stale, at(@day))
      assert rule(c, "r2")["rollout"] == 3000
      assert %{status: :paused, halt_reason: %{"reason" => "manual_override"}} = plan!(c)

      # replaced by a plan whose first step is not due yet
      later = %{
        "mode" => "steps",
        "steps" => [%{"at" => "2027-01-01T00:00:00Z", "rollout" => 9000}]
      }

      _ = set!(c, "r2", later, at(@day))
      refute Rollouts.tick_one(%{stale | status: :active, current_step: 0}, at(@day))
      assert rule(c, "r2")["rollout"] == 3000
    end

    test "a revision version conflict leaves the plan due for the next tick", c do
      {:ok, f} = Store.get(c.prod, "f")

      Repo.insert!(%Revision{
        id: Revision.new_id(),
        flag_id: plan!(c).flag_id,
        env_id: c.prod,
        version: f.version + 1,
        state: %{},
        actor_kind: "member",
        actor_id: @mem.id
      })

      assert Rollouts.tick(at(@day)) == 0
      assert %{status: :active, current_step: 1} = plan!(c)
      assert rule(c, "r2")["rollout"] == 1000
    end

    test "a step that cannot apply pauses the plan with the error", c do
      {:ok, _} = Store.archive(c.p.id, "f", @sys)
      assert Rollouts.tick(at(@day)) == 0
      assert %{status: :paused, halt_reason: %{"reason" => "error", "message" => msg}} = plan!(c)
      assert msg =~ "archived"
    end

    test "pause, advance, cancel; statuses guard each action", c do
      ref = %{key: "f", rule_id: "r2"}
      assert {:ok, %{status: :paused}} = Rollouts.pause(c.prod, ref, @mem, "hold", at(1))
      assert %{"reason" => "manual", "comment" => "hold"} = plan!(c).halt_reason
      assert {:error, %Error{code: :conflict}} = Rollouts.pause(c.prod, ref, @mem)

      assert {:ok, %{status: :completed, current_step: 2}} =
               Rollouts.advance(c.prod, ref, @mem, at(2))

      assert rule(c, "r2")["rollout"] == 5000
      assert {:error, %Error{code: :conflict}} = Rollouts.cancel(c.prod, ref, @mem)
      assert {:error, %Error{code: :conflict}} = Rollouts.advance(c.prod, ref, @mem)

      set!(c, "r2", %{
        "mode" => "steps",
        "steps" => [%{"at" => "2030-01-01T00:00:00Z", "rollout" => 1}]
      })

      assert {:ok, %{status: :cancelled, next_at: nil}} = Rollouts.cancel(c.prod, ref, @mem)
      assert {:error, %Error{code: :not_found}} = Rollouts.get(c.prod, %{id: "frp_nope"})
    end
  end

  describe "validation" do
    test "plan, rule and guards are checked at set", c do
      steps = fn s -> %{"mode" => "steps", "steps" => s} end

      lin = %{
        "mode" => "linear",
        "from" => 0,
        "to" => 100_000,
        "step" => 50_000,
        "every_ms" => @hour
      }

      assert invalid(set(c, "r2", %{"mode" => "x"})) == "plan.mode"
      assert invalid(set(c, "r2", steps.([]))) == "plan.steps"
      assert invalid(set(c, "r2", steps.([%{"rollout" => 100_001}]))) == "plan.steps[0].rollout"

      assert invalid(set(c, "r2", steps.([%{"rollout" => 1, "at" => "soon"}]))) ==
               "plan.steps[0].at"

      assert invalid(
               set(
                 c,
                 "r2",
                 steps.([%{"rollout" => 1, "at" => "2027-01-01T00:00:00Z", "after_ms" => 1}])
               )
             ) ==
               "plan.steps[0]"

      assert invalid(set(c, "r2", steps.([%{"rollout" => 1, "nope" => 1}]))) == "plan.steps[0]"
      assert invalid(set(c, "r2", Map.put(lin, "step", 1))) == "plan.step"
      assert invalid(set(c, "r2", Map.put(lin, "every_ms", 1000))) == "plan.every_ms"
      assert invalid(set(c, "r2", Map.put(lin, "to", 0))) == "plan.to"

      bad_tz = Map.put(lin, "business_hours", %{@rome | "tz" => "Mars/Olympus"})
      assert invalid(set(c, "r2", bad_tz)) == "plan.business_hours.tz"
      bad_days = Map.put(lin, "business_hours", %{@rome | "days" => [0]})
      assert invalid(set(c, "r2", bad_days)) == "plan.business_hours.days"
      bad_hours = Map.put(lin, "business_hours", %{@rome | "from" => "18:00"})
      assert invalid(set(c, "r2", bad_hours)) == "plan.business_hours"
      assert invalid(set(c, "r2", Map.put(lin, "split", [["nope", 100_000]]))) == "plan.split"
      assert invalid(set(c, "r9", lin)) == "rule_id"
      assert invalid(set(c, "bad id", lin)) == "rule_id"

      assert invalid(
               Rollouts.set(
                 c.prod,
                 "f",
                 %{
                   rule_id: "r2",
                   plan: lin,
                   guards: [%{"metric" => "$crash_rate", "action" => "explode"}]
                 },
                 @mem
               )
             ) == "guards[0].action"

      assert {:error, %Error{code: :not_found}} =
               Rollouts.set(c.prod, "nope", %{rule_id: "r2", plan: lin}, @mem)

      assert Repo.aggregate(RolloutPlan, :count) == 0
    end

    test "guards are stored; setting again replaces the plan", c do
      lin = %{
        "mode" => "linear",
        "from" => 0,
        "to" => 100_000,
        "step" => 50_000,
        "every_ms" => @hour
      }

      guard = %{
        "metric" => "$crash_rate",
        "max_relative_increase" => 0.1,
        "min_units" => 500,
        "action" => "rollback"
      }

      {:ok, p} =
        Rollouts.set(c.prod, "f", %{rule_id: "r2", plan: lin, guards: [guard]}, @mem, @t0)

      assert p.guards == [guard]
      # a guarded step needs a recent, error-free guard check
      assert Rollouts.tick(at(@hour)) == 0
      :ok = Rollouts.record_guards(p, [], at(@hour))
      assert Rollouts.tick(at(@hour)) == 1

      p2 =
        set!(
          c,
          "r2",
          %{"mode" => "steps", "steps" => [%{"after_ms" => @hour, "rollout" => 7}]},
          at(@hour)
        )

      assert {p2.id, p2.current_step, p2.guards} == {p.id, 0, []}
      assert Repo.aggregate(RolloutPlan, :count) == 1
    end
  end

  describe "Ops" do
    setup c do
      mem = Repo.insert!(%Member{email: "a#{System.unique_integer([:positive])}@b.c"})
      Repo.insert!(%ProjectGrant{project_id: c.p.id, member_id: mem.id, role: "project_admin"})
      %{admin: %Actor{kind: :member, id: mem.id, org_id: c.org.id, request_id: "req-1"}}
    end

    test "set, get, list, pause, resume, advance, cancel; audited; dry_run stores nothing", c do
      ref = %{"env_id" => c.prod, "key" => "f", "rule_id" => "r2"}

      plan = %{
        "mode" => "steps",
        "steps" => [
          %{"rollout" => 1000},
          %{"after_ms" => @day, "rollout" => 20_000},
          %{"after_ms" => @day, "rollout" => 100_000}
        ]
      }

      assert {:ok, %{current_step: 1, schedule: [_, _, _]}} =
               Ops.run(
                 "flags.set_rollout_plan",
                 c.admin,
                 Map.merge(ref, %{"plan" => plan, "dry_run" => true})
               )

      assert Repo.aggregate(RolloutPlan, :count) == 0
      assert rule(c, "r2")["rollout"] == 0

      assert {:ok, %{id: "frp_" <> _, status: :active, current_step: 1, key: "f"}} =
               Ops.run("flags.set_rollout_plan", c.admin, Map.put(ref, "plan", plan))

      assert rule(c, "r2")["rollout"] == 1000
      assert {:ok, %{applied_rollout: 1000}} = Ops.run("flags.get_rollout_plan", c.admin, ref)

      assert {:ok, %{plans: [%{rule_id: "r2"}], next: nil}} =
               Ops.run("flags.list_rollout_plans", c.admin, %{
                 "env_id" => c.prod,
                 "status" => "active"
               })

      assert {:ok, %{plans: []}} =
               Ops.run("flags.list_rollout_plans", c.admin, %{
                 "env_id" => c.prod,
                 "key" => "other"
               })

      assert {:ok, %{status: :paused}} =
               Ops.run("flags.pause_rollout", c.admin, Map.put(ref, "comment", "hold"))

      assert {:ok, %{status: :active}} = Ops.run("flags.resume_rollout", c.admin, ref)
      assert {:ok, %{current_step: 2}} = Ops.run("flags.advance_rollout", c.admin, ref)
      assert rule(c, "r2")["rollout"] == 20_000
      assert {:ok, %{status: :cancelled}} = Ops.run("flags.cancel_rollout", c.admin, ref)

      assert {:error, %Error{code: :conflict}} = Ops.run("flags.resume_rollout", c.admin, ref)

      ops =
        Repo.all(from e in Entry, where: e.actor_id == ^c.admin.id, select: e.op)
        |> Enum.filter(&String.contains?(&1, "rollout"))

      assert ops --
               ~w(flags.set_rollout_plan flags.set_rollout_plan flags.pause_rollout flags.resume_rollout
                       flags.advance_rollout flags.cancel_rollout) == []

      assert length(ops) == 6
    end

    test "a script needs allow_script_control to set, advance or resume a plan", c do
      ref = %{"env_id" => c.prod, "key" => "f", "rule_id" => "r2"}

      plan = %{
        "mode" => "steps",
        "steps" => [%{"rollout" => 1}, %{"after_ms" => @day, "rollout" => 2}]
      }

      script = %Actor{
        kind: :script,
        id: "scv_x",
        org_id: c.org.id,
        scopes: ["flags:write"],
        env_ids: [c.prod]
      }

      {:ok, _} = Ops.run("flags.set_rollout_plan", c.admin, Map.put(ref, "plan", plan))
      {:ok, _} = Ops.run("flags.pause_rollout", c.admin, ref)

      for {op, params} <- [
            {"flags.set_rollout_plan", Map.put(ref, "plan", plan)},
            {"flags.advance_rollout", ref},
            {"flags.resume_rollout", ref}
          ] do
        assert {:error, %Error{code: :forbidden, details: %{reason: "script_control_disabled"}}} =
                 Ops.run(op, script, params)
      end

      assert rule(c, "r2")["rollout"] == 1
      {:ok, _} = Store.update(c.prod, "f", %{allow_script_control: true}, @sys)
      assert {:ok, %{status: :active}} = Ops.run("flags.resume_rollout", script, ref)
    end

    test "flags:write is needed to set a plan; agents confirm in production", c do
      actor = %Actor{
        kind: :script,
        id: "scv_x",
        org_id: c.org.id,
        scopes: ["flags:read"],
        env_ids: [c.prod]
      }

      params = %{
        "env_id" => c.prod,
        "key" => "f",
        "rule_id" => "r2",
        "plan" => %{"mode" => "steps", "steps" => [%{"rollout" => 1}]}
      }

      assert {:error, %Error{code: :forbidden}} = Ops.run("flags.set_rollout_plan", actor, params)

      agent = %Actor{kind: :agent, id: "agt_x", org_id: c.org.id, on_behalf_of: c.admin.id}

      assert {:error, %Error{code: :confirmation_required}} =
               Ops.run("flags.set_rollout_plan", agent, params)
    end
  end

  test "the tick worker runs a tick" do
    assert RolloutTick.perform(%Oban.Job{}) == :ok
    assert RolloutTick.cron() == {"* * * * *", RolloutTick}
  end
end
