defmodule Ket.Messaging.Connection do
  @moduledoc """
  A channel connection (`channel_connections`, `chn_`, env level, 05 §2.3): one provider account of a channel.
  `config` holds the non-secret settings of `Ket.Messaging.Providers`, `secret_ct` the credentials as one
  `Ket.Vault` envelope (AAD `"messaging-channel:" <> id`). `is_default` marks the channel's connection a send
  without an explicit connection uses. Removed connections keep their row (`deleted_at`) for the delivery log.
  """
  use Ket.ID.Schema, prefix: "chn"

  @type t :: %__MODULE__{}

  schema "channel_connections" do
    field :env_id, Ket.ID.Type, prefix: "env"
    field :channel, :string
    field :provider, :string
    field :name, :string
    field :config, Ket.Types.JSON, default: %{}
    field :secret_ct, :binary, redact: true
    field :is_default, :boolean, default: false
    field :verified_at, :utc_datetime_usec
    field :deleted_at, :utc_datetime_usec
    timestamps()
  end
end
