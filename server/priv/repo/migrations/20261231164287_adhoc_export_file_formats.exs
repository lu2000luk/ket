defmodule Ket.Repo.Migrations.AdhocExportFileFormats do
  use Ecto.Migration
  import Ket.Migration

  # 15 §6.5: `insights.export` files are ad-hoc export rows too (xlsx, svg, png, pdf). The format CHECK cannot be
  # altered on SQLite, so the table is rebuilt (copy, drop, rename) on both dialects.
  @formats [:csv, :jsonl, :parquet, :json, :xlsx, :svg, :png, :pdf]
  @old [:csv, :jsonl, :parquet, :json]
  @copy ~w(id org_id project_id env_id status source format filename rows bytes storage_key error created_by
           expires_at finished_at inserted_at updated_at)

  def up, do: rebuild(@formats, nil)
  def down, do: rebuild(@old, @old)

  defp rebuild(formats, keep) do
    create table(:adhoc_exports_next) do
      add :org_id, references(:orgs), null: false
      add :project_id, references(:projects), null: false
      add :env_id, references(:environments), null: false
      enum(:status, [:pending, :running, :succeeded, :failed, :cancelled], null: false)
      add :source, :map, null: false
      enum(:format, formats, null: false)
      add :filename, :text, null: false
      add :rows, :integer
      add :bytes, :integer
      add :storage_key, :text
      add :error, :text
      add :created_by, :text
      add :expires_at, :utc_datetime_usec
      add :finished_at, :utc_datetime_usec
      timestamps()
    end

    flush()
    cols = Enum.join(@copy, ", ")
    filter = if keep, do: " WHERE format IN (#{Enum.map_join(keep, ", ", &"'#{&1}'")})", else: ""

    execute("INSERT INTO adhoc_exports_next (#{cols}) SELECT #{cols} FROM adhoc_exports#{filter}")

    drop index(:adhoc_exports, [:env_id, :inserted_at])
    drop index(:adhoc_exports, [:expires_at])
    drop table(:adhoc_exports)
    rename table(:adhoc_exports_next), to: table(:adhoc_exports)
    create index(:adhoc_exports, [:env_id, :inserted_at])
    create index(:adhoc_exports, [:expires_at])
  end
end
