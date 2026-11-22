defmodule Ket.Repo.Migrations.CreateFeedback do
  use Ecto.Migration
  import Ket.Migration

  # 06 §3.3: the feedback inbox rows (source of truth; ClickHouse `feedback` / `feedback_texts` are mirrors).
  # Added over the plan's DDL: `category` (the `feedback.set_category` hook effect and the inbox field; `ai_category`
  # stays the triage result of #91). `feedback_clusters` lands with clustering (#91).
  def change do
    create table(:feedback) do
      add :env_id, references(:environments), null: false
      id(:client_id)
      id(:client_key)
      add :source, :text, null: false
      add :kind, :text, null: false
      add :rating, :smallint
      add :rating_scale, :smallint
      add :sentiment_value, :text
      add :sentiment_label, :text
      add :sentiment_score, :float
      add :estimated_score, :float
      add :message, :text
      add :contact_email, :binary
      add :url, :text
      id(:user_id)
      add :app_user_id, :text
      add :anonymous_id, :text
      id(:session_id)
      add :identity_verified, :boolean, null: false, default: false
      id(:crash_id)
      id(:issue_id)
      id(:event_id)
      id(:ai_conversation_id)
      id(:ai_message_id)
      id(:ai_request_id)
      add :screenshot_key, :text
      add :metadata, :map, null: false, default: %{}
      enum(:status, ~w(new triaged in_progress closed spam), null: false, default: "new")
      id(:assignee_member_id)
      add :priority, :smallint
      add :category, :text
      add :tags, :map, null: false, default: fragment("'[]'")
      add :ai_category, :text
      add :ai_sentiment_value, :text
      add :ai_sentiment_score, :float
      add :ai_urgency, :smallint
      add :ai_summary, :text
      add :ai_language, :text
      id(:cluster_id)
      add :inserted_at, :utc_datetime_usec, null: false
      add :updated_at, :utc_datetime_usec, null: false
      add :deleted_at, :utc_datetime_usec
    end

    create index(:feedback, [:env_id, :status, :id], name: :feedback_inbox)
    create index(:feedback, [:env_id, :app_user_id], name: :feedback_by_user)
    create index(:feedback, [:cluster_id, :id], name: :feedback_by_cluster)
    create index(:feedback, [:env_id, :crash_id], name: :feedback_by_crash)
    create index(:feedback, [:env_id, :ai_message_id], name: :feedback_by_ai_message)
    # the client's feedback id dedupes per env (the row id is always minted server side)
    create unique_index(:feedback, [:env_id, :client_key], name: :feedback_client_key)
    # one estimated row per assistant message (`record_estimate/2` upserts against it)
    create unique_index(:feedback, [:env_id, :ai_message_id],
             name: :feedback_estimate,
             where: "source = 'estimated'"
           )
  end
end
