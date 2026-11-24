defmodule Ket.Feedback.Entry do
  @moduledoc """
  A row of `feedback` (06 §3.3): one piece of feedback, the inbox's source of truth. `sentiment_*` are frozen at
  submit time (06 §3.6), `contact_email` is a `Ket.Vault` envelope bound to the row id, `estimated_score` is set
  only for `source = "estimated"` rows (`Ket.Feedback.record_estimate/2`).
  """
  use Ecto.Schema

  @primary_key {:id, Ket.ID.Type, prefix: "fbk", autogenerate: false}
  @type t :: %__MODULE__{}

  schema "feedback" do
    field :env_id, Ket.ID.Type, prefix: "env"
    field :client_id, Ket.ID.Type, prefix: "cli"
    # the client's feedback id (or Sentry event id), unique per env: dedupe only, never the row id
    field :client_key, Ecto.UUID
    field :source, :string
    field :kind, :string
    field :rating, :integer
    field :rating_scale, :integer
    field :sentiment_value, :string
    field :sentiment_label, :string
    field :sentiment_score, :float
    field :estimated_score, :float
    field :message, :string
    field :contact_email, :binary, redact: true
    field :url, :string
    field :user_id, Ket.ID.Type, prefix: "usr"
    field :app_user_id, :string
    field :anonymous_id, :string
    field :session_id, Ecto.UUID
    field :identity_verified, :boolean, default: false
    field :crash_id, Ecto.UUID
    field :issue_id, Ket.ID.Type, prefix: "iss"
    field :event_id, Ecto.UUID
    field :ai_conversation_id, Ket.ID.Type, prefix: "cnv"
    field :ai_message_id, Ket.ID.Type, prefix: "msg"
    field :ai_request_id, Ket.ID.Type, prefix: "air"
    field :screenshot_key, :string
    field :metadata, Ket.Types.JSON, default: %{}
    field :status, :string, default: "new"
    field :assignee_member_id, Ket.ID.Type, prefix: "mem"
    field :priority, :integer
    field :category, :string
    field :tags, Ket.Types.JSON, default: []
    field :ai_category, :string
    field :ai_sentiment_value, :string
    field :ai_sentiment_score, :float
    field :ai_urgency, :integer
    field :ai_summary, :string
    field :ai_language, :string
    field :cluster_id, Ket.ID.Type, prefix: "fcl"
    field :survey_id, Ket.ID.Type, prefix: "srv"
    field :ai_triaged_at, :utc_datetime_usec
    field :inserted_at, :utc_datetime_usec
    field :updated_at, :utc_datetime_usec
    field :deleted_at, :utc_datetime_usec
  end

  @statuses ~w(new triaged in_progress closed spam)

  @doc "The inbox statuses."
  def statuses, do: @statuses

  @doc false
  # 06 §5.6.2: the subject ids and contact email of a row (DSR store `app:feedback`)
  def __data_classes__,
    do: %{
      user_id: [:identifier],
      app_user_id: [:identifier],
      anonymous_id: [:identifier],
      contact_email: [:identifier, :encrypted]
    }
end
