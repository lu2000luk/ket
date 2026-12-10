defmodule Ket.Feedback do
  @moduledoc """
  In-app feedback (06 §3): the API and crash-dialog items of the envelope endpoint (`Ket.Feedback.Ingest`, called
  by `Ket.Crashes.Ingest`; Sentry `feedback` and `user_report` items too), the `feedback` app-DB table
  (`Ket.Feedback.Entry`, the source of truth) with its ClickHouse mirrors `feedback` and `feedback_texts`
  (`Ket.Feedback.Store`), screenshots in `Ket.Storage` (kind `feedback-media`), the configurable sentiment options
  (`Ket.Feedback.Sentiment`, `Ket.Feedback.Settings`: project default, env override, 24 h grace for removed
  values), the inbox reads and edits (`Ket.Feedback.Inbox`), the after-write job (`Ket.Feedback.Jobs.Submitted`:
  `feedback.submitted` hook and effects, mirrors, `$feedback`, the `feedback.created` webhook) and estimated
  feedback from the AI satisfaction estimator (`record_estimate/2`).

  The widget (`@ket/js/feedback`) reads `config/1` from `GET /i/v1/feedback/config`. #91: inbox search and filters
  (`Ket.Feedback.Inbox.list/2`), surveys and NPS (`Ket.Feedback.Surveys`, served by `/f/v1/evaluate`), clusters
  (`Ket.Feedback.Clusters`) and the data side of AI triage (`Ket.Feedback.Triage`); the model calls are
  `Ket.AI.FeedbackTriage` (Ket.AI already depends on this context).
  """
  use Boundary,
    deps: [
      Ket.Actor,
      Ket.Analytics,
      Ket.Cluster,
      Ket.Compliance,
      Ket.Error,
      Ket.Flags,
      Ket.ID,
      Ket.Ingest,
      Ket.Integrations,
      Ket.Keys,
      Ket.Repo,
      Ket.Scripts,
      Ket.Storage,
      Ket.Tenancy,
      Ket.Types.JSON,
      Ket.UserKV,
      Ket.Vault,
      Ket.Webhooks
    ],
    exports: [
      Cluster,
      Clusters,
      Entry,
      Imports,
      Inbox,
      Ingest,
      Sentiment,
      Settings,
      Store,
      Survey,
      SurveyState,
      Surveys,
      Triage
    ]

  alias Ket.Feedback.{Entry, Inbox, Sentiment, Settings}
  alias Ket.Feedback.Jobs.FormPoll

  @doc "This context's `Ket.Jobs` contribution: the form platform poll (14 §10.3)."
  def jobs, do: [crontab: [FormPoll.cron()]]

  @doc """
  Records a satisfaction estimate of an assistant message as estimated feedback (06 §3.1, 04 §13.3): `est` has
  `message_id`, `score` and optionally `conversation_id`, `user_id`, `confidence`, `predicted_value`,
  `model_version`, `stage`, `signals`. One row per message, replaced by later estimates.
  """
  @spec record_estimate(String.t(), map()) ::
          {:ok, Entry.t()} | {:error, Ket.Error.t()}
  defdelegate record_estimate(env_id, est), to: Inbox

  @doc "Erases a person's feedback rows and screenshots in `env_id` (06 C8): `user_id` is their `usr_` id."
  @spec erase_subject(String.t(), String.t()) :: {:ok, non_neg_integer()}
  defdelegate erase_subject(env_id, user_id), to: Inbox

  @doc "The effective sentiment options of `env_id` (06 §3.6); the built-in set when the env is unknown."
  @spec sentiment_options(String.t()) :: [map()]
  def sentiment_options(env_id) do
    case Settings.for_env(env_id) do
      %{"sentiment_options" => o} -> o
      nil -> Sentiment.builtin()
    end
  end

  @doc """
  The widget config of `env_id` (06 §3.6 SDK delivery): `version` (the ETag), `kinds`, `sentiment_options`,
  `email_field`, `screenshots`, `consent_text`, `look` (the widget studio's look, nil = the SDK's built-in one).
  nil when the env does not exist.
  """
  @spec config(String.t()) :: map() | nil
  def config(env_id) do
    with %{} = s <- Settings.for_env(env_id),
         do:
           Map.take(
             s,
             ~w(version kinds sentiment_options email_field screenshots consent_text look)
           )
  end

  @doc """
  The look the consent banner takes in the bootstrap: the env's stored look, else the project's, without `strings`
  (the banner has its own texts). Reads only the stored keys, no effective merge or version hash: this is on the
  bootstrap's hot path. nil when neither scope has one or the env does not exist.
  """
  @spec banner_look(String.t()) :: map() | nil
  def banner_look(env_id) do
    with %{} = env <- Ket.Tenancy.get_environment(env_id),
         look when is_map(look) <-
           Settings.stored(env.settings)["look"] || project_look(env.project_id) do
      Map.delete(look, "strings")
    else
      _ -> nil
    end
  end

  defp project_look(project_id) do
    case Ket.Tenancy.get_project(project_id) do
      %{} = p -> Settings.stored(p.settings)["look"]
      _ -> nil
    end
  end
end
