defmodule Ket.Integrations.EnvOverride do
  @moduledoc """
  One environment's difference from a project integration (`integration_env_overrides`, 12 §2.2): `config` keys
  that replace the install's, credentials (a `Ket.Vault` envelope of the keys that differ) and `disabled`. On an
  org integration only `disabled` is used: a project turning the org integration off in that environment (R-8).
  """
  use Ecto.Schema

  @type t :: %__MODULE__{}

  @primary_key false
  @timestamps_opts [type: :utc_datetime_usec]
  @derive {Inspect, except: [:credentials_enc]}
  schema "integration_env_overrides" do
    field :integration_id, Ket.ID.Type, prefix: "int", primary_key: true
    field :env_id, Ket.ID.Type, prefix: "env", primary_key: true
    field :config, Ket.Types.JSON, default: %{}
    field :credentials_enc, :binary, redact: true
    field :kid, :string
    field :disabled, :boolean, default: false
    timestamps()
  end
end
