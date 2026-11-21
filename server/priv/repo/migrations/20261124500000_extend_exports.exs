defmodule Ket.Repo.Migrations.ExtendExports do
  use Ecto.Migration
  import Ket.Migration

  # 02 §12.1/§12.2 completeness: more destination kinds, formats, column selection, row filters, path templates;
  # ad-hoc exports. `export_destinations.kind` keeps its s3/file CHECK (SQLite cannot alter a CHECK in place):
  # the destination kind now lives in `provider`, and `kind` is the storage family (`file` or `s3` = remote).
  def change do
    alter table(:export_destinations) do
      enum(:provider, [:s3, :gcs, :azure, :http, :file])
      enum(:format, [:parquet, :csv, :jsonl], null: false, default: "parquet")
      enum(:compression, [:none, :gzip, :zstd], null: false, default: "zstd")
      add :columns, :map
      add :filters, :map
      add :path_template, :text
      add :region, :text
    end

    execute "UPDATE export_destinations SET provider = kind", ""

    create table(:adhoc_exports) do
      add :org_id, references(:orgs), null: false
      add :project_id, references(:projects), null: false
      add :env_id, references(:environments), null: false
      enum(:status, [:pending, :running, :succeeded, :failed, :cancelled], null: false)
      add :source, :map, null: false
      enum(:format, [:csv, :jsonl, :parquet, :json], null: false)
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

    create index(:adhoc_exports, [:env_id, :inserted_at])
    create index(:adhoc_exports, [:expires_at])
  end
end
