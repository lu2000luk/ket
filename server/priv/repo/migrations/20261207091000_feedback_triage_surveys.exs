defmodule Ket.Repo.Migrations.FeedbackTriageSurveys do
  use Ecto.Migration
  import Ket.Migration

  # #91 (06 §3.3-§3.5): survey responses (`survey_id`), AI triage bookkeeping (`ai_triaged_at`), feedback clusters
  # (`feedback_clusters`, the centroid kept in the app DB next to its size), and surveys: a project definition
  # (`surveys`) with per-environment state and targeting (`survey_states`).
  def change do
    alter table(:feedback) do
      id(:survey_id)
      add :ai_triaged_at, :utc_datetime_usec
    end

    create index(:feedback, [:survey_id, :id], name: :feedback_by_survey)
    # the triage sweep: recent rows not triaged yet
    create index(:feedback, [:inserted_at],
             name: :feedback_untriaged,
             where: "ai_triaged_at IS NULL"
           )

    # the daily triage cap: rows triaged today per env
    create index(:feedback, [:env_id, :ai_triaged_at], name: :feedback_triaged)

    create table(:feedback_clusters) do
      add :env_id, references(:environments), null: false
      add :title, :text, null: false
      add :summary, :text
      add :size, :integer, null: false, default: 0
      # the size when the title was last generated: a change over 20 % regenerates it
      add :titled_size, :integer, null: false, default: 0
      add :title_edited, :boolean, null: false, default: false
      add :centroid, :map, null: false, default: fragment("'[]'")
      add :embedding_model, :text
      id(:issue_id)
      enum(:status, ~w(open closed merged), null: false, default: "open")
      id(:merged_into_id)
      add :inserted_at, :utc_datetime_usec, null: false
      add :updated_at, :utc_datetime_usec, null: false
    end

    create index(:feedback_clusters, [:env_id, :status, :id], name: :feedback_clusters_by_env)

    create table(:surveys) do
      add :project_id, references(:projects), null: false
      add :key, :text, null: false
      add :name, :text, null: false
      add :description, :text
      add :questions, :map, null: false, default: fragment("'[]'")
      add :archived_at, :utc_datetime_usec
      add :inserted_at, :utc_datetime_usec, null: false
      add :updated_at, :utc_datetime_usec, null: false
    end

    create unique_index(:surveys, [:project_id, :key], name: :surveys_key)

    create table(:survey_states, primary_key: false) do
      add :env_id, references(:environments), null: false, primary_key: true
      add :survey_id, references(:surveys, on_delete: :delete_all), null: false, primary_key: true
      enum(:status, ~w(draft active paused completed), null: false, default: "draft")
      add :targeting, :map, null: false, default: fragment("'{}'")
      add :starts_at, :utc_datetime_usec
      add :ends_at, :utc_datetime_usec
      add :inserted_at, :utc_datetime_usec, null: false
      add :updated_at, :utc_datetime_usec, null: false
    end
  end
end
