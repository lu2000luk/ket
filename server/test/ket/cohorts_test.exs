defmodule Ket.CohortsTest do
  # Cohort definitions (app DB, through the Ops), materialization into a fresh ClickHouse database migrated with the
  # real migrations, and the cohort filter in trends and funnels. Oban and the app env are node-global: not async.
  use Ket.AnalyticsCase, repo: true

  alias Ket.{Actor, Cohorts, Insights, Ops, Tenancy}
  alias Ket.Cohorts.Jobs.Materialize
  alias Ket.QueryFixture, as: F
  alias Ket.Tenancy.{Member, Membership}

  setup_all do
    fx = F.setup_db()
    Application.put_env(:ket, Cohorts, ch: fx.w, database: fx.db, canon_fn: fx.canon)

    on_exit(fn ->
      Application.delete_env(:ket, Cohorts)
      F.drop(fx)
    end)

    fx
  end

  setup fx do
    {:ok, org} = Tenancy.create_org(%{slug: "acme", name: "Acme"})
    {:ok, prj} = Tenancy.create_project(%{org_id: org.id, slug: "app", name: "App"})

    {:ok, env} =
      Tenancy.create_environment(%{
        project_id: prj.id,
        slug: "prod",
        name: "P",
        kind: :production
      })

    {:ok, other} =
      Tenancy.create_environment(%{
        project_id: prj.id,
        slug: "dev",
        name: "D",
        kind: :development
      })

    mem = Repo.insert!(%Member{email: "a@b.c"})
    Repo.insert!(%Membership{org_id: org.id, member_id: mem.id, role: "admin"})

    opts = Ket.Jobs.options(false, Ket.Application.jobs())
    start_supervised!({Oban, Keyword.put(opts, :testing, :manual)})

    %{
      fx: Map.take(fx, [:backend, :db, :canon, :w, :r]),
      prj: prj,
      env: env.id,
      envu: uuid(env.id, "env"),
      other: other.id,
      otheru: uuid(other.id, "env"),
      admin: %Actor{kind: :member, id: mem.id, org_id: org.id}
    }
  end

  defp uuid(id, prefix) do
    {:ok, bin} = Ket.ID.decode(id, prefix)
    {:ok, u} = Ecto.UUID.load(bin)
    u
  end

  defp usr(n) when is_integer(n), do: Ket.ID.encode("usr", Ecto.UUID.dump!(F.uuid(n)))

  defp day(n), do: "#{Date.add(Date.utc_today(), -n)} 10:00:00"

  defp props(c, rows) do
    for {user, key, value, version} <- rows do
      F.exec!(c.fx, """
      INSERT INTO #{c.fx.db}.user_properties (env_id, user_id, key, value, value_type, version, is_deleted, ts, source_uuid)
      SELECT toUUID('#{c.envu}'), toUUID('#{F.uuid(user)}'), '#{key}', '#{value}', 'string', #{version}, 0, now64(3), generateUUIDv4()
      """)
    end
  end

  defp merge(c, from_uuid, to_uuid) do
    F.exec!(c.fx, """
    INSERT INTO #{c.fx.db}.user_id_overrides (env_id, from_user_id, to_user_id, from_distinct_id, reason, version, is_deleted, created_at)
    SELECT toUUID('#{c.envu}'), toUUID('#{from_uuid}'), toUUID('#{to_uuid}'), 'x', 'identify', 1, 0, now64(3)
    """)

    F.exec!(c.fx, "SYSTEM RELOAD DICTIONARY #{c.fx.db}.user_overrides_dict")
  end

  defp create!(c, attrs) do
    {:ok, coh} = Ops.run("cohorts.create", c.admin, Map.put(attrs, :project_id, c.prj.id))
    coh
  end

  defp rules_def(rules, match \\ "all"), do: %{match: match, rules: rules}

  defp members(c, id, env \\ nil) do
    {:ok, coh} = Cohorts.get(c.prj.id, id)
    {:ok, %{members: m}} = Cohorts.members(env || c.env, coh, limit: 1000)
    Enum.sort(m)
  end

  defp materialize!(c, id, env \\ nil) do
    {:ok, state} = Cohorts.materialize(env || c.env, id)
    state
  end

  defp it_cohort(c), do: create!(c, %{name: "IT", definition: rules_def([user_rule("eq", "IT")])})

  defp user_rule(op, value), do: %{scope: "user", prop: "country", op: op, value: value}

  describe "materialization" do
    test "members enter and leave between versions; leavers get a tombstone", c do
      # the raw rows are read below without FINAL: a background merge would collapse s1 into s2's tombstone
      F.exec!(c.fx, "SYSTEM STOP MERGES #{c.fx.db}.cohort_members")
      props(c, [{1, "country", ~s("IT"), 1}, {2, "country", ~s("DE"), 1}])

      F.events(c.fx, [
        {"a", 1, "view", day(1), env: c.envu},
        {"b", 2, "view", day(1), env: c.envu}
      ])

      coh = it_cohort(c)

      s1 = materialize!(c, coh.id)
      assert {s1.size, s1.last_error} == {1, nil}
      assert members(c, coh.id) == [usr(1)]

      props(c, [{1, "country", ~s("DE"), 2}, {2, "country", ~s("IT"), 2}])
      s2 = materialize!(c, coh.id)
      assert s2.version > s1.version and s2.size == 1
      assert members(c, coh.id) == [usr(2)]

      %{rows: rows} =
        F.exec!(c.fx, """
        SELECT toString(user_id), version, is_deleted FROM #{c.fx.db}.cohort_members
        WHERE env_id = '#{c.envu}' AND cohort_id = '#{uuid(coh.id, "coh")}' ORDER BY user_id, version
        """)

      F.exec!(c.fx, "SYSTEM START MERGES #{c.fx.db}.cohort_members")

      # ClickHouse keeps each version until a merge; DuckDB's keyed table holds the latest row per member
      history = [
        [F.uuid(1), s1.version, 0],
        [F.uuid(1), s2.version, 1],
        [F.uuid(2), s2.version, 0]
      ]

      expected = if c.fx.backend == :duckdb, do: Enum.drop(history, 1), else: history
      assert rows == expected

      # a leaver can come back
      props(c, [{1, "country", ~s("IT"), 3}])
      assert materialize!(c, coh.id).size == 2
      assert members(c, coh.id) == Enum.sort([usr(1), usr(2)])
    end

    @tag :capture_log
    test "a failed refresh keeps the previous version readable and records the error", c do
      props(c, [{1, "country", ~s("IT"), 1}])
      F.events(c.fx, [{"a", 1, "view", day(1), env: c.envu}])
      coh = it_cohort(c)
      s1 = materialize!(c, coh.id)

      {:ok, _} =
        Ops.run("cohorts.update", c.admin, %{
          project_id: c.prj.id,
          id: coh.id,
          definition: rules_def([user_rule("regex", "(")])
        })

      assert {:error, %Ket.Error{code: :invalid_input}} = Cohorts.materialize(c.env, coh.id)
      assert members(c, coh.id) == [usr(1)]

      [s] = Cohorts.states(coh.id)
      assert {s.version, s.size, s.materialized_at} == {s1.version, 1, s1.materialized_at}
      assert s.last_error =~ "invalid_input"
    end

    test "behavior rules count merged identities as one canonical user", c do
      F.events(c.fx, [
        {"m1", 5, "m", day(3), env: c.envu},
        {"m2", 5, "m", day(2), env: c.envu},
        {"m3", 6, "m", day(1), env: c.envu},
        {"m4", 7, "m", day(1), env: c.envu},
        {"v1", 8, "view", day(1), env: c.envu}
      ])

      merge(c, F.uuid(5), F.uuid(6))

      thrice = create!(c, %{name: "3x", definition: rules_def([behavior("gte", 3, 30)])})
      never = create!(c, %{name: "never", definition: rules_def([behavior("lt", 1, 30)])})

      first =
        create!(c, %{
          name: "new",
          definition: rules_def([%{scope: "behavior", event: "m", op: "first", days: 2}])
        })

      either =
        create!(c, %{
          name: "any",
          definition: rules_def([behavior("gte", 3, 30), behavior("eq", 0, 30)], "any")
        })

      for coh <- [thrice, never, first, either], do: materialize!(c, coh.id)

      # 5 and 6 are one user (canonical 6) with 3 events; nobody else did it 3 times
      assert members(c, thrice.id) == [usr(6)]
      assert members(c, never.id) == [usr(8)]
      # 7's first m was yesterday, the merged user's 3 days ago
      assert members(c, first.id) == [usr(7)]
      assert members(c, either.id) == Enum.sort([usr(6), usr(8)])
    end

    test "static cohorts derive ids per env and follow merges", c do
      coh =
        create!(c, %{name: "list", kind: "static", definition: %{ids: ["alice", "bob", "alice"]}})

      derived = fn env, id -> env |> Ket.ID.derive_user(:app_user, id) end

      assert materialize!(c, coh.id).size == 2
      assert members(c, coh.id) == Enum.sort([derived.(c.env, "alice"), derived.(c.env, "bob")])

      materialize!(c, coh.id, c.other)

      assert members(c, coh.id, c.other) ==
               Enum.sort([derived.(c.other, "alice"), derived.(c.other, "bob")])

      merge(c, uuid(derived.(c.env, "alice"), "usr"), F.uuid(9))
      materialize!(c, coh.id)
      assert members(c, coh.id) == Enum.sort([usr(9), derived.(c.env, "bob")])

      {:ok, %{cohorts: [listed]}} = Ops.run("cohorts.list", c.admin, %{project_id: c.prj.id})
      assert listed.definition == %{"id_type" => "app_user_id", "id_count" => 2}
    end

    test "environments are isolated", c do
      F.events(c.fx, [{"o", 1, "m", day(1), env: c.otheru}])
      coh = create!(c, %{name: "did m", definition: rules_def([behavior("gte", 1, 30)])})

      assert materialize!(c, coh.id).size == 0
      assert members(c, coh.id) == []
      assert members(c, coh.id, c.other) == []

      assert materialize!(c, coh.id, c.other).size == 1
      assert members(c, coh.id, c.other) == [usr(1)]
      assert members(c, coh.id) == []
    end
  end

  defp behavior(op, n, days), do: %{scope: "behavior", event: "m", op: op, value: n, days: days}

  describe "the cohort filter in insights" do
    setup c do
      F.events(c.fx, [
        {"m1", 5, "m", day(3), env: c.envu},
        {"m2", 5, "m", day(2), env: c.envu},
        {"m3", 6, "m", day(1), env: c.envu},
        {"m4", 7, "m", day(1), env: c.envu},
        {"s1", 5, "s1", day(3), env: c.envu},
        {"s2", 6, "s2", day(1), env: c.envu},
        {"s3", 7, "s1", day(2), env: c.envu},
        {"s4", 7, "s2", day(1), env: c.envu}
      ])

      merge(c, F.uuid(5), F.uuid(6))
      coh = create!(c, %{name: "3x", definition: rules_def([behavior("gte", 3, 30)])})
      materialize!(c, coh.id)
      %{coh: coh}
    end

    test "trends: events of every merged id of a member count", c do
      trends = %{"kind" => "trends", "interval" => "day", "series" => [%{"event" => "m"}]}
      total = fn op -> hd(insight(c, trends, op).series).total end

      assert {total.(nil), total.("in"), total.("nin")} == {4, 3, 1}
    end

    test "funnels: a member converts across its merged ids", c do
      funnel = %{
        "kind" => "funnel",
        "series" => [%{"event" => "s1"}, %{"event" => "s2"}],
        "funnel" => %{"window" => %{"value" => 7, "unit" => "day"}}
      }

      counts = fn op -> Enum.map(hd(insight(c, funnel, op).results).steps, & &1.count) end

      assert {counts.(nil), counts.("in"), counts.("nin")} == {[2, 2], [1, 1], [1, 1]}
    end
  end

  defp insight(c, ast, op) do
    filters = if op, do: [%{"scope" => "cohort", "op" => op, "value" => c.coh.id}], else: []

    {:ok, r} =
      Insights.run(
        Map.merge(
          %{
            "date_range" => %{"from" => "-30d", "to" => nil, "timezone" => "UTC"},
            "filters" => filters
          },
          ast
        ),
        env_id: c.envu,
        database: c.fx.db,
        canon_fn: c.fx.canon,
        conn: c.fx.r,
        prefer: :raw
      )

    r
  end

  describe "Ops and jobs" do
    test "create, get, list, update are authorized and audited; saves queue a run per env", c do
      coh = it_cohort(c)
      assert coh.kind == :dynamic
      assert "coh_" <> _ = coh.id

      outsider = %Actor{kind: :member, id: Ket.ID.generate("mem"), org_id: c.prj.org_id}

      assert {:error, %Ket.Error{code: :forbidden}} =
               Ops.run("cohorts.get", outsider, %{project_id: c.prj.id, id: coh.id})

      queued =
        Repo.all(
          from j in Oban.Job,
            where: j.worker == ^inspect(Materialize),
            select: j.args
        )

      assert Enum.sort(queued) ==
               Enum.sort([
                 %{"env_id" => c.env, "cohort_id" => coh.id},
                 %{"env_id" => c.other, "cohort_id" => coh.id}
               ])

      {:ok, _} =
        Ops.run("cohorts.update", c.admin, %{project_id: c.prj.id, id: coh.id, name: "Italy"})

      assert Repo.all(from a in Ket.Audit.Entry, select: a.op, order_by: a.inserted_at) ==
               ["cohorts.create", "cohorts.update"]

      props(c, [{1, "country", ~s("IT"), 1}])
      F.events(c.fx, [{"a", 1, "view", day(1), env: c.envu}])
      assert %{success: 2} = Oban.drain_queue(queue: :cohorts)

      {:ok, got} = Ops.run("cohorts.get", c.admin, %{project_id: c.prj.id, id: coh.id})
      assert got.name == "Italy"
      by_env = Map.new(got.materializations, &{&1.env_id, &1.size})
      assert by_env == %{c.env => 1, c.other => 0}

      {:ok, page} = Ops.run("cohorts.members", c.admin, %{env_id: c.env, id: coh.id, limit: 1})
      assert page == %{members: [usr(1)], next: usr(1)}

      assert {:ok, %{members: [], next: nil}} =
               Ops.run("cohorts.members", c.admin, %{env_id: c.env, id: coh.id, after: usr(1)})

      {:ok, %{queued: true}} =
        Ops.run("cohorts.materialize", c.admin, %{env_id: c.env, id: coh.id})
    end

    test "invalid definitions, nesting depth, cycles and unknown cohorts are refused", c do
      a = it_cohort(c)

      nest = fn name, id ->
        create!(c, %{name: name, definition: rules_def([%{scope: "cohort", op: "in", value: id}])})
      end

      b = nest.("b", a.id)
      cc = nest.("c", b.id)
      d = nest.("d", cc.id)

      refuse = fn params ->
        assert {:error, %Ket.Error{code: :invalid_input}} =
                 Ops.run(
                   "cohorts.create",
                   c.admin,
                   Map.merge(%{project_id: c.prj.id, name: "x"}, params)
                 )
      end

      refuse.(%{definition: rules_def([%{scope: "cohort", op: "in", value: d.id}])})

      refuse.(%{
        definition: rules_def([%{scope: "cohort", op: "in", value: Ket.ID.generate("coh")}])
      })

      refuse.(%{definition: rules_def([user_rule("between", "x")])})
      refuse.(%{definition: rules_def([%{scope: "behavior", event: "m", op: "gte", value: 1}])})
      refuse.(%{definition: rules_def([%{scope: "event", prop: "x", op: "eq", value: 1}])})
      refuse.(%{definition: %{rules: []}})
      refuse.(%{kind: "static", definition: %{ids: []}})

      assert {:error, %Ket.Error{code: :invalid_input}} =
               Ops.run("cohorts.update", c.admin, %{
                 project_id: c.prj.id,
                 id: a.id,
                 definition: rules_def([%{scope: "cohort", op: "in", value: b.id}])
               })

      assert {:error, %Ket.Error{code: :conflict}} =
               Ops.run("cohorts.delete", c.admin, %{project_id: c.prj.id, id: a.id})
    end

    test "a deleted cohort's members are tombstoned in every env", c do
      props(c, [{1, "country", ~s("IT"), 1}])
      F.events(c.fx, [{"a", 1, "view", day(1), env: c.envu}])
      coh = it_cohort(c)
      materialize!(c, coh.id)
      assert members(c, coh.id) == [usr(1)]
      {:ok, stored} = Cohorts.get(c.prj.id, coh.id)

      {:ok, _} = Ops.run("cohorts.delete", c.admin, %{project_id: c.prj.id, id: coh.id})
      assert {:error, %Ket.Error{code: :not_found}} = Cohorts.get(c.prj.id, coh.id)
      Oban.drain_queue(queue: :cohorts)

      assert {:ok, %{members: []}} = Cohorts.members(c.env, stored)
      assert Cohorts.states(coh.id) == []
    end

    @tag :capture_log
    test "a failed tombstone is kept and retried by the cron, above a version from a clock ahead",
         c do
      props(c, [{1, "country", ~s("IT"), 1}])
      F.events(c.fx, [{"a", 1, "view", day(1), env: c.envu}])
      coh = it_cohort(c)
      materialize!(c, coh.id)

      # the last run came from a node whose clock is an hour ahead of this one
      Repo.update_all(from(s in Ket.Cohorts.State, where: s.cohort_id == ^coh.id),
        set: [version: System.os_time(:microsecond) + 3_600_000_000]
      )

      materialize!(c, coh.id)
      {:ok, stored} = Cohorts.get(c.prj.id, coh.id)
      {:ok, _} = Ops.run("cohorts.delete", c.admin, %{project_id: c.prj.id, id: coh.id})
      Repo.delete_all(Oban.Job)

      assert {:error, %Ket.Error{code: :unavailable}} =
               Cohorts.materialize(c.env, coh.id, conn: :no_such_pool)

      assert [%{last_error: "unavailable" <> _}] = Cohorts.states(coh.id)
      assert {:ok, %{members: [_]}} = Cohorts.members(c.env, stored)

      assert :ok = Materialize.perform(%Oban.Job{args: %{}})
      Oban.drain_queue(queue: :cohorts)
      assert {:ok, %{members: []}} = Cohorts.members(c.env, stored)
      assert Cohorts.states(coh.id) == []
    end

    test "count rules with value 0: gte is everyone, lt nobody", c do
      F.events(c.fx, [{"a", 1, "view", day(1), env: c.envu}, {"b", 2, "m", day(1), env: c.envu}])
      gte = create!(c, %{name: "gte0", definition: rules_def([behavior("gte", 0, 30)])})
      lt = create!(c, %{name: "lt0", definition: rules_def([behavior("lt", 0, 30)])})
      materialize!(c, gte.id)
      materialize!(c, lt.id)
      assert members(c, gte.id) == Enum.sort([usr(1), usr(2)])
      assert members(c, lt.id) == []
    end

    test "the cron queues one run per env, which materializes nested cohorts after their parts",
         c do
      props(c, [{1, "country", ~s("IT"), 1}, {2, "country", ~s("IT"), 1}])
      F.events(c.fx, [{"a", 1, "view", day(1), env: c.envu}, {"b", 2, "m", day(1), env: c.envu}])
      a = it_cohort(c)

      b =
        create!(c, %{
          name: "IT without m",
          definition:
            rules_def([%{scope: "cohort", op: "in", value: a.id}, behavior("eq", 0, 30)])
        })

      Repo.delete_all(Oban.Job)

      assert :ok = Materialize.perform(%Oban.Job{args: %{}})
      assert %{success: 2} = Oban.drain_queue(queue: :cohorts)

      assert members(c, a.id) == Enum.sort([usr(1), usr(2)])
      assert members(c, b.id) == [usr(1)]
      assert length(Cohorts.states(b.id)) == 2
    end
  end
end
