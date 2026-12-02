defmodule Ket.Compliance.RetentionCHTest do
  # 06 §5.5.2 against a throwaway ClickHouse database migrated with the real migrations: TTLs remove rows past
  # their stamped retention, ApplyRetention deletes existing rows past a shortened policy, PurgeObjects deletes
  # expired objects. ClickHouse only: it drives TTL merges and the ClickHouse connection below Ket.Analytics; the
  # DuckDB retention is tested by #195's store tests.
  use Ket.AnalyticsCase, repo: true, backends: [:clickhouse]

  alias Ket.{Actor, Ops, Tenancy}
  alias Ket.Compliance.Jobs.{ApplyRetention, PurgeObjects}
  alias Ket.Compliance.ObjectRefs
  alias Ket.QueryFixture, as: F

  @day 86_400

  setup_all do
    fx = F.setup_db()
    on_exit(fn -> F.drop(fx) end)
    %{fx: fx}
  end

  @moduletag :tmp_dir

  setup %{fx: fx, tmp_dir: dir} do
    {:ok, ch} = Ch.start_link(F.conn() ++ [database: fx.db])

    for t <-
          ~w(events sessions users flag_exposures crash_occurrences script_invocations object_refs),
        do: Ch.query!(ch, "TRUNCATE TABLE #{t}")

    Application.put_env(:ket, Ket.Compliance.Retention, conn: ch)
    Application.put_env(:ket, Ket.Storage, root: dir)

    on_exit(fn ->
      Application.delete_env(:ket, Ket.Compliance.Retention)
      Application.delete_env(:ket, Ket.Storage)
    end)

    {:ok, org} = Tenancy.create_org(%{slug: "acme", name: "Acme"})
    {:ok, prj} = Tenancy.create_project(%{org_id: org.id, slug: "app", name: "App"})

    [env, other] =
      for s <- ~w(prod dev) do
        {:ok, e} =
          Tenancy.create_environment(%{project_id: prj.id, slug: s, name: s, kind: :custom})

        e
      end

    %{
      ch: ch,
      org: org,
      prj: prj,
      env: env,
      other: other,
      admin: %Actor{kind: :system, id: "system", org_id: org.id}
    }
  end

  defp uuid(env_id) do
    {:ok, bin} = Ket.ID.decode(env_id, "env")
    Ecto.UUID.cast!(bin)
  end

  defp ago(days), do: System.os_time(:second) - days * @day

  defp event(ch, env_id, n, age_days, retention_days) do
    Ch.query!(
      ch,
      """
      INSERT INTO events (env_id, ts, event, uuid, distinct_id, user_id, session_id, retention_days, received_at)
      SELECT toUUID({e:String}), toDateTime64({ts:Int64}, 3, 'UTC'), 'e', generateUUIDv4(), 'd', generateUUIDv4(),
        toUUID({s:String}), {r:UInt16}, now64(3)
      """,
      %{
        "e" => uuid(env_id),
        "ts" => ago(age_days),
        "s" => F.uuid(1000 + n),
        "r" => retention_days
      }
    )
  end

  defp exposure(ch, env_id, age_days, retention_days) do
    Ch.query!(
      ch,
      """
      INSERT INTO flag_exposures (env_id, flag_key, day, user_id, variant, first_ts, last_ts, exposures, retention_days)
      SELECT toUUID({e:String}), 'f', toDate(toDateTime({ts:Int64}, 'UTC')), generateUUIDv4(), 'on',
        now64(3), now64(3), 1, {r:UInt16}
      """,
      %{"e" => uuid(env_id), "ts" => ago(age_days), "r" => retention_days}
    )
  end

  defp count(ch, table, env_id),
    do:
      Ch.query!(ch, "SELECT count() FROM #{table} WHERE env_id = toUUID({e:String})", %{
        "e" => uuid(env_id)
      }).rows

  defp set_policy(c, kind, days),
    do:
      Ops.run("retention_policies.update", c.admin, %{
        "env_id" => c.env.id,
        "data_kind" => kind,
        "days" => days
      })

  test "TTL removes events, sessions and flag exposures past their stamped retention at merge",
       c do
    event(c.ch, c.env.id, 1, 3, 1)
    event(c.ch, c.env.id, 2, 3, 30)
    exposure(c.ch, c.env.id, 3, 1)
    exposure(c.ch, c.env.id, 3, 30)

    for t <- ~w(events sessions flag_exposures), do: Ch.query!(c.ch, "OPTIMIZE TABLE #{t} FINAL")

    assert count(c.ch, "events", c.env.id) == [[1]]
    assert count(c.ch, "sessions", c.env.id) == [[1]]
    assert count(c.ch, "flag_exposures", c.env.id) == [[1]]
  end

  test "a shortened events policy deletes the env's older rows, other envs and newer rows stay",
       c do
    for {n, age} <- [{1, 50}, {2, 5}] do
      event(c.ch, c.env.id, n, age, 365)
      event(c.ch, c.other.id, 10 + n, age, 365)
    end

    exposure(c.ch, c.env.id, 50, 365)

    assert {:ok, %{existing_data: "deleted_at_next_window"}} = set_policy(c, "events", 30)

    assert :ok =
             ApplyRetention.perform(%Oban.Job{args: %{"env_id" => c.env.id, "kind" => "events"}})

    assert count(c.ch, "events", c.env.id) == [[1]]
    assert count(c.ch, "sessions", c.env.id) == [[1]]
    # the per-user rollup of the 50-day-old user goes too
    assert count(c.ch, "users", c.env.id) == [[1]]
    assert count(c.ch, "events", c.other.id) == [[2]]
    assert count(c.ch, "users", c.other.id) == [[2]]
    # another kind: untouched until its own policy changes
    assert count(c.ch, "flag_exposures", c.env.id) == [[1]]

    assert {:ok, _} = set_policy(c, "flag_exposures", 7)

    assert :ok =
             ApplyRetention.perform(%Oban.Job{
               args: %{"env_id" => c.env.id, "kind" => "flag_exposures"}
             })

    assert count(c.ch, "flag_exposures", c.env.id) == [[0]]
  end

  test "the daily sweep enforces policies below a fixed table TTL (script_invocations)", c do
    for {env, age} <- [{c.env.id, 10}, {c.env.id, 1}, {c.other.id, 10}] do
      Ch.query!(
        c.ch,
        """
        INSERT INTO script_invocations (env_id, ts, inv_id, script_id, version_id, hook, hook_class, runtime,
          trigger_id, status, cold, node)
        SELECT toUUID({e:String}), toDateTime64({ts:Int64}, 3, 'UTC'), generateUUIDv4(), generateUUIDv4(),
          generateUUIDv4(), 'h', 'sync', 'js', '', 'ok', false, 'n'
        """,
        %{"e" => uuid(env), "ts" => ago(age)}
      )
    end

    # per-user rollups past their stamped retention (no TTL on aggregating tables)
    event(c.ch, c.env.id, 1, 10, 5)
    event(c.ch, c.env.id, 2, 10, 30)

    assert {:ok, _} = set_policy(c, "script_invocations", 5)
    assert :ok = ApplyRetention.perform(%Oban.Job{args: %{"sweep" => true}})

    assert count(c.ch, "users", c.env.id) == [[1]]

    assert count(c.ch, "script_invocations", c.env.id) == [[1]]
    assert count(c.ch, "script_invocations", c.other.id) == [[1]]
  end

  test "PurgeObjects deletes expired objects; a shortened attachments policy deletes older ones and their refs",
       c do
    ids = %{org_id: c.org.id, project_id: c.prj.id, env_id: c.env.id}

    # "old" is past its 30 days but inside the 7 days its ref outlives it
    refs =
      for {name, age, days} <- [{"old", 33, 30}, {"mid", 20, 30}, {"new", 0, 30}] do
        key = Ket.Storage.key(ids, "attachments", "att_#{name}", "bin")
        {:ok, _} = Ket.Storage.put(key, "x")

        %{
          env_id: c.env.id,
          kind: "attachments",
          ts: DateTime.from_unix!(ago(age)),
          key: key,
          size: 1,
          retention_days: days
        }
      end

    # a ref whose key can never be deleted does not block the others
    bad = %{hd(refs) | key: "../bad", ts: DateTime.from_unix!(ago(35))}
    assert :ok = ObjectRefs.insert([bad | refs], [])
    [old, mid, new] = Enum.map(refs, & &1.key)

    assert :ok = PurgeObjects.perform(%Oban.Job{args: %{}})
    assert {:error, _} = Ket.Storage.get(old)
    assert {:ok, "x"} = Ket.Storage.get(mid)
    # refs outlive their objects (TTL + 7 days); a second run is a no-op
    assert count(c.ch, "object_refs", c.env.id) == [[4]]
    assert :ok = PurgeObjects.perform(%Oban.Job{args: %{}})

    assert {:ok, _} = set_policy(c, "attachments", 10)

    assert :ok =
             ApplyRetention.perform(%Oban.Job{
               args: %{"env_id" => c.env.id, "kind" => "attachments"}
             })

    assert {:error, _} = Ket.Storage.get(mid)
    assert {:ok, "x"} = Ket.Storage.get(new)

    assert Ch.query!(c.ch, "SELECT key FROM object_refs ORDER BY key").rows |> List.flatten() ==
             Enum.sort([new])
  end
end
