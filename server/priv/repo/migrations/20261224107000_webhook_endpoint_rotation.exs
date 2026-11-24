defmodule Ket.Repo.Migrations.WebhookEndpointRotation do
  use Ecto.Migration

  # 08 §3.3 secret rotation of outbound endpoints: for 24 h after `webhooks.rotate_secret` requests are signed with
  # both the new secret and `previous_secret` (stored like `secret`, see 20261122295000).
  def change do
    alter table(:webhook_endpoints) do
      add :previous_secret, :text
      add :previous_expires_at, :utc_datetime_usec
    end
  end
end
