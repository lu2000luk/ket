defmodule Ket.Repo.Migrations.CreateCloudflareDestinations do
  use Ecto.Migration
  import Ket.Migration

  # 28 §6.1 (#580): a key bound to one ingest path, and the Cloudflare OTLP destinations that use one.
  def change do
    alter table(:api_keys) do
      add :binding, :map
    end

    # one row per signal: a Cloudflare destination sends either traces or logs
    create table(:cloudflare_destinations) do
      add :env_id, references(:environments, on_delete: :delete_all), null: false
      add :integration_id, references(:integrations, on_delete: :nilify_all)
      add :name, :text, null: false
      enum(:signal, ~w(traces logs), null: false)
      enum(:mode, ~w(paste api tail), null: false, default: "paste")
      add :key_id, references(:api_keys), null: false
      # the destination Ket made or adopted in the account (#581)
      add :cloudflare_ref, :text
      add :sample_ratio, :float, null: false, default: 1.0
      add :items_per_min, :bigint
      add :service_map, :map, null: false
      add :verified_at, :utc_datetime_usec
      add :last_delivery_at, :utc_datetime_usec
      add :last_error, :text
      add :last_error_at, :utc_datetime_usec
      add :requests, :bigint, null: false, default: 0
      add :items, :bigint, null: false, default: 0
      add :bytes, :bigint, null: false, default: 0
      add :rejected, :bigint, null: false, default: 0
      add :deduped, :bigint, null: false, default: 0
      add :sampled, :bigint, null: false, default: 0
      add :limited, :bigint, null: false, default: 0
      id(:created_by)
      timestamps()
    end

    create unique_index(:cloudflare_destinations, [:env_id, :name])
    create index(:cloudflare_destinations, [:integration_id])
  end
end
