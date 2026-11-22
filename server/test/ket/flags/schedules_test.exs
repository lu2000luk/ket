defmodule Ket.Flags.SchedulesTest do
  # 05 §5.3: scheduled flag changes on a controlled clock (every call takes `now`): applied on time and once,
  # late after downtime (the rows outlive the node), same-minute order, re-validation at apply, the Ops. Oban is
  # node-global (the failure webhook): not async.
  use Ket.RepoCase, async: false

  alias Ket.{Actor, Error, Ops, Tenancy}
  alias Ket.Audit.Entry
  alias Ket.Flags.Jobs.RolloutTick
  alias Ket.Flags.{ScheduledChange, Schedules, Store}
  alias Ket.Tenancy.{Member, ProjectGrant}

  @sys %Actor{kind: :system}
  @t0 ~U[2026-12-01 09:00:00.000000Z]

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
        %{rules: [%{"expr" => ~s(user.props.plan == "pro"), "serve" => "on"}]},
        @sys
      )

    mem = Repo.insert!(%Member{email: "a#{System.unique_integer([:positive])}@b.c"})
    Repo.insert!(%ProjectGrant{project_id: p.id, member_id: mem.id, role: "project_admin"})
    admin = %Actor{kind: :member, id: mem.id, org_id: org.id}

    opts = Ket.Jobs.options(false, Ket.Application.jobs())
    start_supervised!({Oban, Keyword.put(opts, :testing, :manual)})

    %{org: org, p: p, prod: prod.id, admin: admin}
  end

  defp at(s), do: DateTime.add(@t0, s, :second)

  defp schedule(c, patch, run_at, opts \\ []) do
    Schedules.create(
      c.prod,
      opts[:key] || "f",
      %{run_at: run_at, patch: patch, comment: opts[:comment]},
      c.admin,
      opts[:now] || @t0
    )
  end

  defp state(c) do
    {:ok, f} = Store.get(c.prod, "f")
    f
  end

  defp invalid(result) do
    assert {:error, %Error{code: :invalid_input, details: %{errors: [e | _]}}} = result
    e.path
  end

  test "applies at its time, once, as system on behalf of the creator, audited", c do
    {:ok, ch} = schedule(c, %{"enabled" => true}, at(3600), comment: "launch")
    assert %{status: :pending, key: "f", patch: %{"enabled" => true}, comment: "launch"} = ch
    refute state(c).enabled

    assert Schedules.tick(at(3599)) == {0, 0}
    refute state(c).enabled
    assert Schedules.tick(at(3600)) == {1, 0}
    assert state(c).enabled
    # the same minute again, and later: nothing to apply
    assert Schedules.tick(at(3630)) == {0, 0}
    assert Schedules.tick(at(86_400)) == {0, 0}

    {:ok, done} = Schedules.get(c.prod, ch.id)
    assert %{status: :applied, applied_at: applied_at, applied_version: v} = done
    assert applied_at == at(3600)
    assert v == state(c).version
    assert state(c).updated_by == "system"

    assert [e] = Repo.all(from e in Entry, where: e.op == "flags.scheduled_change_applied")
    assert %{actor_kind: "system", on_behalf_of: on_behalf, resource_id: id} = e
    assert {on_behalf, id} == {c.admin.id, ch.id}
  end

  test "a change whose minute passed while nothing ran applies on the first tick after", c do
    {:ok, ch} = schedule(c, %{"default_serve" => %{"variant" => "on"}}, at(60))
    # the node was down for hours: the row is still pending in the app DB
    assert Schedules.tick(at(5 * 3600)) == {1, 0}
    assert state(c).default_serve == %{"variant" => "on"}
    assert {:ok, %{status: :applied}} = Schedules.get(c.prod, ch.id)
  end

  test "the per-minute worker applies due changes on the real clock", c do
    now = DateTime.utc_now()
    {:ok, ch} = schedule(c, %{"enabled" => true}, DateTime.add(now, 3600), now: now)

    # time passes (e.g. across a restart): the change is now overdue
    Repo.update_all(from(x in ScheduledChange, where: x.id == ^ch.id),
      set: [run_at: DateTime.add(now, -120)]
    )

    assert RolloutTick.perform(%Oban.Job{}) == :ok
    assert state(c).enabled
    assert {:ok, %{status: :applied}} = Schedules.get(c.prod, ch.id)
  end

  test "changes due the same minute apply in creation order", c do
    {:ok, first} = schedule(c, %{"enabled" => true}, at(3650))
    {:ok, second} = schedule(c, %{"enabled" => false}, at(3610))
    assert DateTime.compare(first.inserted_at, second.inserted_at) == :lt

    assert Schedules.tick(at(3700)) == {2, 0}
    # created later, so applied later even though its run_at is earlier in the minute
    refute state(c).enabled
    {:ok, a} = Schedules.get(c.prod, first.id)
    {:ok, b} = Schedules.get(c.prod, second.id)
    assert a.applied_version < b.applied_version
  end

  test "re-validated at apply: a change that no longer applies fails, audited and announced", c do
    {:ok, ch} = schedule(c, %{"enabled" => true}, at(60))
    {:ok, _} = Store.archive(c.p.id, "f", @sys)

    assert Schedules.tick(at(60)) == {0, 1}
    assert {:ok, %{status: :failed, error: error}} = Schedules.get(c.prod, ch.id)
    assert error =~ "archived"
    assert [_] = Repo.all(from e in Entry, where: e.op == "flags.scheduled_change_failed")

    assert [%{"type" => "flag.scheduled_change_failed", "object" => obj}] =
             Repo.all(
               from j in Oban.Job, where: j.worker == "Ket.Webhooks.Dispatch", select: j.args
             )

    assert obj["scheduled_change_id"] == ch.id
    # failed is final
    assert Schedules.tick(at(120)) == {0, 0}
  end

  test "checked at create: the patch, the time and the flag", c do
    assert invalid(schedule(c, %{"name" => "x"}, at(60))) == "patch"
    assert invalid(schedule(c, %{}, at(60))) == "patch"
    assert invalid(schedule(c, %{"enabled" => true}, at(-1))) == "run_at"
    assert invalid(schedule(c, %{"enabled" => true}, at(400 * 86_400))) == "run_at"
    assert invalid(schedule(c, %{"enabled" => true}, "soon")) == "run_at"

    # applied to the current state in a rolled-back write: a missing variant fails now
    assert {:error, %Error{code: :invalid_input}} =
             schedule(c, %{"default_serve" => %{"variant" => "nope"}}, at(60))

    assert {:error, %Error{code: :not_found}} =
             schedule(c, %{"enabled" => true}, at(60), key: "nope")

    assert Repo.aggregate(ScheduledChange, :count) == 0
    refute state(c).enabled
  end

  test "a script schedules only a flag that allows script control", c do
    script = %Actor{kind: :script, id: "scv_x", org_id: c.org.id}
    patch = %{"enabled" => true}

    create = fn ->
      Schedules.create(c.prod, "f", %{run_at: at(3600), patch: patch}, script, @t0)
    end

    {:ok, _} = Store.update(c.prod, "f", %{allow_script_control: false}, @sys)

    assert {:error, %Error{code: :forbidden, details: %{reason: "script_control_disabled"}}} =
             create.()

    {:ok, _} = Store.update(c.prod, "f", %{allow_script_control: true}, @sys)
    assert {:ok, %ScheduledChange{}} = create.()
  end

  test "update reschedules a pending change; cancel stops it; decided changes are final", c do
    {:ok, ch} = schedule(c, %{"enabled" => true}, at(60))

    assert {:ok, %{run_at: run_at}} =
             Schedules.update(c.prod, ch.id, %{run_at: at(7200)}, c.admin, @t0)

    assert run_at == at(7200)
    assert Schedules.tick(at(3600)) == {0, 0}

    assert invalid(Schedules.update(c.prod, ch.id, %{patch: %{"nope" => 1}}, c.admin, @t0)) ==
             "patch"

    assert {:ok, %{status: :cancelled, cancelled_by: by}} =
             Schedules.cancel(c.prod, ch.id, c.admin)

    assert by == c.admin.id
    assert Schedules.tick(at(7200)) == {0, 0}
    refute state(c).enabled

    assert {:error, %Error{code: :conflict}} = Schedules.cancel(c.prod, ch.id, c.admin)

    assert {:error, %Error{code: :conflict}} =
             Schedules.update(c.prod, ch.id, %{run_at: at(9000)}, c.admin, @t0)

    assert {:error, %Error{code: :not_found}} = Schedules.get(c.prod, "fsc_nope")
  end

  describe "Ops" do
    test "schedule (dry run stores nothing), list, get, update, cancel; audited", c do
      run_at = DateTime.utc_now() |> DateTime.add(86_400) |> DateTime.to_iso8601()
      base = %{"env_id" => c.prod, "key" => "f", "run_at" => run_at}

      assert {:ok, %{status: :pending}} =
               Ops.run(
                 "flags.schedule_change",
                 c.admin,
                 Map.merge(base, %{"patch" => %{"enabled" => true}, "dry_run" => true})
               )

      assert Repo.aggregate(ScheduledChange, :count) == 0

      assert {:ok, %{id: "fsc_" <> _ = id, patch: %{"enabled" => true}}} =
               Ops.run(
                 "flags.schedule_change",
                 c.admin,
                 Map.merge(base, %{"patch" => %{"enabled" => true}, "comment" => "go"})
               )

      assert {:error, %Error{code: :invalid_input}} =
               Ops.run("flags.schedule_change", c.admin, Map.put(base, "patch", %{"name" => "x"}))

      assert {:ok, %{scheduled_changes: [%{id: ^id}], next: nil}} =
               Ops.run("flags.list_scheduled_changes", c.admin, %{
                 "env_id" => c.prod,
                 "status" => "pending"
               })

      assert {:ok, %{scheduled_changes: []}} =
               Ops.run("flags.list_scheduled_changes", c.admin, %{
                 "env_id" => c.prod,
                 "key" => "other"
               })

      later = DateTime.utc_now() |> DateTime.add(2 * 86_400) |> DateTime.to_iso8601()

      assert {:ok, %{id: ^id}} =
               Ops.run("flags.update_scheduled_change", c.admin, %{
                 "env_id" => c.prod,
                 "id" => id,
                 "run_at" => later
               })

      assert {:ok, %{status: :pending}} =
               Ops.run("flags.get_scheduled_change", c.admin, %{"env_id" => c.prod, "id" => id})

      assert {:ok, %{status: :cancelled}} =
               Ops.run("flags.cancel_scheduled_change", c.admin, %{"env_id" => c.prod, "id" => id})

      ops = Repo.all(from e in Entry, where: e.actor_id == ^c.admin.id, select: e.op)

      # the dry run is audited too (it ran, nothing stuck)
      assert Enum.sort(ops) ==
               ~w(flags.cancel_scheduled_change flags.schedule_change flags.schedule_change
                  flags.update_scheduled_change)
    end

    test "flags:write is needed to schedule", c do
      script = %Actor{
        kind: :script,
        id: "scv_x",
        org_id: c.org.id,
        scopes: ["flags:read"],
        env_ids: [c.prod]
      }

      run_at = DateTime.utc_now() |> DateTime.add(86_400) |> DateTime.to_iso8601()

      assert {:error, %Error{code: :forbidden}} =
               Ops.run("flags.schedule_change", script, %{
                 "env_id" => c.prod,
                 "key" => "f",
                 "run_at" => run_at,
                 "patch" => %{"enabled" => true}
               })
    end
  end
end
