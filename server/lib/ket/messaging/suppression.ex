defmodule Ket.Messaging.Suppression do
  @moduledoc """
  A suppressed address (`suppressions`, 05 §2.3): `sha256` of the normalized address per channel, so the list holds
  no address. Reasons: `hard_bounce`, `complaint` (provider callbacks), `unsubscribe_all`, `manual`, `invalid`.
  """
  use Ecto.Schema

  @type t :: %__MODULE__{}

  @primary_key false
  schema "suppressions" do
    field :env_id, Ket.ID.Type, prefix: "env", primary_key: true
    field :channel, :string, primary_key: true
    field :address_hash, :binary, primary_key: true
    field :reason, :string
    field :inserted_at, :utc_datetime_usec
  end
end
