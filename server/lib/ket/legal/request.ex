defmodule Ket.Legal.Request do
  @moduledoc """
  Something a counterparty asks for (`legal_requests`, `lrq_`, 22 §13.2, §16.3) and a member decides. Type
  `objection`: against the sub-processor change announced with `document_version` of `document_id`, from a
  subscriber or a party. `status`: `needs_review` → `approved` (accepted) or `rejected`. `body` is sealed
  (`Ket.Legal.Sealed`): `%{"text", "name", "email", "answer"}`.

  Seam (#428): the public request page adds its types and statuses here.
  """
  use Ket.ID.Schema, prefix: "lrq"

  @type t :: %__MODULE__{}
  @derive {Inspect, except: [:sealed, :body]}

  schema "legal_requests" do
    field :project_id, Ket.ID.Type, prefix: "prj"
    field :type, :string
    field :status, :string, default: "needs_review"
    field :document_id, Ket.ID.Type, prefix: "lgd"
    field :document_version, :integer
    field :party_id, Ket.ID.Type, prefix: "lgp"
    field :subscriber_id, Ket.ID.Type, prefix: "sps"
    field :sealed, :binary, redact: true
    field :kid, :string
    field :body, :map, virtual: true, default: %{}
    field :source_hash, :binary, redact: true
    field :decided_by, :string
    field :decided_at, :utc_datetime_usec
    timestamps()
  end

  @doc "The types."
  def types, do: ~w(objection)

  @doc "The statuses."
  def statuses, do: ~w(needs_review approved rejected)
end
