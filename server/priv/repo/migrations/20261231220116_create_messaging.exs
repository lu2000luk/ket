defmodule Ket.Repo.Migrations.CreateMessaging do
  use Ecto.Migration
  import Ket.Migration

  # 05 §2.3 (R-28, roadmap #116): channel connections, subscription topics and per-user subscriptions, suppressions,
  # and `message_deliveries`, the app-DB half of the delivery log (as built: the pipeline's dedupe key, the payload a
  # retried send needs, the provider message id callbacks look up, and the status history); every status change is
  # also a row of the analytics `deliveries` table.
  def change do
    create table(:channel_connections) do
      add :env_id, references(:environments), null: false
      enum(:channel, [:email, :webhook, :slack, :discord], null: false)
      add :provider, :text, null: false
      add :name, :text, null: false
      add :config, :map, null: false
      add :secret_ct, :binary
      add :is_default, :boolean, null: false, default: false
      add :verified_at, :utc_datetime_usec
      add :deleted_at, :utc_datetime_usec
      timestamps()
    end

    create index(:channel_connections, [:env_id, :channel])

    create unique_index(:channel_connections, [:env_id, :name], where: "deleted_at IS NULL")

    create table(:subscription_topics) do
      add :project_id, references(:projects), null: false
      add :key, :text, null: false
      add :name, :text, null: false
      add :channels, :map, null: false
      enum(:default_status, [:opted_in, :opted_out], null: false)
      timestamps()
    end

    create unique_index(:subscription_topics, [:project_id, :key])

    create table(:user_subscriptions, primary_key: false) do
      add :env_id, references(:environments), null: false, primary_key: true
      id(:user_id, null: false, primary_key: true)

      add :topic_id, references(:subscription_topics, on_delete: :delete_all),
        null: false,
        primary_key: true

      add :channel, :text, null: false, primary_key: true
      enum(:status, [:opted_in, :opted_out], null: false)
      add :source, :text, null: false
      add :updated_at, :utc_datetime_usec, null: false
    end

    create table(:suppressions, primary_key: false) do
      add :env_id, references(:environments), null: false, primary_key: true
      add :channel, :text, null: false, primary_key: true
      add :address_hash, :binary, null: false, primary_key: true

      enum(:reason, [:hard_bounce, :complaint, :unsubscribe_all, :manual, :invalid], null: false)

      add :inserted_at, :utc_datetime_usec, null: false
    end

    create table(:message_deliveries) do
      add :env_id, references(:environments), null: false
      id(:user_id)
      add :channel, :text, null: false
      id(:connection_id)
      add :provider, :text
      enum(:category, [:marketing, :transactional, :operational], null: false)
      add :topic, :text
      id(:template_id)
      add :template_version, :integer
      id(:journey_id)
      add :journey_version, :integer
      add :node_id, :text
      add :source, :text, null: false
      add :status, :text, null: false
      add :reason, :text
      add :idempotency_key, :text, null: false
      add :provider_message_id, :text
      add :address_hash, :binary
      add :message, :map
      add :history, :map, null: false
      add :attempts, :integer, null: false, default: 0
      add :cost_micros, :bigint
      add :sent_at, :utc_datetime_usec
      timestamps()
    end

    create unique_index(:message_deliveries, [:env_id, :idempotency_key])
    create index(:message_deliveries, [:env_id, :inserted_at])
    create index(:message_deliveries, [:env_id, :user_id])
    create index(:message_deliveries, [:connection_id, :provider_message_id])
  end
end
