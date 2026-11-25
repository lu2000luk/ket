defmodule Ket.Agent.Jobs.AnomalyScan do
  @moduledoc """
  The hourly anomaly scan (07 §8.2, OD-69): at :07 on queue `agent` (the `jobs` role), every environment with
  anomaly detection on (default: production envs) runs `Ket.Agent.Anomalies.scan/2` on the CH batch pool; the run
  whose project-local hour is 6 also scans the daily families. One environment's failure (ClickHouse or a raise) is
  logged and the others still run.
  """
  use Oban.Worker, queue: :agent, max_attempts: 1, unique: [period: 3000]

  require Logger

  alias Ket.Agent.{Anomalies, Findings}
  alias Ket.Tenancy

  @doc "The crontab entry."
  def cron, do: {"7 * * * *", __MODULE__}

  @impl Oban.Worker
  def perform(_job) do
    now = DateTime.utc_now()

    for org <- Tenancy.list_orgs(),
        project <- Tenancy.list_projects(org.id),
        env <- Tenancy.list_environments(project.id),
        Findings.enabled?(env) do
      scan(env, now, local_hour(now, project.timezone) == 6)
    end

    :ok
  end

  # one environment's failure (ClickHouse or a raise) never skips the others
  defp scan(env, now, daily?) do
    case Anomalies.scan(env, now: now, daily: daily?) do
      {:ok, _} -> :ok
      {:error, _} -> Logger.warning("anomaly scan of #{env.id} failed")
    end
  rescue
    e -> Logger.warning("anomaly scan of #{env.id} raised #{inspect(e.__struct__)}")
  end

  defp local_hour(now, tz) do
    case DateTime.shift_zone(now, tz || "UTC") do
      {:ok, local} -> local.hour
      _ -> now.hour
    end
  end
end
