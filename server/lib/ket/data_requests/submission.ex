defmodule Ket.DataRequests.Submission do
  @moduledoc """
  A `dsr_submissions` row (14 §14). What the requester typed is in `Ket.Vault` envelopes bound to the row id
  (`identity_enc`, `answers_enc`, `messages_enc`, `contact_email_enc`); every token and code is stored hashed.

  `status`: `unverified` (an email step is open) → `verified` → `accepted` (a `dsr_id`) | `rejected`, with
  `needs_review` when a member must decide, `expired` when nobody confirmed, `spam` when the form's traps or limits
  caught it. `info_requested_at` is set while a member waits for a reply; `closed_at` once the outcome was sent.
  """
  use Ket.ID.Schema, prefix: "dss"

  @type t :: %__MODULE__{}

  schema "dsr_submissions" do
    field :form_id, Ket.ID.Type, prefix: "dsf"
    field :form_version, :integer
    field :env_id, Ket.ID.Type, prefix: "env"
    field :status, :string
    field :request_type, :string
    field :jurisdiction, :string
    field :identity_enc, :binary, redact: true
    field :answers_enc, :binary, redact: true
    field :messages_enc, :binary, redact: true
    field :files, Ket.Types.JSON, default: []
    field :subject_hash, :binary
    field :person_hash, :binary
    field :ip_hash, :binary
    field :contact_email_enc, :binary, redact: true
    field :contact_ok, :boolean, default: false
    field :verified_via, Ket.Types.JSON, default: []
    field :dsr_id, Ket.ID.Type, prefix: "dsr"
    field :source, :string
    field :client, Ket.Types.JSON, default: %{}
    field :locale, :string
    field :status_token_hash, :binary, redact: true
    field :verify_hash, :binary, redact: true
    field :verify_expires_at, :utc_datetime_usec
    field :code_hash, :binary, redact: true
    field :code_expires_at, :utc_datetime_usec
    field :code_attempts, :integer, default: 0
    field :emails_sent, :integer, default: 0
    field :download_hash, :binary, redact: true
    field :download_code_hash, :binary, redact: true
    field :download_expires_at, :utc_datetime_usec
    field :download_attempts, :integer, default: 0
    field :downloads, :integer, default: 0
    field :reason, :string
    field :info_requested_at, :utc_datetime_usec
    field :deadline_at, :utc_datetime_usec
    field :verified_at, :utc_datetime_usec
    field :expires_at, :utc_datetime_usec
    field :closed_at, :utc_datetime_usec
    field :redacted_at, :utc_datetime_usec
    timestamps()
  end

  @doc "The statuses."
  def statuses, do: ~w(unverified verified needs_review accepted rejected expired spam)

  @doc false
  def __data_classes__,
    do: %{
      identity_enc: [:identifier, :encrypted],
      answers_enc: [:encrypted],
      messages_enc: [:encrypted],
      contact_email_enc: [:contact, :encrypted],
      subject_hash: [:identifier],
      person_hash: [:identifier]
    }
end
