defmodule Ket.Backups.AnalyticsTest do
  # The analytics section of a backup (13 §3.2, §4 step 3, #251) on every analytics backend of the shared suite
  # (ClickHouse, DuckDB; Doris by its goldens): base tables and finalized rollups through the #200 reader, scoped by
  # env_id, under the write freeze, and the 50 % WAL fallback that lifts it early and marks the run fuzzy.
  use Ket.AnalyticsCase, repo: true

  alias Ket.{Backups, Tenancy}
  alias Ket.Analytics.{Freeze, Migrate, Schema}
  alias Ket.Backups.{Backup, Format}
  alias Ket.QueryFixture, as: Q
  alias Ket.Test.BackupFixtures, as: F

  setup do
    fx = Q.setup_db()
    on_exit(fn -> Q.drop(fx) end)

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

    on_exit(fn -> if Freeze.frozen?(), do: Freeze.unfreeze("test") end)
    %{org: org, p: p, e1: e1, e2: e2, side: side, staging: F.staging()}
  end

  defp backup(c, scope, opts) do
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

    {:ok, row} = Backups.run(id, spec, [staging_dir: c.staging, analytics: c.side] ++ opts)
    path = Path.join(c.staging, row.location)
    {:ok, entries, report} = Format.reduce(path, %{}, &collect/2)
    {row, entries, report.header}
  end

  defp collect({:manifest, m}, acc), do: Map.put(acc, :manifest, m)
  defp collect(event, acc), do: F.collect(event, acc)

  defp events(entries), do: elem(entries["analytics/events"], 1)

  test "an instance backup reads every analytics table under the freeze", c do
    after_cut = fn _snap -> assert Freeze.frozen?() end
    {row, entries, header} = backup(c, %{kind: :instance}, after_cut: after_cut)
    refute Freeze.frozen?()
    assert row.consistency == "strict"

    tables = Migrate.base_tables() ++ Migrate.rollup_tables()
    got = for {"analytics/" <> t, _} <- entries, do: t
    assert Enum.sort(got) == Enum.sort(tables)
    assert length(events(entries)) == 5

    an = header["contents"]["analytics"]
    assert an["mode"] == "logical" and an["tables"] == length(tables)
    assert an["rows"] == Enum.sum(for {"analytics/" <> _, {:rows, rs}} <- entries, do: length(rs))

    by_path = Map.new(entries.manifest["entries"], &{&1["path"], &1})
    assert by_path["analytics/events"]["rows"] == 5
    assert %{"n" => 5, "sha256" => "sha256:" <> _} = by_path["analytics/events"]["sample"]
    assert header["schema"]["analyticsKind"] == to_string(Ket.Analytics.name())
  end

  test "an environment backup reads only its environment's rows", c do
    {_row, entries, _header} =
      backup(c, %{kind: :env, project_id: c.p.id, env_id: c.e1.id}, [])

    i = Enum.find_index(Schema.columns("events"), &(&1 == "env_id"))
    rows = events(entries)
    assert length(rows) == 3
    e1 = c.e1.id |> Ket.ID.decode() |> elem(1) |> elem(1)

    for r <- rows do
      v = Enum.at(r, i)
      assert v == e1 or v == Ecto.UUID.cast!(e1)
    end

    # tables without env_id are instance-only
    for {"analytics/" <> t, _} <- entries,
        do: assert("env_id" in Schema.columns(t), t)
  end

  test "the write-ahead log at 50 % lifts the freeze early and marks the backup fuzzy", c do
    {row, entries, header} = backup(c, %{kind: :instance}, wal_fill: fn -> 0.6 end)
    refute Freeze.frozen?()
    assert row.consistency == "fuzzy" and header["consistency"] == "fuzzy"
    assert entries.manifest["consistencyReason"] =~ "50 %"
    # the read goes on: nothing is missing
    assert length(events(entries)) == 5
  end
end
