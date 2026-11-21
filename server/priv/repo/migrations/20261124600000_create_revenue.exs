defmodule Ket.Repo.Migrations.CreateRevenue do
  use Ecto.Migration
  import Ket.Migration

  # Revenue analytics (01 §1, 02 §7.8, `Ket.Revenue`). Sources hold the provider secrets unencrypted until Ket.Vault
  # exists (01 §13), like webhook_incoming. revenue_customers maps a provider customer to a Ket app user (and its
  # country); revenue_subscriptions is the last known state per App Store / Play subscription, used to label events
  # (trial conversion, plan changes) and to price Play refunds.
  def change do
    create table(:revenue_sources) do
      add :org_id, references(:orgs), null: false
      add :env_id, references(:environments), null: false
      enum(:provider, [:stripe, :app_store, :play], null: false)
      add :name, :text, null: false
      add :description, :text
      add :enabled, :boolean, null: false, default: true
      add :secret, :text
      add :previous_secret, :text
      add :previous_expires_at, :utc_datetime_usec
      add :api_key, :text
      add :credentials, :text
      add :config, :map, null: false
      add :backfill_status, :text
      add :backfill_error, :text
      add :backfill_finished_at, :utc_datetime_usec
      timestamps()
      add :deleted_at, :utc_datetime_usec
    end

    create unique_index(:revenue_sources, [:env_id, :name], where: "deleted_at IS NULL")

    create table(:revenue_settings) do
      add :env_id, references(:environments), null: false
      add :reporting_currency, :text, null: false
      add :fx_rates, :map, null: false
      timestamps()
    end

    create unique_index(:revenue_settings, [:env_id])

    create table(:revenue_customers) do
      add :env_id, references(:environments), null: false
      add :source_id, references(:revenue_sources), null: false
      add :customer_id, :text, null: false
      add :app_user_id, :text
      add :country, :text
      add :origin, :text
      timestamps()
    end

    create unique_index(:revenue_customers, [:source_id, :customer_id])

    create table(:revenue_subscriptions) do
      add :source_id, references(:revenue_sources), null: false
      add :key, :text, null: false
      add :root, :text, null: false
      add :customer_id, :text
      add :app_user_id, :text
      add :product, :text
      add :plan, :text
      add :currency, :text
      add :mrr_micros, :bigint, null: false, default: 0
      add :last_amount_micros, :bigint, null: false, default: 0
      add :is_trial, :boolean, null: false, default: false
      add :status, :text
      add :last_ts, :bigint, null: false, default: 0
      timestamps()
    end

    create unique_index(:revenue_subscriptions, [:source_id, :key])
  end
end
