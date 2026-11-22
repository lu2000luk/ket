defmodule Ket.AI.Satisfaction.Jobs.Train do
  @moduledoc """
  Nightly (04 §13.3): trains a learned satisfaction model for every project with labels in the last 90 days and
  promotes it through the gate (`Ket.AI.Satisfaction.Learn.train/2`). `%{"project_id" => id}` trains one project
  (Op `ai_satisfaction.retrain`). Queue `ai_async`.
  """
  use Oban.Worker, queue: :ai_async, max_attempts: 2, unique: [period: 3_600]

  alias Ket.AI.Satisfaction.{Learn, Store}

  @doc "The `Oban.Cron` crontab entry."
  def cron, do: {"17 3 * * *", __MODULE__}

  @impl Oban.Worker
  def perform(%Oban.Job{args: %{"project_id" => p}}), do: done(Learn.train(p))

  def perform(_job) do
    with {:ok, projects} <-
           Store.labelled_projects(DateTime.add(DateTime.utc_now(), -90, :day), []) do
      Enum.each(projects, &Learn.train/1)
      :ok
    end
  end

  defp done({:ok, _}), do: :ok
  defp done({:error, e}), do: {:error, e}
end
