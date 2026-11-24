defmodule Ket.Compliance.DSR.Task do
  @moduledoc "A row of `dsr_tasks` (06 §5.6.1): one store's part of a request."
  use Ecto.Schema

  @primary_key false
  @type t :: %__MODULE__{}

  schema "dsr_tasks" do
    field :dsr_id, Ket.ID.Type, prefix: "dsr", primary_key: true
    field :store, :string, primary_key: true
    field :env_id, Ket.ID.Type, prefix: "env"
    field :state, :string
    field :sweep, :boolean, default: false
    field :attempts, :integer, default: 0
    field :rows_affected, :integer
    field :batch_id, Ecto.UUID
    field :error, :string
    field :updated_at, :utc_datetime_usec
  end
end
