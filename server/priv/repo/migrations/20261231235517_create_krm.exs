defmodule Ket.Repo.Migrations.CreateKrm do
  use Ecto.Migration
  import Ket.Migration

  # 26 §9, §5.2, §22 (R-45, #551) `Ket.Krm`: KRM monitors (`krm_`), config profiles (`krp_`) and the resolved config
  # versions pushed to the agents (`krv_`); key kind `krm` (`ket_krm_`) with `monitor_id` and the enrollment fields.
  # The `api_keys.kind` CHECK gains `krm`: Postgres swaps the constraint; SQLite/libSQL rewrites the stored table
  # definition (sqlite.org/lang_altertable.html §7, the documented way to change a CHECK: every row still passes
  # the wider check, and no table rebuild touches the tables referencing `api_keys`). libSQL's `ALTER COLUMN ... TO`
  # cuts a column definition at its first comma, so it cannot change an `IN (...)` check.
  @kinds ~w(pk sk vk pat sat mcp mcr agt)

  def up do
    create table(:krm_monitors) do
      add :org_id, references(:orgs), null: false
      add :project_id, references(:projects), null: false
      add :env_id, references(:environments), null: false
      add :name, :text, null: false
      add :description, :text
      add :profile_ids, :map, null: false, default: fragment("'[]'")
      add :overrides, :map, null: false, default: fragment("'{}'")
      add :labels, :map, null: false, default: fragment("'{}'")
      add :enabled, :boolean, null: false, default: true
      add :transport_hint, :text
      add :offline_after_s, :integer
      enum(:state, ~w(pending online degraded offline disabled), null: false, default: "pending")
      add :state_reason, :text
      add :state_changed_at, :utc_datetime_usec
      add :last_seen_at, :utc_datetime_usec
      add :agent_version, :text
      add :protocol, :integer
      add :os, :text
      add :arch, :text
      add :hostname, :text
      add :machine_id_hash, :text
      add :boot_id, :text
      add :machine_changed_at, :utc_datetime_usec
      id(:config_version_id)
      add :config_version, :integer, null: false, default: 0
      id(:applied_version_id)
      add :applied_version, :integer
      add :config_error, :text
      add :local_overrides, :map, null: false, default: fragment("'{}'")
      add :overrides_report, :map, null: false, default: fragment("'{}'")
      add :collectors, :map, null: false, default: fragment("'{}'")
      add :available, :map, null: false, default: fragment("'[]'")
      add :buffer, :map, null: false, default: fragment("'{}'")
      add :buffer_bytes, :bigint, null: false, default: 0
      add :dropped_total, :bigint, null: false, default: 0
      add :clock_skew_ms, :integer
      add :inventory, :map, null: false, default: fragment("'{}'")
      add :last_seq, :bigint, null: false, default: 0
      add :self, :boolean, null: false, default: false
      add :created_by, :text
      timestamps()
    end

    create unique_index(:krm_monitors, [:env_id, :name])
    create index(:krm_monitors, [:org_id])
    create index(:krm_monitors, [:state, :last_seen_at])

    create table(:krm_profiles) do
      add :org_id, references(:orgs), null: false
      add :project_id, references(:projects), null: false
      add :env_id, references(:environments), null: false
      add :name, :text, null: false
      add :description, :text
      add :config, :map, null: false, default: fragment("'{}'")
      add :position, :integer, null: false, default: 0
      add :created_by, :text
      timestamps()
    end

    create unique_index(:krm_profiles, [:env_id, :name])

    create table(:krm_config_versions) do
      add :monitor_id, references(:krm_monitors, on_delete: :delete_all), null: false
      add :env_id, references(:environments), null: false
      add :version, :integer, null: false
      add :config, :map, null: false
      add :sha256, :text, null: false
      add :inputs, :map, null: false, default: fragment("'{}'")
      add :summary, :text
      add :author, :text
      add :acked_at, :utc_datetime_usec
      add :ack_ok, :boolean
      add :ack_error, :text
      timestamps(updated_at: false)
    end

    create unique_index(:krm_config_versions, [:monitor_id, :version])

    alter table(:api_keys) do
      add :monitor_id, references(:krm_monitors, on_delete: :nilify_all)
      add :krm_enroll, :map
      add :enroll_uses, :integer, null: false, default: 0
    end

    create index(:api_keys, [:monitor_id])
    kind_check(@kinds, @kinds ++ ["krm"])
  end

  def down do
    execute("DELETE FROM api_keys WHERE kind = 'krm'")
    kind_check(@kinds ++ ["krm"], @kinds)
    drop index(:api_keys, [:monitor_id])

    alter table(:api_keys) do
      remove :monitor_id
      remove :krm_enroll
      remove :enroll_uses
    end

    drop table(:krm_config_versions)
    drop table(:krm_profiles)
    drop table(:krm_monitors)
  end

  defp kind_check(from, to) do
    if Ket.Repo.dialect(repo()) == :postgres do
      execute("ALTER TABLE api_keys DROP CONSTRAINT api_keys_kind_check")
      execute("ALTER TABLE api_keys ADD CONSTRAINT api_keys_kind_check CHECK (#{in_list(to)})")
    else
      flush()
      %{rows: [[version]]} = repo().query!("PRAGMA schema_version")

      %{rows: [[sql]]} =
        repo().query!("SELECT sql FROM sqlite_master WHERE type = 'table' AND name = 'api_keys'")

      unless String.contains?(sql, in_list(from)),
        do: raise("api_keys has no CHECK (#{in_list(from)})")

      repo().query!("PRAGMA writable_schema = ON")

      repo().query!(
        "UPDATE sqlite_master SET sql = ? WHERE type = 'table' AND name = 'api_keys'",
        [
          String.replace(sql, in_list(from), in_list(to))
        ]
      )

      repo().query!("PRAGMA writable_schema = OFF")
      # other connections reload the schema when they see the new version
      repo().query!("PRAGMA schema_version = #{version + 1}")
    end
  end

  defp in_list(kinds), do: "kind IN (#{Enum.map_join(kinds, ", ", &"'#{&1}'")})"
end
