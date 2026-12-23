defmodule Ket.Legal.Envelope do
  @moduledoc """
  A signing request (`legal_envelopes`, `lge_`, 22 §12, §14): one version of a document, its signers in order and the
  final PDF. `provider` is `ket` (the built-in e-signature) or an e-sign integration (`int_`, `Ket.Legal.Provider`), whose
  id for it is `external_id`; `embedded` there: it mails nobody, the customer's app shows the signing page, which goes on
  to `return_url`. `certificate_key` is the certificate file of a vendor that has one.

  `status`: `draft` → `sent` → `in_progress` (somebody signed) → `completed`; `declined`, `expired`, `voided` end it
  before that, `failed` is a provider's error. `fields` are the boxes of the PDF once their signers are known:
  `%{"signer" (lgs_ id), "kind", "page", "x", "y", "w", "h", "key", "label", "required"}`, points from the bottom left
  of the page as it is seen. `trail_seq` and `trail_hash` are the head of its hash chain (`Ket.Legal.Trail`).
  """
  use Ket.ID.Schema, prefix: "lge"

  @type t :: %__MODULE__{}

  @statuses ~w(draft sent in_progress completed declined expired voided failed)

  schema "legal_envelopes" do
    field :project_id, Ket.ID.Type, prefix: "prj"
    field :document_id, Ket.ID.Type, prefix: "lgd"
    field :document_version_id, Ket.ID.Type, prefix: "ldv"
    field :provider, :string, default: "ket"
    field :external_id, :string
    field :embedded, :boolean, default: false
    field :return_url, :string
    field :status, :string, default: "draft"
    field :order, :string, default: "sequential"
    field :locale, :string, default: "en"
    field :message, :string
    field :fields, Ket.Types.JSON, default: []
    field :expiry_days, :integer
    field :reminder_days, :integer
    field :reminder_max, :integer
    field :sent_at, :utc_datetime_usec
    field :expires_at, :utc_datetime_usec
    field :completed_at, :utc_datetime_usec
    field :closed_at, :utc_datetime_usec
    field :void_reason, :string
    field :error, :string
    field :trail_seq, :integer, default: 0
    field :trail_hash, :string
    field :final_key, :string
    field :final_sha256, :string
    field :final_bytes, :integer
    field :certificate_key, :string
    field :created_by, :string
    timestamps()
  end

  def statuses, do: @statuses

  @doc "Whether signers may still act on it."
  def open?(%__MODULE__{status: s}), do: s in ~w(sent in_progress)
end
