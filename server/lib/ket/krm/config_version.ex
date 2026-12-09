defmodule Ket.Krm.ConfigVersion do
  @moduledoc """
  One resolved config of a monitor (`krm_config_versions`, `krv_`, 26 §5.2): `config` is levels 1–4 resolved (what
  the agent gets), `sha256` its canonical JSON hash, `inputs` the monitor's own settings at that point (`overrides`,
  `profile_ids`) so a rollback restores them, and the agent's ack (`acked_at`, `ack_ok`, `ack_error`). `version`
  counts up per monitor; at most 200 are kept.
  """
  use Ket.ID.Schema, prefix: "krv"

  @type t :: %__MODULE__{}

  schema "krm_config_versions" do
    field :monitor_id, Ket.ID.Type, prefix: "krm"
    field :env_id, Ket.ID.Type, prefix: "env"
    field :version, :integer
    field :config, Ket.Types.JSON
    field :sha256, :string
    field :inputs, Ket.Types.JSON, default: %{}
    field :summary, :string
    field :author, :string
    field :acked_at, :utc_datetime_usec
    field :ack_ok, :boolean
    field :ack_error, :string
    timestamps(updated_at: false)
  end
end
