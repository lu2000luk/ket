defmodule Ket.AI.Jobs.FeedbackRecluster do
  @moduledoc """
  Nightly (04:13 UTC) feedback recluster of every env with clusters (06 §3.4, `Ket.AI.FeedbackTriage.recluster/2`):
  centroids from the stored embeddings, merges at similarity ≥ 0.9, new titles for clusters that changed over 20 %.
  """
  use Oban.Worker, queue: :ai_async, max_attempts: 3, unique: [period: 3_600]

  import Ecto.Query, only: [from: 2]

  alias Ket.AI.FeedbackTriage
  alias Ket.Feedback.Cluster

  @doc "The `Oban.Cron` crontab entry."
  def cron, do: {"13 4 * * *", __MODULE__}

  @impl Oban.Worker
  def perform(_job) do
    envs =
      Ket.Repo.all(
        from(c in Cluster, where: c.status == "open", distinct: true, select: c.env_id)
      )

    for env_id <- envs, do: FeedbackTriage.recluster(env_id)
    :ok
  end
end
