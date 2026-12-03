defmodule Ket.Backups.NativeTest do
  # `native` analytics snapshots (13 §3.5, #251): the ClickHouse and Doris statements (goldens), and a run that
  # records where the snapshot went instead of logical rows. The statements run through an injected executor: no
  # analytics server and no S3 here (the S3 destination is #252).
  use Ket.RepoCase, async: false

  alias Ket.Analytics.Migrate
  alias Ket.Backups
  alias Ket.Backups.{Backup, Format}
  alias Ket.Backups.Sources.Analytics
  alias Ket.Test.BackupFixtures, as: F

  @target %{
    url: "https://s3.example.com/ket-backups/prod/",
    access_key_id: "AKIDEXAMPLE",
    secret_access_key: "se'cr\"et",
    region: "eu-west-1"
  }

  test "ClickHouse: one BACKUP DATABASE to S3, quotes escaped" do
    assert Analytics.native_sql(:clickhouse, "ket", @target, "bkp_x") == [
             "BACKUP DATABASE `ket` TO S3('https://s3.example.com/ket-backups/prod/bkp_x.native/', " <>
               "'AKIDEXAMPLE', 'se\\'cr\"et')"
           ]
  end

  test "Doris: the repository on the destination, then BACKUP SNAPSHOT" do
    assert Analytics.native_sql(:doris, "ket`db", @target, "bkp_x") == [
             "CREATE REPOSITORY IF NOT EXISTS `ket_backups` WITH S3 ON LOCATION \"s3://ket-backups/prod\" " <>
               "PROPERTIES (\"s3.endpoint\" = \"https://s3.example.com\", \"s3.region\" = \"eu-west-1\", " <>
               "\"s3.access_key\" = \"AKIDEXAMPLE\", \"s3.secret_key\" = \"se'cr\\\"et\", " <>
               "\"use_path_style\" = \"true\")",
             "BACKUP SNAPSHOT `ketdb`.`bkp_x` TO `ket_backups`"
           ]
  end

  defp run(c, kind, scope_kind, opts) do
    {:ok, org} =
      Ket.Tenancy.create_org(%{slug: "o#{System.unique_integer([:positive])}", name: "O"})

    {:ok, spec} =
      Backups.normalize(%{"encryption" => "none", "include" => %{"analytics" => "native"}})

    id = Ket.ID.generate("bkp")

    Repo.insert!(%Backup{
      id: id,
      scope: scope_kind,
      org_id: org.id,
      source: "manual",
      status: "running",
      destination: %{"kind" => "staging"},
      started_at: DateTime.utc_now(),
      created_by: "test"
    })

    side = Migrate.side(kind, :fake, doris_url: "mysql://h:9030/ketprod")
    {id, Backups.run(id, spec, [staging_dir: c.staging, analytics: side] ++ opts)}
  end

  test "an instance run records the native snapshot; failures never echo the statement", c do
    c = Map.put(c, :staging, F.staging())
    me = self()

    exec = fn sql ->
      send(me, {:sql, sql})
      :ok
    end

    {id, {:error, e}} = run(c, :doris, "org", native_target: @target, native_exec: exec)
    assert e.message =~ "instance-scope only"
    assert %{status: "failed"} = Repo.get!(Backup, id)
    refute_received {:sql, _}

    {id, {:ok, row}} = run(c, :doris, "instance", native_target: @target, native_exec: exec)
    assert row.status == "ok"
    assert_received {:sql, "CREATE REPOSITORY" <> _}
    assert_received {:sql, "BACKUP SNAPSHOT `ketprod`.`" <> rest}
    assert rest =~ id
    assert row.header["contents"]["analytics"]["mode"] == "native"

    {:ok, m, _} =
      Format.reduce(Path.join(c.staging, row.location), nil, fn
        {:manifest, m}, _ ->
          m

        {:begin, %{"path" => "analytics/" <> _}}, _ ->
          flunk("logical analytics rows in a native backup")

        _, acc ->
          acc
      end)

    assert m["analytics"]["native"] == %{
             "backend" => "doris",
             "location" => "ket_backups:#{id}",
             "version" => Ket.Analytics.schema_version()
           }

    {_id, {:error, e}} =
      run(c, :doris, "instance", native_target: @target, native_exec: fn _ -> {:error, :boom} end)

    assert e.message == "the native doris snapshot failed"

    {_id, {:error, e}} = run(c, :duckdb, "instance", native_target: @target)
    assert e.message =~ "ClickHouse and Doris only"

    {_id, {:error, e}} = run(c, :clickhouse, "instance", [])
    assert e.message =~ "S3-compatible destination"
  end
end
