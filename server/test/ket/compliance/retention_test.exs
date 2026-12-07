defmodule Ket.Compliance.RetentionTest do
  # retention policies, their Ops and the app-DB purge (06 §5.5); the ClickHouse side is retention_ch_test.exs
  use Ket.RepoCase, async: false

  alias Ket.{Actor, Ops, Tenancy}
  alias Ket.Audit.Entry
  alias Ket.Compliance.Jobs.{ApplyRetention, PurgeAppData}
  alias Ket.Compliance.Retention
  alias Ket.Computed.Value
  alias Ket.Ingest.{EnvConfig, Rows}
  alias Ket.Shard.Store.DB
  alias Ket.UserKV.Store.Row, as: KVRow

  @day 86_400

  setup do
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

    %{
      org: org,
      env: env,
      other: other,
      admin: %Actor{kind: :system, id: "system", org_id: org.id}
    }
  end

  defp start_oban do
    opts = Ket.Jobs.options(true, Ket.Application.jobs())
    start_supervised!({Oban, opts |> Keyword.put(:queues, []) |> Keyword.put(:testing, :manual)})
  end

  defp jobs,
    do: Repo.all(from j in Oban.Job, where: j.worker == "Ket.Compliance.Jobs.ApplyRetention")

  describe "policies and Ops" do
    test "list shows every kind with its default; events follow the env's retention_days", c do
      assert {:ok, %{policies: all, next: nil}} =
               Ops.run("retention_policies.list", c.admin, %{"env_id" => c.env.id, "limit" => 200})

      assert Enum.map(all, & &1.data_kind) == Retention.names()
      by = Map.new(all, &{&1.data_kind, &1})
      assert %{days: 365, default_days: 365, custom: false} = by["events"]
      assert %{days: 90, min_days: 7, max_days: 3650} = by["crash_occurrences"]
      assert %{days: nil, default_days: nil} = by["user_kv"]

      assert {:ok, %{policies: [%{data_kind: "events"}], next: next}} =
               Ops.run("retention_policies.list", c.admin, %{"env_id" => c.env.id, "limit" => 1})

      assert {:ok, %{policies: [%{data_kind: "sessions_release"}]}} =
               Ops.run("retention_policies.list", c.admin, %{
                 "env_id" => c.env.id,
                 "limit" => 1,
                 "after" => next
               })
    end

    test "update validates bounds, applies per env, resets with null and is audited", c do
      start_oban()

      assert {:error, %{code: :invalid_input}} =
               Ops.run("retention_policies.update", c.admin, %{
                 "env_id" => c.env.id,
                 "data_kind" => "audit_entries",
                 "days" => 30
               })

      assert {:error, %{code: :invalid_input}} =
               Ops.run("retention_policies.update", c.admin, %{
                 "env_id" => c.env.id,
                 "data_kind" => "nope",
                 "days" => 30
               })

      assert {:ok, %{policy: %{days: 30, custom: true}, existing_data: "deleted_at_next_window"}} =
               set_policy(c, "crash_occurrences", 30)

      assert Retention.effective(Tenancy.get_environment(c.env.id))["crash_occurrences"] == 30
      assert Retention.effective(Tenancy.get_environment(c.other.id))["crash_occurrences"] == 90

      assert {:ok, %{retention: %{"crash_occurrences" => 30}}} =
               EnvConfig.fetch(c.env.id)

      assert [%Entry{op: "retention_policies.update", changes: %{"days" => [90, 30]}}] =
               Repo.all(from e in Entry, where: e.op == "retention_policies.update")

      assert {:ok, %{existing_data: "keeps_old_expiry"}} = set_policy(c, "crash_occurrences", 60)
      assert {:ok, %{existing_data: "unchanged"}} = set_policy(c, "crash_occurrences", 60)

      assert {:ok, %{policy: %{days: 90, custom: false}, existing_data: "keeps_old_expiry"}} =
               set_policy(c, "crash_occurrences", nil)
    end

    test "shortening schedules one ApplyRetention per env and kind at the next window", c do
      start_oban()
      assert {:ok, _} = set_policy(c, "events", 100)
      assert {:ok, _} = set_policy(c, "events", 50)
      assert {:ok, _} = set_policy(c, "flag_exposures", 30)
      # app-DB kinds are purged daily, no job
      assert {:ok, _} = set_policy(c, "audit_entries", 90)

      assert [a, b] = Enum.sort_by(jobs(), & &1.args["kind"])
      assert a.args == %{"env_id" => c.env.id, "kind" => "events"}
      assert b.args["kind"] == "flag_exposures"
      assert a.state == "scheduled"
      assert %{hour: 2, minute: 30} = a.scheduled_at
    end

    test "kinds without enforcement answer not_enforced", c do
      assert {:ok, %{existing_data: "not_enforced"}} = set_policy(c, "agent_transcripts", 40)
      assert {:ok, %{existing_data: "not_enforced"}} = set_policy(c, "attachments", 10)

      assert {:ok, %{existing_data: "deleted_at_next_window"}} =
               set_policy(c, "audit_entries", 100)
    end

    test "the daily sweep job is not de-duplicated against a pending targeted job", c do
      start_oban()
      assert {:ok, _} = set_policy(c, "events", 50)
      {_, ApplyRetention, args: args} = ApplyRetention.cron()
      assert {:ok, %{conflict?: false}} = args |> ApplyRetention.new() |> Oban.insert()
      assert {:ok, %{conflict?: true}} = args |> ApplyRetention.new() |> Oban.insert()
      assert length(jobs()) == 2
    end

    test "retries back off up to an hour" do
      assert ApplyRetention.backoff(%Oban.Job{attempt: 1}) == 120
      assert ApplyRetention.backoff(%Oban.Job{attempt: 20}) == 3_600
    end

    test "environments.update shortening retention_days schedules the events job", c do
      start_oban()

      assert {:ok, _} =
               Ops.run("environments.update", c.admin, %{
                 "env_id" => c.env.id,
                 "retention_days" => 30
               })

      assert [%{args: %{"kind" => "events"}}] = jobs()
    end

    test "the next window is today's 02:30 UTC, or tomorrow's" do
      assert Retention.next_window(~U[2026-11-22 01:00:00Z]) == ~U[2026-11-22 02:30:00Z]
      assert Retention.next_window(~U[2026-11-22 02:30:00Z]) == ~U[2026-11-23 02:30:00Z]
    end

    test "an off kind, a removed env and app-DB kinds make ApplyRetention a no-op", c do
      assert :ok =
               ApplyRetention.perform(%Oban.Job{
                 args: %{"env_id" => c.env.id, "kind" => "user_kv"}
               })

      assert :ok =
               ApplyRetention.perform(%Oban.Job{
                 args: %{"env_id" => "env_01h455vb4pex5vsknk084sn02q", "kind" => "events"}
               })
    end
  end

  describe "ingest stamping" do
    test "flag exposures carry the flag_exposures days, events the events days", c do
      cfg = EnvConfig.default()
      assert cfg.retention["flag_exposures"] == 90

      props = ~s({"$flag":"f","$variant":"on"})

      ev =
        {"$flag_exposure", 1_700_000_000_000, "anon-1", "user-1", <<1::128>>, nil, nil,
         <<2::128>>, props, nil, nil, [], [], true}

      at = &Enum.find_index(Rows.columns(&1), fn col -> col == "retention_days" end)

      [row] =
        Rows.rows(
          :flag_exposures,
          c.env.id,
          {ev, %{retention_days: 365, flag_retention_days: 30}}
        )

      assert Enum.at(row, at.(:flag_exposures)) == 30

      # WAL entries from before the per-kind days keep the events days
      [row] = Rows.rows(:flag_exposures, c.env.id, {ev, %{retention_days: 365}})
      assert Enum.at(row, at.(:flag_exposures)) == 365

      [row] =
        Rows.rows(
          :events,
          c.env.id,
          {ev, %{retention_days: 365, flag_retention_days: 30}}
        )

      assert Enum.at(row, at.(:events)) == 365
    end
  end

  describe "PurgeAppData" do
    test "deletes audit entries past each env's policy and the default elsewhere", c do
      now = DateTime.utc_now()
      assert {:ok, _} = set_policy(c, "audit_entries", 100)
      Repo.delete_all(Entry)

      for {env, age} <- [
            {c.env.id, 150},
            {c.env.id, 50},
            {c.other.id, 150},
            {c.other.id, 400},
            {nil, 400},
            {nil, 10}
          ] do
        Repo.insert!(%Entry{
          org_id: c.org.id,
          env_id: env,
          actor_kind: "system",
          actor_id: "system",
          op: "t.#{age}",
          resource_type: "t",
          inserted_at: DateTime.add(now, -age * @day)
        })
      end

      assert :ok = PurgeAppData.perform(%Oban.Job{args: %{}})

      left = Repo.all(from e in Entry, select: {e.env_id, e.op}) |> Enum.sort()

      assert left ==
               Enum.sort([{c.env.id, "t.50"}, {c.other.id, "t.150"}, {nil, "t.10"}])
    end

    test "user_kv inactive days removes inactive users' keys and shard state, keeps the rest",
         c do
      old = DateTime.add(DateTime.utc_now(), -40 * @day)
      [u1, u2] = for n <- [1, 2], do: Ket.ID.encode("usr", <<n::128>>)

      keys = [
        {c.env.id, {:kv, u1}},
        {c.env.id, u1},
        {c.env.id, {:identity, 3}},
        {c.env.id, {:kv, u2}},
        {c.other.id, {:kv, u1}}
      ]

      {:ok, []} = DB.write(nil, for(k <- keys, do: {k, %{n: 1}, 0, 1}))
      # an undecodable stored subject is skipped, not fatal
      Repo.insert!(%DB.Row{
        env_id: c.env.id,
        subject: <<1, "junk">>,
        state: <<>>,
        version: 1,
        updated_at: old
      })

      for {env, u} <- [{c.env.id, u1}, {c.env.id, u2}, {c.other.id, u1}] do
        now = DateTime.utc_now()

        Repo.insert_all(KVRow, [
          %{
            env_id: env,
            user_id: u,
            key: "plan",
            value: ~s("pro"),
            updated_by: "test",
            version: 1,
            inserted_at: now,
            updated_at: now
          }
        ])
      end

      # u1 is inactive everywhere, u2 wrote recently; only `env` has the policy
      Repo.update_all(DB.Row, set: [updated_at: old])
      Repo.update_all(from(r in KVRow, where: r.user_id == ^u1), set: [updated_at: old])
      # u2 writes again: its shard row is fresh
      {:ok, []} = DB.write(nil, [{{c.env.id, {:kv, u2}}, %{n: 2}, 1, 2}])

      assert {:ok, _} = set_policy(c, "user_kv", 30)
      assert :ok = PurgeAppData.perform(%Oban.Job{args: %{}})

      assert {:ok, {%{}, 0}} = DB.load(nil, {c.env.id, {:kv, u1}})
      assert {:ok, {%{}, 0}} = DB.load(nil, {c.env.id, u1})
      assert {:ok, {%{n: 1}, 1}} = DB.load(nil, {c.env.id, {:identity, 3}})
      assert {:ok, {%{n: 2}, 2}} = DB.load(nil, {c.env.id, {:kv, u2}})
      assert {:ok, {%{n: 1}, 1}} = DB.load(nil, {c.other.id, {:kv, u1}})

      assert Repo.all(from r in KVRow, select: {r.env_id, r.user_id}) |> Enum.sort() ==
               Enum.sort([{c.env.id, u2}, {c.other.id, u1}])
    end

    test "computed inactive days tombstones per-user values, keeps globals and versions", c do
      sys = %Actor{kind: :system, id: "system", org_id: c.org.id}
      u = Ket.ID.encode("usr", <<7::128>>)
      {:ok, _} = Ket.Computed.put(sys, c.env.id, "score", 5, user_id: u)
      {:ok, _} = Ket.Computed.put(sys, c.env.id, "banner", "hi")
      # a value already past its TTL is wiped too
      u2 = Ket.ID.encode("usr", <<8::128>>)
      {:ok, _} = Ket.Computed.put(sys, c.env.id, "score", 6, user_id: u2)
      past = DateTime.add(DateTime.utc_now(), -9 * @day)

      Repo.update_all(from(v in Value, where: v.value == "6"), set: [expires_at: past])
      Repo.update_all(Value, set: [updated_at: DateTime.add(DateTime.utc_now(), -10 * @day)])

      assert {:ok, _} = set_policy(c, "computed", 5)
      assert :ok = PurgeAppData.perform(%Oban.Job{args: %{}})

      assert {:ok, nil} = Ket.Computed.get(c.env.id, "score", u)
      assert {:ok, %{value: "hi"}} = Ket.Computed.get(c.env.id, "banner")

      assert [{2, "null"}, {2, "null"}] =
               Repo.all(from v in Value, where: v.subject != "", select: {v.version, v.value})
    end
  end

  defp set_policy(c, kind, days),
    do:
      Ops.run("retention_policies.update", c.admin, %{
        "env_id" => c.env.id,
        "data_kind" => kind,
        "days" => days
      })
end
