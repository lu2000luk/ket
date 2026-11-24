defmodule Ket.AI.Jobs.FeedbackTriage do
  @moduledoc """
  AI triage of feedback (06 §3.4, `Ket.AI.FeedbackTriage`) on queue `ai_async`. Every minute (no args) it sweeps the
  envs with rows submitted in the last 24 h that wait for triage; with `env_id` (Op `feedback.triage`) it triages
  that env now, older rows included. Envs with triage off are skipped.
  """
  use Oban.Worker,
    queue: :ai_async,
    max_attempts: 3,
    unique: [period: 50, keys: [:env_id], states: [:available, :scheduled, :executing]]

  require Logger

  alias Ket.AI.FeedbackTriage
  alias Ket.Feedback.Triage

  @doc "The `Oban.Cron` crontab entry."
  def cron, do: {"* * * * *", __MODULE__}

  @impl Oban.Worker
  def perform(%Oban.Job{args: %{"env_id" => env_id}}) do
    case FeedbackTriage.run(env_id) do
      {:ok, _} -> :ok
      {:error, e} -> {:error, e.message}
    end
  end

  def perform(_job) do
    since = DateTime.add(DateTime.utc_now(), -86_400)

    # one env failing (provider down) must not stop the others: each logs and is retried by the next sweep
    for env_id <- Triage.pending_envs(since), do: run(env_id)
    :ok
  end

  # a crash (a row Postgres refuses) is one env's problem, not the sweep's
  defp run(env_id) do
    FeedbackTriage.run(env_id)
  rescue
    e -> Logger.warning("feedback triage for #{env_id} crashed: #{inspect(e.__struct__)}")
  end
end
