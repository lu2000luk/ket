defmodule Ket.Scripts.Jobs.CanaryMonitor do
  @moduledoc """
  The canary monitor (03 §9.5): one job per canary deployment (`%{"dpl" => id}`, unique while incomplete), queue
  `default`, that runs `Ket.Scripts.Canary.check/2` every 30 s by snoozing itself until the canary is rolled back,
  promoted or ended. ClickHouse unavailable → it holds and checks again in 30 s.

  `Ket.Scripts.Deployments` starts it after a canary deploy commits; the per-minute sweep (the crontab entry, args
  `%{}`) starts it for every live canary with the monitor enabled that has none, so a lost or discarded job never
  leaves a canary unwatched.
  """
  use Oban.Worker,
    queue: :default,
    max_attempts: 5,
    unique: [keys: [:dpl], period: :infinity, states: :incomplete]

  import Ecto.Query

  alias Ket.{Error, Repo}
  alias Ket.Scripts.{Canary, Deployment}

  @every_s 30

  @doc "The crontab entry: the sweep, every minute."
  def cron, do: {"* * * * *", __MODULE__}

  @doc "Starts the monitor of canary `dpl_id` (first check in 30 s); without a running Oban the sweep starts it."
  def start(dpl_id) do
    Oban.insert(new(%{dpl: dpl_id}, schedule_in: @every_s))
  rescue
    _ -> :ok
  catch
    _, _ -> :ok
  end

  @impl Oban.Worker
  def perform(%Oban.Job{args: %{"dpl" => id}}) do
    case Canary.check(id) do
      {:ok, :hold} -> {:snooze, @every_s}
      {:ok, _ended} -> :ok
      {:error, %Error{code: :unavailable}} -> {:snooze, @every_s}
      {:error, %Error{message: m}} -> {:error, m}
    end
  end

  def perform(%Oban.Job{}) do
    for {id, auto} <- live_canaries(), Canary.policy(auto)["enabled"], do: start(id)
    :ok
  end

  defp live_canaries,
    do:
      Repo.all(
        from(d in Deployment,
          where: d.track == :canary and d.branch == "" and d.status in ^Deployment.live(),
          select: {d.id, d.auto_rollback}
        )
      )
end
