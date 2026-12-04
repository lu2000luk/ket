defmodule Ket.Repo.Migrations.WebhookIncomingIntegrations do
  use Ecto.Migration
  import Ket.Migration

  # 12 §2.1 (R-30): integration inbound endpoints reuse webhook_incoming. New verification schemes `bearer`, `grafana`
  # and `cap`, a `timestamp_header` (Grafana's optional HMAC timestamp) and a nullable `env_id`, since an org or
  # project integration owns an endpoint outside any environment; its delivery log rows have no environment either.
  # The scheme CHECK and NOT NULL cannot be altered on SQLite, so both tables are rebuilt (copy, drop, rename) on both
  # dialects, like 20261124400000.
  @old [
    :standard_webhooks,
    :stripe,
    :github,
    :gitlab,
    :gitea,
    :slack,
    :shopify,
    :twilio,
    :jwt,
    :basic,
    :hmac,
    :none
  ]
  @schemes @old ++ [:bearer, :grafana, :cap]
  @copy ~w(id org_id env_id name scheme secret previous_secret previous_expires_at signature_header description
           enabled allowed_cidrs handlers inserted_at updated_at deleted_at)
  @copy_deliveries ~w(id endpoint_id env_id status reason ip body_bytes job_id replay_of inserted_at)

  def up do
    endpoints(@schemes, true)
    deliveries(true)
  end

  def down do
    endpoints(@old, false)
    deliveries(false)
  end

  defp endpoints(schemes, new?) do
    create table(:webhook_incoming_v3) do
      add :org_id, references(:orgs), null: false
      add :env_id, references(:environments), null: new?
      add :name, :text, null: false
      enum(:scheme, schemes, null: false)
      add :secret, :text
      add :previous_secret, :text
      add :previous_expires_at, :utc_datetime_usec
      add :signature_header, :text
      if new?, do: add(:timestamp_header, :text)
      add :description, :text
      add :enabled, :boolean, null: false, default: true
      add :allowed_cidrs, :map
      add :handlers, :map
      timestamps()
      add :deleted_at, :utc_datetime_usec
    end

    flush()
    cols = Enum.join(@copy, ", ")

    # going down drops the endpoints the old schema cannot hold
    filter =
      if new?,
        do: "",
        else: " WHERE env_id IS NOT NULL AND scheme IN (#{Enum.map_join(@old, ", ", &"'#{&1}'")})"

    execute(
      "INSERT INTO webhook_incoming_v3 (#{cols}) SELECT #{cols} FROM webhook_incoming#{filter}"
    )

    drop index(:webhook_incoming, [:env_id, :name])
    drop table(:webhook_incoming)
    rename table(:webhook_incoming_v3), to: table(:webhook_incoming)
    create unique_index(:webhook_incoming, [:env_id, :name], where: "deleted_at IS NULL")
  end

  defp deliveries(new?) do
    create table(:webhook_incoming_deliveries_v2) do
      id(:endpoint_id, null: false)
      add :env_id, references(:environments), null: new?
      enum(:status, [:received, :duplicate, :rejected], null: false)
      add :reason, :text
      add :ip, :text
      add :body_bytes, :integer
      add :job_id, :bigint
      id(:replay_of)
      timestamps(updated_at: false)
    end

    flush()
    cols = Enum.join(@copy_deliveries, ", ")
    filter = if new?, do: "", else: " WHERE env_id IS NOT NULL"

    execute(
      "INSERT INTO webhook_incoming_deliveries_v2 (#{cols}) SELECT #{cols} FROM webhook_incoming_deliveries#{filter}"
    )

    drop index(:webhook_incoming_deliveries, [:endpoint_id, :inserted_at])
    drop index(:webhook_incoming_deliveries, [:inserted_at])
    drop table(:webhook_incoming_deliveries)
    rename table(:webhook_incoming_deliveries_v2), to: table(:webhook_incoming_deliveries)
    create index(:webhook_incoming_deliveries, [:endpoint_id, :inserted_at])
    create index(:webhook_incoming_deliveries, [:inserted_at])
  end
end
