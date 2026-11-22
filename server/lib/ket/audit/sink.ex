defmodule Ket.Audit.Sink do
  @moduledoc "An audit sink (`audit_sinks`, `asi_`, 06 §5.9): where an org's audit log is streamed."
  use Ket.ID.Schema, prefix: "asi"

  @derive {Inspect, except: [:secret]}
  schema "audit_sinks" do
    field :org_id, Ket.ID.Type, prefix: "org"
    field :name, :string
    field :kind, Ecto.Enum, values: [:webhook, :syslog, :s3]
    field :config, Ket.Types.JSON, default: %{}

    # Ket.Vault envelope (AAD "ket-audit-sink:<id>"): the webhook HMAC key or the S3 secret access key
    field :secret, :binary, redact: true
    field :secret_kid, :string
    field :enabled, :boolean, default: true
    field :publish_checkpoints, :boolean, default: false
    # the last checkpoint day published to this sink (publish_checkpoints)
    field :checkpoint_day, :date
    field :cursor_at, :utc_datetime_usec
    field :cursor_id, Ket.ID.Type, prefix: "aud"
    field :delivered_count, :integer, default: 0
    field :last_delivered_at, :utc_datetime_usec
    field :last_error, :string
    field :failures, :integer, default: 0
    field :deleted_at, :utc_datetime_usec
    timestamps()
  end
end
