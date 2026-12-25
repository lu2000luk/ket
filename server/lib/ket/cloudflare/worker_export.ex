defmodule Ket.Cloudflare.WorkerExport do
  @moduledoc """
  A worker whose export Ket turned on (`cloudflare_worker_exports`, `cfw_`, 28 §8.4): `destinations` maps each signal
  to the destination names Ket added, `before` is the observability block without them (what turning it off restores)
  and `written` the block Ket wrote (`Ket.Cloudflare.Observability`). `state`: `exporting`, `removed` (a deploy
  dropped one of the names) or `gone` (the worker is not in the account any more), as of `checked_at`.
  """
  use Ket.ID.Schema, prefix: "cfw"

  @type t :: %__MODULE__{}

  schema "cloudflare_worker_exports" do
    field :integration_id, Ket.ID.Type, prefix: "int"
    field :account_id, :string
    field :script, :string
    field :destinations, Ket.Types.JSON
    field :before, Ket.Types.JSON
    field :written, Ket.Types.JSON
    field :state, Ecto.Enum, values: [:exporting, :removed, :gone], default: :exporting
    field :removed_at, :utc_datetime_usec
    field :deployed_at, :string
    field :deployed_from, :string
    field :checked_at, :utc_datetime_usec
    timestamps()
  end
end
