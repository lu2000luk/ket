defmodule Ket.Pipelines.Run do
  @moduledoc """
  One export window of a destination (`export_runs`, 02 §12.1): `[window_start, window_end)` of `received_at`.
  `tables` maps each table to `%{rows, min, max, files}` once it is written.
  """
  use Ket.ID.Schema, prefix: "exr"

  @type t :: %__MODULE__{}

  schema "export_runs" do
    field :destination_id, Ket.ID.Type, prefix: "whk"
    field :env_id, Ket.ID.Type, prefix: "env"
    field :window_start, :utc_datetime_usec
    field :window_end, :utc_datetime_usec

    field :status, Ecto.Enum,
      values: [:pending, :running, :succeeded, :failed, :cancelled],
      default: :pending

    field :backfill, :boolean, default: false
    field :attempts, :integer, default: 0
    field :tables, Ket.Types.JSON
    field :error, :string
    field :finished_at, :utc_datetime_usec
    timestamps()
  end
end
