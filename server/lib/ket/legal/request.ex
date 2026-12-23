defmodule Ket.Legal.Request do
  @moduledoc """
  Something a counterparty asks for (`legal_requests`, `lrq_`, 22 §13.2, §16.3).

    * Type `objection`: against the sub-processor change announced with `document_version` of `document_id`, from a
      subscriber or a party. `needs_review` → `approved` (accepted) or `rejected`. `body`: `%{"text", "name", "email",
      "answer"}`.
    * Type `document`: an agreement asked for on a request page (`page_id`, `template`). `unverified` → `verified` (the
      mailbox is proven, the requester reads the document) → `needs_review` or directly `approved` (being issued) →
      `signing` → `signed`; or `rejected`, `expired`, `spam`. `body`: `%{"company" => %{…}, "name", "title", "email",
      "vars" => %{}, "custom" => %{}, "answer"}`. `reason` says why it waits or how it ended (`reasons/0`), `error` what
      stopped it from being issued.

  `body` is sealed (`Ket.Legal.Sealed`).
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
    field :page_id, Ket.ID.Type, prefix: "lrp"
    field :page_version, :integer
    field :envelope_id, Ket.ID.Type, prefix: "lge"
    field :template, :string
    field :locale, :string
    field :email_hash, :binary, redact: true
    field :ip_hash, :binary, redact: true
    field :country, :string
    field :reason, :string
    field :error, :string
    field :sealed, :binary, redact: true
    field :kid, :string
    field :body, :map, virtual: true, default: %{}
    field :source_hash, :binary, redact: true
    field :code_hash, :binary, redact: true
    field :code_expires_at, :utc_datetime_usec
    field :code_attempts, :integer, default: 0
    field :emails_sent, :integer, default: 0
    field :verified_at, :utc_datetime_usec
    field :expires_at, :utc_datetime_usec
    field :decided_by, :string
    field :decided_at, :utc_datetime_usec
    timestamps()
  end

  @doc "The types."
  def types, do: ~w(objection document)

  @doc "The statuses."
  def statuses,
    do: ~w(unverified verified needs_review approved signing signed rejected expired spam)

  @doc """
  `needs_review`: `approval` (the page wants a member), `domain` (the email domain could not be tied to the company),
  `party` (it names a customer you have, from another domain), `failed` (see `error`), `voided` (its envelope was
  voided). `rejected`: `member` or `declined` (the customer did not sign). `spam`: `honeypot`, `too_fast`,
  `address_limit` or `member`.
  """
  def reasons,
    do: ~w(approval domain party failed voided member declined honeypot too_fast address_limit)
end
