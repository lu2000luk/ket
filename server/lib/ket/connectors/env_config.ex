defmodule Ket.Connectors.EnvConfig do
  @moduledoc """
  A connector's target in one environment (`connector_env_configs`, 03 §12.1): non-secret `settings` (host, port,
  database, tls), write-only `credentials`, the access `mode`, egress (`private_network`, OD-29), pool limits and
  the last test result. `version` bumps on every change: pools are keyed by it, so a changed target or credential
  never reuses an old connection (the old pool idles out).

  shortcut: `credentials` is plain JSON text until `Ket.Vault` exists (01 §13); move it to `credentials_enc` + `kid`
  with the vault.
  """
  use Ecto.Schema
  import Ecto.Changeset

  @type t :: %__MODULE__{}

  @primary_key false
  @timestamps_opts [type: :utc_datetime_usec]
  @derive {Inspect, except: [:credentials]}
  schema "connector_env_configs" do
    field :connector_id, Ket.ID.Type, prefix: "cnn", primary_key: true
    field :env_id, Ket.ID.Type, prefix: "env", primary_key: true
    field :settings, Ket.Types.JSON
    field :credentials, Ket.Types.JSON, redact: true
    field :fingerprint, :string
    field :mode, Ecto.Enum, values: [:read_only, :read_write], default: :read_only
    field :private_network, :boolean, default: true
    field :pool_size, :integer, default: 3
    field :max_concurrency, :integer, default: 20
    field :statement_timeout_ms, :integer, default: 2000
    field :status, Ecto.Enum, values: [:untested, :ok, :failing, :disabled], default: :untested
    field :last_tested_at, :utc_datetime_usec
    field :last_latency_ms, :integer
    field :last_error, :string
    field :version, :integer, default: 1
    field :updated_by, :string
    timestamps()
  end

  @doc false
  def changeset(c, attrs) do
    c
    |> cast(attrs, [
      :settings,
      :credentials,
      :fingerprint,
      :mode,
      :private_network,
      :pool_size,
      :max_concurrency,
      :statement_timeout_ms,
      :status,
      :version,
      :updated_by
    ])
    |> validate_required([:settings, :updated_by])
    |> validate_number(:pool_size, greater_than_or_equal_to: 1, less_than_or_equal_to: 10)
    |> validate_number(:max_concurrency, greater_than_or_equal_to: 1, less_than_or_equal_to: 1000)
    |> validate_number(:statement_timeout_ms,
      greater_than_or_equal_to: 10,
      less_than_or_equal_to: 60_000
    )
  end
end
