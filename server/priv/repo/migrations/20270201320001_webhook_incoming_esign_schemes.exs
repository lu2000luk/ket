defmodule Ket.Repo.Migrations.WebhookIncomingEsignSchemes do
  use Ecto.Migration
  import Ket.Migration

  # 22 §15 (#427): the e-sign vendors' verification schemes `docusign`, `dropbox_sign`, `documenso` and `opensign`. The
  # scheme CHECK cannot be altered on SQLite, so the table is rebuilt (copy, drop, rename) on both dialects, like
  # 20270102100272.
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
    :none,
    :bearer,
    :grafana,
    :cap,
    :typeform,
    :tally,
    :surveymonkey,
    :url_secret
  ]
  @schemes @old ++ [:docusign, :dropbox_sign, :documenso, :opensign]
  @copy ~w(id org_id env_id name scheme secret previous_secret previous_expires_at signature_header timestamp_header
           description enabled allowed_cidrs handlers inserted_at updated_at deleted_at)

  def up, do: endpoints(@schemes, "")

  # going down drops the endpoints the old schema cannot hold
  def down, do: endpoints(@old, " WHERE scheme IN (#{Enum.map_join(@old, ", ", &"'#{&1}'")})")

  defp endpoints(schemes, filter) do
    create table(:webhook_incoming_v5) do
      add :org_id, references(:orgs), null: false
      add :env_id, references(:environments)
      add :name, :text, null: false
      enum(:scheme, schemes, null: false)
      add :secret, :text
      add :previous_secret, :text
      add :previous_expires_at, :utc_datetime_usec
      add :signature_header, :text
      add :timestamp_header, :text
      add :description, :text
      add :enabled, :boolean, null: false, default: true
      add :allowed_cidrs, :map
      add :handlers, :map
      timestamps()
      add :deleted_at, :utc_datetime_usec
    end

    flush()
    cols = Enum.join(@copy, ", ")

    execute(
      "INSERT INTO webhook_incoming_v5 (#{cols}) SELECT #{cols} FROM webhook_incoming#{filter}"
    )

    drop index(:webhook_incoming, [:env_id, :name])
    drop table(:webhook_incoming)
    rename table(:webhook_incoming_v5), to: table(:webhook_incoming)
    create unique_index(:webhook_incoming, [:env_id, :name], where: "deleted_at IS NULL")
  end
end
