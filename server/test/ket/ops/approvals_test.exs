defmodule Ket.Ops.ApprovalsTest do
  # 01 §4.5 / 05 §5.3: the generic approval gate. In an environment whose protection lists flags:write, flag
  # changes wait as approval requests until a second member approves (the stored call then runs, audited) or
  # rejects them. Oban is node-global (webhooks): not async.
  use Ket.RepoCase, async: false

  alias Ket.{Actor, Error, Ops, Tenancy}
  alias Ket.Audit.Entry
  alias Ket.Flags.{Schedules, Store}
  alias Ket.Ops.Approvals.Request
  alias Ket.Tenancy.{Member, ProjectGrant}

  @sys %Actor{kind: :system}

  setup do
    {:ok, org} = Tenancy.create_org(%{slug: "acme", name: "Acme"})
    {:ok, p} = Tenancy.create_project(%{org_id: org.id, slug: "app", name: "App"})

    {:ok, prod} =
      Tenancy.create_environment(%{project_id: p.id, slug: "prod", name: "P", kind: :production})

    {:ok, stg} =
      Tenancy.create_environment(%{project_id: p.id, slug: "stg", name: "S", kind: :staging})

    {:ok, _} = Store.create(p.id, %{key: "f", name: "F", value_type: "boolean"}, @sys)

    opts = Ket.Jobs.options(false, Ket.Application.jobs())
    start_supervised!({Oban, Keyword.put(opts, :testing, :manual)})

    [a, b] =
      for _ <- 1..2 do
        mem = Repo.insert!(%Member{email: "m#{System.unique_integer([:positive])}@b.c"})
        Repo.insert!(%ProjectGrant{project_id: p.id, member_id: mem.id, role: "project_admin"})
        %Actor{kind: :member, id: mem.id, org_id: org.id}
      end

    assert {:ok, %{require_approval: ["flags:write"]}} =
             Ops.run("environments.protection_update", a, %{
               "env_id" => prod.id,
               "require_approval" => ["flags:write"]
             })

    %{org: org, p: p, prod: prod.id, stg: stg.id, a: a, b: b}
  end

  defp change(c, actor, env \\ nil, rules \\ nil),
    do:
      Ops.run("flags.update", actor, %{
        "env_id" => env || c.prod,
        "key" => "f",
        "default_serve" => %{"variant" => "on"},
        "rules" => rules || [%{"expr" => ~s(user.props.plan == "pro"), "serve" => "on"}]
      })

  defp pending!(result) do
    assert {:error, %Error{code: :approval_required, status: 409, details: d}} = result
    assert %{id: "apr_" <> _ = id, status: :pending} = d.approval_request
    id
  end

  defp state(c, env \\ nil) do
    {:ok, f} = Store.get(env || c.prod, "f")
    f
  end

  defp decide(c, actor, verb, id, extra \\ %{}),
    do:
      Ops.run(
        "approval_requests.#{verb}",
        actor,
        Map.merge(%{"env_id" => c.prod, "id" => id}, extra)
      )

  defp webhooks,
    do:
      Repo.all(from j in Oban.Job, where: j.worker == "Ket.Webhooks.Dispatch", select: j.args)
      |> Enum.map(& &1["type"])

  test "a protected change waits for a second member, who applies it", c do
    v0 = state(c).version
    id = pending!(change(c, c.a))
    assert state(c).version == v0
    assert state(c).rules == []

    assert {:ok, %{approval_requests: [%{id: ^id, op: "flags.update", subject: "f"}]}} =
             Ops.run("approval_requests.list", c.b, %{"env_id" => c.prod, "status" => "pending"})

    # the requester cannot approve their own change
    assert {:error, %Error{code: :forbidden}} = decide(c, c.a, :approve, id)

    assert {:ok, %{status: :applied, decided_by: by, result: %{"version" => v}}} =
             decide(c, c.b, :approve, id)

    assert by == c.b.id
    assert v == state(c).version
    assert [%{"expr" => ~s(user.props.plan == "pro")}] = state(c).rules
    assert state(c).updated_by == c.b.id

    # the change itself is audited as the approver on behalf of the requester, naming the request
    [entry] = Repo.all(from e in Entry, where: e.op == "flags.update")
    assert %{actor_id: actor_id, on_behalf_of: on_behalf, changes: changes} = entry
    assert {actor_id, on_behalf} == {c.b.id, c.a.id}
    assert changes["approval_request"] == [nil, id]

    ops = Repo.all(from e in Entry, where: e.resource_type == "approval_requests", select: e.op)

    assert Enum.sort(ops) ==
             ~w(approval_requests.approve approval_requests.decide approval_requests.request)

    # applying it changes the flag, which also sends flag.changed (22 §19)
    assert webhooks() |> Enum.reject(&(&1 == "flag.changed")) |> Enum.sort() ==
             ["approval.decided", "approval.requested"]

    assert {:error, %Error{code: :conflict}} = decide(c, c.b, :approve, id)
  end

  test "an unprotected environment, the system actor and dry runs never wait", c do
    assert {:ok, %{version: _}} = change(c, c.a, c.stg)
    assert {:ok, _} = Store.update(c.prod, "f", %{default_serve: %{"variant" => "on"}}, @sys)

    plan = %{"mode" => "steps", "steps" => [%{"rollout" => 1000}]}

    assert {:ok, %{current_step: 1}} =
             Ops.run("flags.set_rollout_plan", c.a, %{
               "env_id" => c.prod,
               "key" => "f",
               "rule_id" => "$default",
               "plan" => plan,
               "dry_run" => true
             })

    assert Repo.aggregate(Request, :count) == 0
  end

  test "the kill switch turning a flag off never waits; turning it on does", c do
    {:ok, _} = Store.toggle(c.prod, "f", true, @sys)

    assert {:ok, %{enabled: false}} =
             Ops.run("flags.toggle", c.a, %{"env_id" => c.prod, "key" => "f", "enabled" => false})

    id =
      pending!(
        Ops.run("flags.toggle", c.a, %{"env_id" => c.prod, "key" => "f", "enabled" => true})
      )

    refute state(c).enabled
    assert {:ok, %{status: :applied}} = decide(c, c.b, :approve, id)
    assert state(c).enabled
  end

  test "flags.set_state waits like flags.toggle; only the kill switch alone is exempt", c do
    {:ok, _} = Store.toggle(c.prod, "f", true, @sys)
    set = &Ops.run("flags.set_state", c.a, Map.merge(%{"env_id" => c.prod, "key" => "f"}, &1))

    assert {:ok, %{enabled: false}} = set.(%{"enabled" => false, "comment" => "kill"})

    id =
      pending!(
        set.(%{
          "enabled" => true,
          "rollout" => %{"rule_id" => "$default", "percent" => 50},
          "comment" => "ramp"
        })
      )

    refute state(c).enabled
    assert {:ok, %{status: :applied}} = decide(c, c.b, :approve, id)
    assert state(c).enabled
  end

  test "every Op that writes flag state is behind the approval gate" do
    for name <-
          ~w(flags.update flags.toggle flags.set_state flags.copy_state flags.restore_revision
                   flags.upload_targets flags.set_rollout_plan flags.resume_rollout flags.advance_rollout
                   flags.schedule_change flags.update_scheduled_change) do
      assert {:ok, %{approval: true}} = Ops.fetch(name), name
    end
  end

  test "an identical pending request is reused; reject and withdraw change nothing", c do
    id = pending!(change(c, c.a))
    assert pending!(change(c, c.a)) == id
    other = pending!(change(c, c.a, nil, []))
    assert other != id

    assert {:ok, %{status: :rejected, reason: "not now"}} =
             decide(c, c.b, :reject, id, %{"reason" => "not now"})

    assert {:ok, %{status: :rejected, reason: "withdrawn"}} = decide(c, c.a, :reject, other)
    assert state(c).rules == []
    assert {:error, %Error{code: :conflict}} = decide(c, c.b, :approve, id)
  end

  test "a request made against a state that moved fails unless forced", c do
    id = pending!(change(c, c.a))
    {:ok, _} = Store.update(c.prod, "f", %{off_variant: "on"}, @sys)

    assert {:ok, %{status: :failed, error: %{"code" => "conflict"}}} =
             decide(c, c.b, :approve, id)

    assert state(c).rules == []

    id2 = pending!(change(c, c.a))
    {:ok, _} = Store.update(c.prod, "f", %{off_variant: "off"}, @sys)
    assert {:ok, %{status: :applied}} = decide(c, c.b, :approve, id2, %{"force" => true})
    assert [_] = state(c).rules
  end

  test "a change that no longer validates fails with its error; old requests expire", c do
    id = pending!(change(c, c.a))
    {:ok, _} = Store.archive(c.p.id, "f", @sys)

    assert {:ok, %{status: :failed, error: %{"code" => "conflict", "message" => msg}}} =
             decide(c, c.b, :approve, id, %{"force" => true})

    assert msg =~ "archived"
    {:ok, _} = Store.restore(c.p.id, "f", @sys)

    id2 = pending!(change(c, c.a))

    Repo.update_all(from(r in Request, where: r.id == ^id2),
      set: [expires_at: ~U[2020-01-01 00:00:00.000000Z]]
    )

    assert {:ok, %{status: :expired}} = decide(c, c.b, :approve, id2)
    assert state(c).rules == []
  end

  test "keys and agents get requests; only members in a session decide", c do
    agent = %Actor{kind: :agent, id: "agt_x", org_id: c.org.id, on_behalf_of: c.a.id}
    # an agent in production gets a request, not confirmation_required: a human decides it
    id = pending!(change(c, agent))

    assert {:error, %Error{code: :forbidden}} = decide(c, agent, :approve, id)
    pat = %{c.b | key_id: "key_01h455vb4pex5vsknk084sn02q"}
    assert {:error, %Error{code: :forbidden}} = decide(c, pat, :approve, id)

    viewer_mem = Repo.insert!(%Member{email: "v#{System.unique_integer([:positive])}@b.c"})
    Repo.insert!(%ProjectGrant{project_id: c.p.id, member_id: viewer_mem.id, role: "viewer"})
    viewer = %Actor{kind: :member, id: viewer_mem.id, org_id: c.org.id}
    # a viewer sees the request but lacks flags:write to decide it
    assert {:ok, %{status: :pending}} =
             Ops.run("approval_requests.get", viewer, %{"env_id" => c.prod, "id" => id})

    assert {:error, %Error{code: :forbidden}} = decide(c, viewer, :approve, id)
    assert {:ok, %{status: :applied, result: %{"key" => "f"}}} = decide(c, c.b, :approve, id)
  end

  test "without flags:write the gate is not reached: forbidden, no request", c do
    script = %Actor{
      kind: :script,
      id: "scv_x",
      org_id: c.org.id,
      scopes: ["flags:read"],
      env_ids: [c.prod]
    }

    assert {:error, %Error{code: :forbidden}} = change(c, script)
    assert Repo.aggregate(Request, :count) == 0
  end

  test "an approved schedule applies later as system", c do
    run_at = DateTime.utc_now() |> DateTime.add(3600)

    id =
      pending!(
        Ops.run("flags.schedule_change", c.a, %{
          "env_id" => c.prod,
          "key" => "f",
          "run_at" => DateTime.to_iso8601(run_at),
          "patch" => %{"enabled" => true}
        })
      )

    assert {:ok, %{status: :applied, result: %{"id" => "fsc_" <> _}}} =
             decide(c, c.b, :approve, id)

    assert Schedules.tick(DateTime.add(run_at, 60)) == {1, 0}
    assert state(c).enabled
  end
end
