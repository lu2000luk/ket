defmodule Ket.Repo.Migrations.CreateConnectors do
  use Ecto.Migration
  import Ket.Migration

  # App-DB connectors (03 §12.1, `Ket.Connectors`). Credentials are stored unencrypted until Ket.Vault exists
  # (01 §13), like webhook_incoming and revenue_sources; `version` bumps on every config change and keys the pools.
  def change do
    create table(:connectors) do
      add :org_id, references(:orgs), null: false
      add :project_id, references(:projects), null: false
      add :name, :text, null: false

      enum(:kind, [:postgres, :mysql, :redis, :mongodb, :sqlite, :clickhouse, :http], null: false)

      add :description, :text
      timestamps()
      add :deleted_at, :utc_datetime_usec
    end

    create unique_index(:connectors, [:project_id, :name], where: "deleted_at IS NULL")

    create table(:connector_env_configs, primary_key: false) do
      add :connector_id, references(:connectors), null: false, primary_key: true
      add :env_id, references(:environments), null: false, primary_key: true
      add :settings, :map, null: false
      add :credentials, :map
      add :fingerprint, :text
      enum(:mode, [:read_only, :read_write], null: false, default: "read_only")
      add :private_network, :boolean, null: false, default: true
      add :pool_size, :integer, null: false, default: 3
      add :max_concurrency, :integer, null: false, default: 20
      add :statement_timeout_ms, :integer, null: false, default: 2000
      enum(:status, [:untested, :ok, :failing, :disabled], null: false, default: "untested")
      add :last_tested_at, :utc_datetime_usec
      add :last_latency_ms, :integer
      add :last_error, :text
      add :version, :integer, null: false, default: 1
      add :updated_by, :text, null: false
      timestamps()
    end

    create index(:connector_env_configs, [:env_id])
  end
end
