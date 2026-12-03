defmodule Ket.AlertRules.Jobs.Notify do
  @moduledoc """
  Sends one alert delivery (`Ket.AlertRules.Delivery`, 12 §4.3) through its route's integration
  (`Ket.Integrations.deliver/3`, resolved in the incident's scope), queue `webhooks`. A 429 with `Retry-After`
  snoozes for that long; other failures retry on 30 s, 2 min, 10 min, 30 min, 1 h. A delivery older than an hour is
  stale and is not sent (the incident page shows it failed). Args: `delivery_id`, and `incidents` for a quiet-hours
  summary.
  """
  use Oban.Worker, queue: :webhooks, max_attempts: 6

  alias Ket.AlertRules
  alias Ket.AlertRules.{Delivery, Incident}
  alias Ket.Alerts.Channels
  alias Ket.Repo

  @stale_s 3600
  @backoff [30, 120, 600, 1800, 3600]

  @impl Oban.Worker
  def backoff(%Oban.Job{attempt: n}), do: Enum.at(@backoff, n - 1, 3600)

  @impl Oban.Worker
  def perform(%Oban.Job{args: %{"delivery_id" => id} = args}) do
    with %Delivery{status: s} = d when s in [:pending, :failed] <- Repo.get(Delivery, id),
         %Incident{} = inc <- Repo.get(Incident, d.incident_id) do
      if DateTime.diff(DateTime.utc_now(), d.inserted_at) > @stale_s do
        AlertRules.delivered(d, {:error, "stale: not sent within an hour"})
        {:cancel, "stale"}
      else
        send_one(d, inc, args["incidents"])
      end
    else
      _ -> {:cancel, "the delivery or its incident is gone, or it was sent"}
    end
  end

  defp send_one(d, inc, incidents) do
    target = %{org_id: inc.org_id, project_id: inc.project_id, env_id: inc.env_id}
    msg = AlertRules.message(d, incidents || [])

    case Ket.Integrations.deliver(target, d.integration, msg) do
      :ok ->
        AlertRules.delivered(d, :ok)
        :ok

      {:error, %{message: m}} ->
        AlertRules.delivered(d, {:error, m})

        case Channels.retry_after(m) do
          nil -> {:error, m}
          s -> {:snooze, s}
        end
    end
  end
end
