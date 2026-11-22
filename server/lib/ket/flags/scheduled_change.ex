defmodule Ket.Flags.ScheduledChange do
  @moduledoc """
  A scheduled flag change (`flag_scheduled_changes`, 05 §2.1, §5.3): `patch` (the `flags.update` state fields plus
  `enabled`, string keys) applied to one flag in one environment at `run_at` by `Ket.Flags.Schedules.tick/1`.
  `applied_version` is the state version the change wrote; `error` why it failed.
  """
  use Ket.ID.Schema, prefix: "fsc"

  @type t :: %__MODULE__{}

  schema "flag_scheduled_changes" do
    field :flag_id, Ket.ID.Type, prefix: "flg"
    field :env_id, Ket.ID.Type, prefix: "env"
    field :run_at, :utc_datetime_usec
    field :patch, Ket.Types.JSON
    field :status, Ecto.Enum, values: [:pending, :applied, :failed, :cancelled]
    field :comment, :string
    field :created_by, :string
    field :applied_at, :utc_datetime_usec
    field :applied_version, :integer
    field :error, :string
    field :cancelled_by, :string
    # the flag's key, filled by `Ket.Flags.Schedules` reads
    field :key, :string, virtual: true
    timestamps()
  end
end
