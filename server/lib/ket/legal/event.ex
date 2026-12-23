defmodule Ket.Legal.Event do
  @moduledoc "A row of an envelope's signing trail (`legal_events`, 22 §14.4), written by `Ket.Legal.Trail` only."
  use Ecto.Schema

  @type t :: %__MODULE__{}
  @derive {Inspect, except: [:sealed]}
  @primary_key false

  schema "legal_events" do
    field :envelope_id, Ket.ID.Type, prefix: "lge", primary_key: true
    field :seq, :integer, primary_key: true
    field :kind, :string
    field :actor, :string
    field :signer_id, :string
    field :doc_sha256, :string
    field :browser, :string
    field :country, :string
    field :client_sha256, :string
    field :sealed, :binary, redact: true
    field :kid, :string
    field :details, Ket.Types.JSON, default: %{}
    field :prev_hash, :string
    field :hash, :string
    field :inserted_at, :utc_datetime_usec
  end
end
