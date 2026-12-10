defmodule Ket.Obs.Jobs.ProductMetrics do
  @moduledoc """
  Computes the due product metrics (21 §5.4, `Ket.Obs.ProductMetrics.tick/2`): one global job every minute on the
  `default` queue, cut off at 55 s. While an enabled metric has an interval under a minute, each run schedules a
  follow-up after that interval (args `until`: the minute's end), so a 15 s metric is computed four times a minute.
  """
  use Oban.Worker,
    queue: :default,
    max_attempts: 1,
    unique: [period: 10, states: [:available, :scheduled]]

  alias Ket.Obs.ProductMetrics

  @impl Oban.Worker
  def timeout(_job), do: :timer.seconds(55)

  @doc "The `Oban.Cron` crontab entry."
  def cron, do: {"* * * * *", __MODULE__}

  @impl Oban.Worker
  def perform(%Oban.Job{args: args}) do
    now = DateTime.utc_now()
    ProductMetrics.tick(now)
    until = args["until"] || DateTime.to_unix(now) + 55

    case ProductMetrics.min_interval() do
      s when is_integer(s) and s < 60 and is_integer(until) ->
        if DateTime.to_unix(now) + s < until,
          do: Oban.insert(new(%{"until" => until}, schedule_in: s))

        :ok

      _ ->
        :ok
    end
  end
end
