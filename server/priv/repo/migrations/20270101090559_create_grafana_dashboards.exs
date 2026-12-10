defmodule Ket.Repo.Migrations.CreateGrafanaDashboards do
  use Ecto.Migration
  import Ket.Migration

  # 26 §17.3 (R-45, #559) `Ket.Grafana`: the Grafana dashboards Ket generates for an env and pushes to a `grafana`
  # install (`gfd_`). `key` names the generated dashboard (`fleet`, `node`, `runtime-jvm`, ...), `uid` is where Ket
  # pushes it (the copy uid after a `copy` drift), `last_pushed_hash` the SHA-256 of the pushed JSON and
  # `last_pushed_version` / `grafana_version` the versions Grafana returned on the last push and saw on the last check.
  # `drift` holds the last detected drift (when, the versions, the resolution and up to 50 changed paths).
  def change do
    create table(:grafana_dashboards) do
      add :integration_id, references(:integrations), null: false
      add :env_id, references(:environments), null: false
      add :key, :text, null: false
      add :title, :text, null: false
      add :uid, :text, null: false
      add :folder_uid, :text
      add :url, :text
      add :last_pushed_hash, :text
      add :last_pushed_version, :integer
      add :last_pushed_at, :utc_datetime_usec
      add :grafana_version, :integer
      add :checked_at, :utc_datetime_usec
      enum(:state, ~w(pending synced drifted detached error), null: false, default: "pending")
      enum(:policy, ~w(overwrite keep_theirs copy), null: false, default: "overwrite")
      add :drift, :map
      add :last_error, :text
      add :created_by, :text
      timestamps()
    end

    create unique_index(:grafana_dashboards, [:integration_id, :env_id, :key])
    create index(:grafana_dashboards, [:env_id])
  end
end
