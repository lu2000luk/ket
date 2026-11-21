defmodule Ket.Repo.Migrations.WebhookIncomingPresets do
  use Ecto.Migration
  import Ket.Migration

  # 03 §6.2 incoming webhooks: more verification presets, allowed source CIDRs and a handler filter per endpoint.
  # The scheme CHECK cannot be altered on SQLite, so the table is rebuilt (copy, drop, rename) on both dialects.
  @schemes [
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
  @old [:standard_webhooks, :stripe, :github, :hmac, :none]
  @copy ~w(id org_id env_id name scheme secret previous_secret previous_expires_at signature_header description
           enabled inserted_at updated_at deleted_at)

  def up, do: rebuild(@schemes, true)
  def down, do: rebuild(@old, false)

  defp rebuild(schemes, new?) do
    create table(:webhook_incoming_next) do
      add :org_id, references(:orgs), null: false
      add :env_id, references(:environments), null: false
      add :name, :text, null: false
      enum(:scheme, schemes, null: false)
      add :secret, :text
      add :previous_secret, :text
      add :previous_expires_at, :utc_datetime_usec
      add :signature_header, :text
      add :description, :text
      add :enabled, :boolean, null: false, default: true
      if new?, do: add(:allowed_cidrs, :map)
      if new?, do: add(:handlers, :map)
      timestamps()
      add :deleted_at, :utc_datetime_usec
    end

    flush()
    cols = Enum.join(@copy, ", ")
    filter = if new?, do: "", else: " WHERE scheme IN (#{Enum.map_join(@old, ", ", &"'#{&1}'")})"

    execute(
      "INSERT INTO webhook_incoming_next (#{cols}) SELECT #{cols} FROM webhook_incoming#{filter}"
    )

    drop index(:webhook_incoming, [:env_id, :name])
    drop table(:webhook_incoming)
    rename table(:webhook_incoming_next), to: table(:webhook_incoming)
    create unique_index(:webhook_incoming, [:env_id, :name], where: "deleted_at IS NULL")
  end
end
