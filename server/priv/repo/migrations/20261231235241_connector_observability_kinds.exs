defmodule Ket.Repo.Migrations.ConnectorObservabilityKinds do
  use Ecto.Migration
  import Ket.Migration

  # 12 §7.2 (#241): connector kinds `prometheus`, `loki` and `tempo`. Postgres swaps the kind CHECK; SQLite cannot
  # alter one, so `connectors` is rebuilt with its child `connector_env_configs` (copy both, drop the child first,
  # then the parent, rename: no foreign key ever points at a missing row, with or without a transaction).
  @old [:postgres, :mysql, :redis, :mongodb, :sqlite, :clickhouse, :http]
  @kinds @old ++ [:prometheus, :loki, :tempo]
  @connector_cols ~w(id org_id project_id name kind description inserted_at updated_at deleted_at)
  @config_cols ~w(connector_id env_id settings credentials fingerprint mode private_network pool_size max_concurrency
                  statement_timeout_ms status last_tested_at last_latency_ms last_error version updated_by inserted_at
                  updated_at credentials_enc kid)

  def up, do: kinds(@kinds, false)
  def down, do: kinds(@old, true)

  defp kinds(kinds, drop_new?) do
    if drop_new? do
      new = in_list(@kinds -- @old)

      execute(
        "DELETE FROM connector_env_configs WHERE connector_id IN (SELECT id FROM connectors WHERE kind IN (#{new}))"
      )

      execute("DELETE FROM connectors WHERE kind IN (#{new})")
    end

    if Ket.Repo.dialect(repo()) == :postgres do
      execute("ALTER TABLE connectors DROP CONSTRAINT connectors_kind_check")

      execute(
        "ALTER TABLE connectors ADD CONSTRAINT connectors_kind_check CHECK (kind IN (#{in_list(kinds)}))"
      )
    else
      rebuild(kinds)
    end
  end

  defp in_list(kinds), do: Enum.map_join(kinds, ", ", &"'#{&1}'")

  defp rebuild(kinds) do
    create table(:connectors_v2) do
      add :org_id, references(:orgs), null: false
      add :project_id, references(:projects), null: false
      add :name, :text, null: false
      enum(:kind, kinds, null: false)
      add :description, :text
      timestamps()
      add :deleted_at, :utc_datetime_usec
    end

    create table(:connector_env_configs_v2, primary_key: false) do
      add :connector_id, references(:connectors_v2), null: false, primary_key: true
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
      add :credentials_enc, :binary
      add :kid, :text
    end

    flush()
    copy("connectors", "connectors_v2", @connector_cols)
    copy("connector_env_configs", "connector_env_configs_v2", @config_cols)

    drop index(:connector_env_configs, [:env_id])
    drop table(:connector_env_configs)
    drop index(:connectors, [:project_id, :name])
    drop table(:connectors)
    # SQLite rewrites the child's foreign key to the new name on rename
    rename table(:connectors_v2), to: table(:connectors)
    rename table(:connector_env_configs_v2), to: table(:connector_env_configs)
    create unique_index(:connectors, [:project_id, :name], where: "deleted_at IS NULL")
    create index(:connector_env_configs, [:env_id])
  end

  defp copy(from, to, cols) do
    cols = Enum.join(cols, ", ")
    execute("INSERT INTO #{to} (#{cols}) SELECT #{cols} FROM #{from}")
  end
end
