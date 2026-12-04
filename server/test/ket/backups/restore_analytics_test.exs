defmodule Ket.Backups.RestoreAnalyticsTest do
  # The analytics half of a restore (13 §8.3–§8.5, #253) on the backends of the shared suite: an instance backup
  # loads into a fresh DuckDB (cross-kind when the suite runs ClickHouse) with every event, and `replace` of one
  # env deletes and reloads only that env's rows.
  use Ket.AnalyticsCase, repo: true

  alias Ket.Analytics.{Freeze, Migrate}
  alias Ket.{Backups, Tenancy}
  alias Ket.Backups.{Backup, Restore}
  alias Ket.Migrate.AppDB.Conn
  alias Ket.QueryFixture, as: Q
  alias Ket.Test.BackupFixtures, as: F

  @moduletag :tmp_dir

  setup %{tmp_dir: dir} do
    fx = Q.setup_db()
    on_exit(fn -> Q.drop(fx) end)

    prev = Application.get_env(:ket, Ket.Backups)
    staging = F.staging()
    Application.put_env(:ket, Ket.Backups, staging_dir: staging)

    on_exit(fn ->
      if prev,
        do: Application.put_env(:ket, Ket.Backups, prev),
        else: Application.delete_env(:ket, Ket.Backups)

      Ket.Maintenance.apply_state(%{instance: nil, envs: %{}})
      if Freeze.frozen?(), do: Freeze.unfreeze("test")
    end)

    {:ok, org} = Tenancy.create_org(%{slug: "a", name: "A"})
    {:ok, p} = Tenancy.create_project(%{org_id: org.id, slug: "p", name: "P"})

    env = fn slug ->
      {:ok, e} =
        Tenancy.create_environment(%{project_id: p.id, slug: slug, name: slug, kind: :staging})

      e
    end

    [e1, e2] = [env.("e1"), env.("e2")]
    uuid = fn e -> e.id |> Ket.ID.decode() |> elem(1) |> elem(1) |> Ecto.UUID.cast!() end

    Q.events(fx, [
      {"a1", 1, "$pageview", "2026-03-01 10:00:00", env: uuid.(e1), path: "/a"},
      {"a2", 1, "signup", "2026-03-01 10:05:00", env: uuid.(e1), props: %{"plan" => "pro"}},
      {"a3", 2, "$pageview", "2026-03-02 11:00:00", env: uuid.(e1)},
      {"b1", 3, "$pageview", "2026-03-02 12:00:00", env: uuid.(e2)},
      {"b2", 3, "purchase", "2026-03-03 12:30:00", env: uuid.(e2)}
    ])

    side =
      case fx.backend do
        :duckdb -> Migrate.side(:duckdb, fx.w)
        :clickhouse -> Migrate.side(:clickhouse, Q.db_conn(fx))
      end

    %{fx: fx, org: org, p: p, e1: e1, e2: e2, uuid: uuid, side: side, staging: staging, dir: dir}
  end

  defp backup(c, scope) do
    {:ok, spec} = Backups.normalize(%{"encryption" => "none"})
    id = Ket.ID.generate("bkp")

    Repo.insert!(%Backup{
      id: id,
      scope: to_string(scope.kind),
      org_id: c.org.id,
      project_id: scope[:project_id],
      env_id: scope[:env_id],
      source: "manual",
      status: "running",
      destination: %{"kind" => "staging"},
      started_at: DateTime.utc_now(),
      created_by: "test"
    })

    {:ok, row} = Backups.run(id, spec, staging_dir: c.staging, analytics: c.side)
    Path.join(c.staging, row.location)
  end

  test "an instance backup restores into a fresh DuckDB with every event", c do
    file = backup(c, %{kind: :instance})
    duck = Ket.DuckDBFixture.start()
    to = Migrate.target(:duckdb, duck.duck)

    path = Path.join(c.dir, "app.db")
    {:ok, app} = Conn.open("sqlite", "file:" <> path, create: true)
    Ket.Repo.impl().put_dynamic_repo(Ket.Repo.impl())
    on_exit(fn -> Conn.close(app) end)

    assert {:ok, report} = Restore.execute(file, %{mode: "empty"}, app: app, analytics: to)
    assert report["mismatches"] == []
    assert {:ok, 5} = Migrate.count(to, "events")
    assert %{"kept" => 5} = report["tables"]["analytics/events"]
  end

  test "replace of one env deletes and reloads only that env's analytics rows", c do
    file = backup(c, %{kind: :env, project_id: c.p.id, env_id: c.e1.id})
    Q.events(c.fx, [{"a4", 4, "late", "2026-03-04 10:00:00", env: c.uuid.(c.e1)}])
    assert {:ok, 6} = Migrate.count(c.side, "events")

    assert {:ok, report} =
             Restore.execute(file, %{mode: "replace", skip_pre_restore: true}, analytics: c.side)

    assert report["mismatches"] == []
    assert {:ok, 5} = Migrate.count(c.side, "events")
    assert %{"kept" => 3} = report["tables"]["analytics/events"]
  end
end
