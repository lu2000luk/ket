defmodule Ket.Compliance.DSR.Request do
  @moduledoc """
  A row of `data_subject_requests` (06 §5.6.1). `subject_value` is a `Ket.Vault` envelope bound to the row id
  (AAD `"dsr:" <> id`); `subject_hash` is `Ket.Compliance.Subject.hash(env, kind <> ":", value)`, the dedupe key.
  """
  use Ecto.Schema

  @primary_key {:id, Ket.ID.Type, prefix: "dsr", autogenerate: false}
  @type t :: %__MODULE__{}

  schema "data_subject_requests" do
    field :env_id, Ket.ID.Type, prefix: "env"
    field :type, :string
    field :subject_kind, :string
    field :subject_value, :binary, redact: true
    field :subject_hash, :binary
    field :resolved_set_key, :string
    field :status, :string
    field :options, Ket.Types.JSON, default: %{}
    field :reference, :string
    field :region, :string
    field :jurisdiction, :string
    field :submission_id, Ket.ID.Type, prefix: "dss"
    field :contact, :string, default: "none"
    field :requested_by, :string
    field :requested_at, :utc_datetime_usec
    field :deadline_at, :utc_datetime_usec
    field :logically_done_at, :utc_datetime_usec
    field :completed_at, :utc_datetime_usec
    field :report_key, :string
    field :export_key, :string
    field :export_expires_at, :utc_datetime_usec
    field :error, :string
    timestamps(type: :utc_datetime_usec)
  end

  @doc false
  def __data_classes__,
    do: %{subject_value: [:identifier, :encrypted], subject_hash: [:identifier]}

  @doc false
  def __dsr_exempt__,
    do:
      "the request record itself: kept 3 years to re-apply erasures after a restore (dsr_records retention)"
end
