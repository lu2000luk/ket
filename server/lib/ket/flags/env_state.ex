defmodule Ket.Flags.EnvState do
  @moduledoc "A flag's state in one environment (`flag_env_states`, 05 §2.1): enabled, rules, targets, rollout."
  use Ecto.Schema

  @type t :: %__MODULE__{}

  @primary_key false
  @timestamps_opts [type: :utc_datetime_usec]
  schema "flag_env_states" do
    field :flag_id, Ket.ID.Type, prefix: "flg", primary_key: true
    field :env_id, Ket.ID.Type, prefix: "env", primary_key: true
    field :version, :integer, default: 1
    field :enabled, :boolean, default: false
    field :off_variant, :string
    field :default_serve, Ket.Types.JSON
    field :rules, Ket.Types.JSON, default: []
    field :targets, Ket.Types.JSON, default: %{}
    field :prerequisites, Ket.Types.JSON, default: []
    field :bucket_by, :string, default: "user"
    field :track_exposures, :boolean, default: true
    field :hook_enabled, :boolean, default: false
    field :allow_user_overrides, :boolean, default: false
    field :allow_script_control, :boolean, default: false
    field :locality, Ecto.Enum, values: [:local, :server]
    field :updated_by, :string
    timestamps()
  end
end
