defmodule Ket.AI.Satisfaction.Jobs.Evaluate do
  @moduledoc """
  Nightly (04 §13.4): evaluates the satisfaction model each project uses (learned or `heuristic-1`) on its last 14
  days of labelled messages and appends the metrics to that version's history (`Learn.evaluate/2`), the data of the
  dashboard's "Estimator quality" (AUC over time, calibration, label volume). Queue `ai_async`.
  """
  use Oban.Worker, queue: :ai_async, max_attempts: 2, unique: [period: 3_600]

  alias Ket.AI.Satisfaction.{Learn, Store}

  @doc "The `Oban.Cron` crontab entry."
  def cron, do: {"47 3 * * *", __MODULE__}

  @impl Oban.Worker
  def perform(_job) do
    with {:ok, projects} <-
           Store.labelled_projects(DateTime.add(DateTime.utc_now(), -14, :day), []) do
      Enum.each(projects, &Learn.evaluate/1)
      :ok
    end
  end
end
