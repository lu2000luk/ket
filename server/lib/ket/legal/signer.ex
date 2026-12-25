defmodule Ket.Legal.Signer do
  @moduledoc """
  Somebody an envelope is sent to (`legal_signers`, `lgs_`, 22 §12, §14.2). `role` is `owner`, `party`, `witness` or
  `cc` (gets the signed copy only); `position` the signing order. `verification`: `link_and_code` (a code is emailed when
  the link is opened), `link`, or `member` (`member_id` signs in the dashboard; `auto`: with the stored signature they
  allowed). `status`: `waiting` (not their turn) → `notified` → `opened` → `verified` → `signed` or `declined`; `copy`
  for `cc`.

  `sealed` (`Ket.Legal.Sealed`) opens to `data`: `name`, `email`, `title`, and once signed `signature`
  (`%{"kind", "text", "hand", "strokes", "initials"}`), `values` (texts by field key), `ip`, `user_agent`; `reason` once
  declined. `verification` `provider`: they sign at an e-sign vendor, which calls them `external_id`; `data` keeps their
  `access_code` until the vendor has it. Only hashes of the link token, the emailed code and the access code are stored.
  """
  use Ket.ID.Schema, prefix: "lgs"

  @type t :: %__MODULE__{}
  @derive {Inspect, except: [:sealed, :data, :token_hash, :access_hash, :code_hash]}

  schema "legal_signers" do
    field :envelope_id, Ket.ID.Type, prefix: "lge"
    field :position, :integer
    field :role, :string
    field :status, :string, default: "waiting"
    field :verification, :string
    field :member_id, :string
    field :external_id, :string
    field :auto, :boolean, default: false
    field :sealed, :binary, redact: true
    field :kid, :string
    field :data, :map, virtual: true
    field :token_hash, :binary, redact: true
    field :access_hash, :binary, redact: true
    field :access_attempts, :integer, default: 0
    field :code_hash, :binary, redact: true
    field :code_expires_at, :utc_datetime_usec
    field :code_attempts, :integer, default: 0
    field :codes_sent, :integer, default: 0
    field :code_sent_at, :utc_datetime_usec
    field :reminders, :integer, default: 0
    field :next_reminder_at, :utc_datetime_usec
    field :notified_at, :utc_datetime_usec
    field :opened_at, :utc_datetime_usec
    field :verified_at, :utc_datetime_usec
    field :consented_at, :utc_datetime_usec
    field :signed_at, :utc_datetime_usec
    field :declined_at, :utc_datetime_usec
    field :signature_kind, :string
    field :browser, :string
    field :country, :string
    timestamps()
  end

  @doc "The statuses of somebody who was asked and has not answered."
  def asked, do: ~w(notified opened verified)
end
