defmodule Ket.CohortsLifecycleTest do
  # 05 §12.4 (#217): activity rules, the seven lifecycle cohorts and the $lifecycle trait, and the membership diff
  # ($cohort_entered / $cohort_exited events, cohorts.entered/left hooks). Events and hooks go to fakes.
  use Ket.AnalyticsCase, repo: true

  alias Ket.{Actor, Cohorts, Ops, Tenancy}
  alias Ket.Cohorts.Jobs.Materialize
  alias Ket.QueryFixture, as: F
  alias Ket.Tenancy.{Member, Membership}

  defmodule FakeHooks do
    @moduledoc false
    def handlers(_env_id, hook),
      do: if(hook in (cfg()[:hooks] || []), do: [%{script: "s"}], else: [])

    def enqueue(env_id, hook, ctx, opts) do
      if handlers(env_id, hook) == [] do
        :none
      else
        send(cfg()[:pid], {:hook, hook, ctx.(), opts[:trigger_id]})
        :ok
      end
    end

    defp cfg, do: Application.get_env(:ket, __MODULE__, [])
  end

  setup_all do
    fx = F.setup_db()

    on_exit(fn ->
      Application.delete_env(:ket, Cohorts)
      Application.delete_env(:ket, FakeHooks)
      F.drop(fx)
    end)

    fx
  end

  setup fx do
    pid = self()

    Application.put_env(:ket, Cohorts,
      ch: fx.w,
      database: fx.db,
      canon_fn: fx.canon,
      hooks: FakeHooks,
      emit: fn env_id, events ->
        send(pid, {:emit, env_id, events})
        {:ok, %{accepted: length(events), rejected: []}}
      end
    )

    Application.put_env(:ket, FakeHooks, pid: pid, hooks: [])

    {:ok, org} = Tenancy.create_org(%{slug: "acme", name: "Acme"})
    {:ok, prj} = Tenancy.create_project(%{org_id: org.id, slug: "app", name: "App"})

    {:ok, env} =
      Tenancy.create_environment(%{
        project_id: prj.id,
        slug: "prod",
        name: "P",
        kind: :production
      })

    mem = Repo.insert!(%Member{email: "a@b.c"})
    Repo.insert!(%Membership{org_id: org.id, member_id: mem.id, role: "admin"})

    opts = Ket.Jobs.options(false, Ket.Application.jobs())
    start_supervised!({Oban, Keyword.put(opts, :testing, :manual)})

    {:ok, bin} = Ket.ID.decode(env.id, "env")

    %{
      fx: Map.take(fx, [:backend, :db, :canon, :w, :r]),
      prj: prj,
      env: env.id,
      envu: Ecto.UUID.load!(bin),
      admin: %Actor{kind: :member, id: mem.id, org_id: org.id}
    }
  end

  defp usr(n), do: Ket.ID.encode("usr", Ecto.UUID.dump!(F.uuid(n)))

  defp day(n), do: "#{Date.add(Date.utc_today(), -n)} 10:00:00"

  # an event of user n, with an app user id when `app` is given (it feeds `users.app_user_id`)
  defp ev(c, n, event, days_ago, app \\ "") do
    F.exec!(c.fx, """
    INSERT INTO #{c.fx.db}.events (env_id, ts, event, uuid, distinct_id, app_user_id, user_id, retention_days, received_at)
    SELECT toUUID('#{c.envu}'), toDateTime64('#{day(days_ago)}', 3, 'UTC'), '#{event}', generateUUIDv4(),
      '#{app}', '#{app}', toUUID('#{F.uuid(n)}'), 365, toDateTime64('#{day(days_ago)}', 3, 'UTC')
    """)
  end

  defp country(c, n, value, version) do
    F.exec!(c.fx, """
    INSERT INTO #{c.fx.db}.user_properties (env_id, user_id, key, value, value_type, version, is_deleted, ts, source_uuid)
    SELECT toUUID('#{c.envu}'), toUUID('#{F.uuid(n)}'), 'country', '"#{value}"', 'string', #{version}, 0, now64(3), generateUUIDv4()
    """)
  end

  defp members(c, %{id: id}) do
    {:ok, coh} = Cohorts.get(c.prj.id, id)
    {:ok, %{members: m}} = Cohorts.members(c.env, coh, limit: 1000)
    Enum.sort(m)
  end

  defp by_key(c) do
    c.prj.id |> Cohorts.list() |> Enum.filter(& &1.key) |> Map.new(&{&1.key, &1})
  end

  # the live `$lifecycle` value per user
  defp traits(c) do
    %{rows: rows} =
      F.exec!(c.fx, """
      SELECT toString(user_id), argMax(value, version), argMax(is_deleted, version)
      FROM #{c.fx.db}.user_properties
      WHERE env_id = toUUID('#{c.envu}') AND key = '$lifecycle'
      GROUP BY user_id
      """)

    for [u, v, 0] <- rows, into: %{}, do: {u, Jason.decode!(v)}
  end

  defp run_cron do
    assert :ok = Materialize.perform(%Oban.Job{args: %{}})
    Oban.drain_queue(queue: :cohorts)
  end

  test "lifecycle cohorts exist in every project, segment users and set the $lifecycle trait",
       c do
    ev(c, 1, "view", 2)
    for d <- [1, 3, 5, 40], do: ev(c, 2, "view", d)
    for d <- [32, 35, 40], do: ev(c, 3, "view", d)
    ev(c, 4, "view", 60)
    ev(c, 5, "view", 100)
    for d <- [0, 50], do: ev(c, 6, "view", d)
    ev(c, 7, "view", 12)
    ev(c, 7, "$identify", 10)

    assert %{success: 1} = run_cron()

    lc = by_key(c)
    assert Enum.sort(Map.keys(lc)) == Enum.sort(Cohorts.Lifecycle.keys())

    assert members(c, lc["$new"]) == [usr(1)]
    assert members(c, lc["$engaged"]) == [usr(2)]
    assert members(c, lc["$at_risk"]) == [usr(3)]
    # u3 was last active 32 days ago: dormant too, the trait takes at_risk first
    assert members(c, lc["$dormant"]) == Enum.sort([usr(3), usr(4)])
    assert members(c, lc["$churned"]) == [usr(5)]
    assert members(c, lc["$resurrected"]) == [usr(6)]
    assert members(c, lc["$activated"]) == [usr(7)]

    assert traits(c) == %{
             F.uuid(1) => "new",
             F.uuid(2) => "engaged",
             F.uuid(3) => "at_risk",
             F.uuid(4) => "dormant",
             F.uuid(5) => "churned",
             F.uuid(6) => "resurrected",
             F.uuid(7) => "activated"
           }

    # built-ins: not deletable, key fixed, a user key cannot start with $; the definition is editable
    new = lc["$new"]

    assert {:error, %Ket.Error{code: :conflict}} =
             Ops.run("cohorts.delete", c.admin, %{project_id: c.prj.id, id: new.id})

    assert {:error, %Ket.Error{code: :invalid_input}} =
             Ops.run("cohorts.update", c.admin, %{project_id: c.prj.id, id: new.id, key: "x"})

    assert {:error, _} =
             Ops.run("cohorts.create", c.admin, %{
               project_id: c.prj.id,
               name: "x",
               key: "$x",
               definition: %{rules: [%{scope: "activity", op: "first", days: 1}]}
             })

    {:ok, _} =
      Ops.run("cohorts.update", c.admin, %{
        project_id: c.prj.id,
        id: new.id,
        definition: %{rules: [%{scope: "activity", op: "first", days: 1}]}
      })

    # u5 comes back today; u1 is no longer new and in no segment
    ev(c, 5, "view", 0)
    Repo.delete_all(Oban.Job)
    assert %{success: 1} = run_cron()

    # the cron did not create a second set
    assert length(Enum.filter(Cohorts.list(c.prj.id), & &1.key)) == 7
    t = traits(c)
    assert t[F.uuid(5)] == "resurrected"
    refute Map.has_key?(t, F.uuid(1))
    assert t[F.uuid(2)] == "engaged"

    # by key through users.in_cohort's lookup
    assert {:ok, true} = Cohorts.member?(c.env, c.prj.id, "$engaged", usr(2))
  end

  test "a watched cohort emits $cohort_entered / $cohort_exited and runs its hooks once per change",
       c do
    ev(c, 1, "view", 1, "alice")
    ev(c, 2, "view", 1, "bob")
    ev(c, 3, "view", 1)
    country(c, 1, "IT", 1)
    country(c, 2, "DE", 1)
    country(c, 3, "DE", 1)

    {:ok, coh} =
      Ops.run("cohorts.create", c.admin, %{
        project_id: c.prj.id,
        name: "Italy",
        key: "italy",
        emit_events: true,
        definition: %{rules: [%{scope: "user", prop: "country", op: "eq", value: "IT"}]}
      })

    assert {coh.key, coh.emit_events} == {"italy", true}

    assert {:error, %Ket.Error{code: :conflict}} =
             Ops.run("cohorts.create", c.admin, %{
               project_id: c.prj.id,
               name: "Dup",
               key: "italy",
               definition: %{rules: [%{scope: "user", prop: "country", op: "eq", value: "IT"}]}
             })

    Application.put_env(:ket, FakeHooks, pid: self(), hooks: ["cohorts.entered:italy"])

    # the first run has nothing to diff against
    {:ok, s1} = Cohorts.materialize(c.env, coh.id)
    refute_received {:emit, _, _}
    refute_received {:hook, _, _, _}

    country(c, 1, "DE", 2)
    country(c, 2, "IT", 2)
    country(c, 3, "IT", 2)
    {:ok, s2} = Cohorts.materialize(c.env, coh.id)
    assert s2.size == 2

    assert_received {:emit, env, entered}
    assert_received {:emit, ^env, exited}
    assert env == c.env

    # user 3 has no app user id: no event, but the hook still runs
    assert [%{"event" => "$cohort_entered", "app_user_id" => "bob"} = e] = entered

    assert e["properties"] == %{
             "$cohort" => coh.id,
             "$cohort_key" => "italy",
             "$cohort_name" => "Italy"
           }

    assert [%{"event" => "$cohort_exited", "app_user_id" => "alice"}] = exited

    hooks =
      for _ <- 1..2 do
        assert_received {:hook, "cohorts.entered:italy", ctx, trigger}
        assert ctx.cohort == %{key: "italy", id: coh.id}
        assert trigger == "#{coh.id}:#{s2.version}:#{ctx.user.id}"
        {ctx.user.id, ctx.user.appId}
      end

    assert Enum.sort(hooks) == Enum.sort([{usr(2), "bob"}, {usr(3), nil}])
    refute_received {:hook, _, _, _}

    # no change, no events; s1 only shows the first run happened
    assert s1.version < s2.version
    {:ok, _} = Cohorts.materialize(c.env, coh.id)
    refute_received {:emit, _, _}

    # unwatched (no emit_events, no handler): no diff at all
    Application.put_env(:ket, FakeHooks, pid: self(), hooks: [])

    {:ok, _} =
      Ops.run("cohorts.update", c.admin, %{project_id: c.prj.id, id: coh.id, emit_events: false})

    country(c, 1, "IT", 3)
    {:ok, _} = Cohorts.materialize(c.env, coh.id)
    refute_received {:emit, _, _}
  end

  test "a run notifies at most diff_cap members per direction", c do
    for n <- 1..3, do: ev(c, n, "view", 1)
    for n <- 1..3, do: country(c, n, "DE", 1)

    {:ok, coh} =
      Ops.run("cohorts.create", c.admin, %{
        project_id: c.prj.id,
        name: "Italy",
        key: "italy",
        definition: %{rules: [%{scope: "user", prop: "country", op: "eq", value: "IT"}]}
      })

    Application.put_env(:ket, FakeHooks, pid: self(), hooks: ["cohorts.entered:italy"])

    Application.put_env(
      :ket,
      Cohorts,
      Keyword.put(Application.get_env(:ket, Cohorts), :diff_cap, 2)
    )

    {:ok, _} = Cohorts.materialize(c.env, coh.id)

    for n <- 1..3, do: country(c, n, "IT", 2)
    {:ok, s} = Cohorts.materialize(c.env, coh.id)
    assert s.size == 3

    assert_received {:hook, "cohorts.entered:italy", _, _}
    assert_received {:hook, "cohorts.entered:italy", _, _}
    refute_received {:hook, _, _, _}
  end

  test "activity rules: active days in a window with an offset, and first seen", c do
    for d <- [1, 2, 3], do: ev(c, 1, "view", d)
    for d <- [16, 17], do: ev(c, 2, "view", d)
    ev(c, 3, "$cohort_entered", 1)
    ev(c, 4, "view", 30)

    window =
      fn op, n, days, offset ->
        {:ok, coh} =
          Ops.run("cohorts.create", c.admin, %{
            project_id: c.prj.id,
            name: "w",
            definition: %{
              rules: [%{scope: "activity", op: op, value: n, days: days, offset_days: offset}]
            }
          })

        {:ok, _} = Cohorts.materialize(c.env, coh.id)
        members(c, coh)
      end

    # day 30 ago is outside "the last 30 days" (today is one of them)
    assert window.("gte", 1, 30, 0) == Enum.sort([usr(1), usr(2)])
    assert window.("gte", 3, 14, 0) == [usr(1)]
    assert window.("gte", 2, 7, 14) == [usr(2)]
    # $cohort_* events are not activity
    assert window.("eq", 0, 14, 0) == Enum.sort([usr(2), usr(3), usr(4)])
    assert window.("lte", 2, 30, 0) == Enum.sort([usr(2), usr(3), usr(4)])

    assert {:error, %Ket.Error{code: :invalid_input}} =
             Ops.run("cohorts.create", c.admin, %{
               project_id: c.prj.id,
               name: "bad",
               definition: %{
                 rules: [%{scope: "activity", op: "gte", value: 1, days: 1, offset_days: -1}]
               }
             })
  end
end
